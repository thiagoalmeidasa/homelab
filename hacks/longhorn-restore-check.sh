#!/usr/bin/env bash
# Restore-check one Longhorn-backed PVC from its most recent Completed backup
# into new, uniquely named, labeled resources. Contents are validated by a
# one-shot pod running goss (https://goss.readthedocs.io) against a read-only
# mount, so checks can be customized per volume via --goss-file.
#
# Default mode is a read-only inspection plus a restore plan. Nothing is
# created without --apply, and nothing is deleted without --cleanup.
#
# The production volume, PVC, PV, and workloads are only ever read.
set -euo pipefail

usage() {
    printf '%s\n' \
        "Usage: $0 --context CONTEXT --kubeconfig FILE --namespace NS --pvc NAME [options]" \
        "" \
        "Modes:" \
        "  (default)      Inspect source identities, select a Completed backup," \
        "                 and print a restore plan. No resources are created and" \
        "                 no restore is reported as done." \
        "  --apply        Create the restore Volume CR, PV, PVC, a ConfigMap with" \
        "                 the goss file, and a validation pod; wait for restore," \
        "                 binding, and goss checks." \
        "  --cleanup      Delete only resources labeled with this run's --run-id." \
        "" \
        "Options:" \
        "  --backup-name NAME   Restore this backup instead of the newest Completed one." \
        "  --run-id ID          Resource name/label suffix (default: timestamp)." \
        "  --longhorn-namespace NS  Longhorn install namespace (default: storage)." \
        "  --image IMAGE        Validation pod image (default: ghcr.io/goss-org/goss:v0.4.10)." \
        "  --goss-file PATH     Custom goss.yaml to mount at /goss/goss.yaml." \
        "  --expect-file PATH   File or directory that must exist under /mnt in the" \
        "                       restored filesystem. Repeatable." \
        "  --checksum PATH=SHA256  sha256 the restored PATH must match. Repeatable." \
        "  --restore-timeout S  Seconds to wait for restore (default: 1800)." \
        "  --bind-timeout S     Seconds to wait for PVC binding (default: 600)." \
        "  --verify-timeout S   Seconds to wait for the validation pod (default: 600)." \
        "  --poll-interval S    Seconds between status polls (default: 10)." \
        "  --help, -h           Show this help." \
        "" \
        "For a PostgreSQL data directory, pass --expect-file PG_VERSION: the script" \
        "then reports that filesystem checks alone do not prove PostgreSQL recovery."
}

context=""
kubeconfig=""
namespace=""
pvc_name=""
backup_name=""
run_id=""
longhorn_namespace="storage"
image="ghcr.io/goss-org/goss:v0.4.10"
goss_file=""
apply=false
cleanup=false
restore_timeout=1800
bind_timeout=600
verify_timeout=600
poll_interval=10
declare -a expect_files=()
declare -a checksums=()

while [[ $# -gt 0 ]]; do
    case "$1" in
        --context|--kubeconfig|--namespace|--pvc|--backup-name|--run-id|--longhorn-namespace|--image|--goss-file|\
--restore-timeout|--bind-timeout|--verify-timeout|--poll-interval)
            if [[ $# -lt 2 || -z "$2" || "$2" == --* ]]; then
                usage >&2
                exit 1
            fi
            case "$1" in
                --context) context="$2" ;;
                --kubeconfig) kubeconfig="$2" ;;
                --namespace) namespace="$2" ;;
                --pvc) pvc_name="$2" ;;
                --backup-name) backup_name="$2" ;;
                --run-id) run_id="$2" ;;
                --longhorn-namespace) longhorn_namespace="$2" ;;
                --image) image="$2" ;;
                --goss-file) goss_file="$2" ;;
                --restore-timeout) restore_timeout="$2" ;;
                --bind-timeout) bind_timeout="$2" ;;
                --verify-timeout) verify_timeout="$2" ;;
                --poll-interval) poll_interval="$2" ;;
            esac
            shift 2
            ;;
        --expect-file)
            if [[ $# -lt 2 || -z "$2" || "$2" == --* ]]; then
                usage >&2
                exit 1
            fi
            expect_files+=("$2")
            shift 2
            ;;
        --checksum)
            if [[ $# -lt 2 || -z "$2" || "$2" == --* || "$2" != *=* ]]; then
                printf 'ERROR: --checksum expects PATH=SHA256.\n' >&2
                exit 1
            fi
            checksums+=("$2")
            shift 2
            ;;
        --apply) apply=true; shift ;;
        --cleanup) cleanup=true; shift ;;
        --help|-h) usage; exit 0 ;;
        *) usage >&2; exit 1 ;;
    esac
done

if [[ -z "$context" || -z "$kubeconfig" || -z "$namespace" || -z "$pvc_name" ]]; then
    usage >&2
    exit 1
fi
if [[ "$apply" == true && "$cleanup" == true ]]; then
    printf 'ERROR: --apply and --cleanup are separate modes.\n' >&2
    exit 1
fi
if [[ -n "$goss_file" && ! -f "$goss_file" ]]; then
    printf 'ERROR: --goss-file %s is not a readable file.\n' "$goss_file" >&2
    exit 1
fi
if [[ "$apply" == true && -z "$goss_file" && ${#expect_files[@]} -eq 0 && ${#checksums[@]} -eq 0 ]]; then
    printf 'ERROR: provide --goss-file or at least one --expect-file/--checksum.\n' >&2
    exit 1
fi
for timeout_name in restore_timeout bind_timeout verify_timeout poll_interval; do
    if ! [[ "${!timeout_name}" =~ ^[0-9]+$ ]] || [[ "${!timeout_name}" -lt 1 ]]; then
        printf 'ERROR: --%s must be a positive integer.\n' "${timeout_name//_/-}" >&2
        exit 1
    fi
done
for dependency in kubectl jq; do
    if ! command -v "$dependency" >/dev/null 2>&1; then
        printf 'ERROR: %s is required.\n' "$dependency" >&2
        exit 1
    fi
done

kubectl_args=(--context "$context" --kubeconfig "$kubeconfig" --request-timeout=30s)
run_id="${run_id:-$(date +%Y%m%d%H%M%S)}"
if ! [[ "$run_id" =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?$ ]]; then
    printf 'ERROR: --run-id must be lowercase alphanumeric or dash.\n' >&2
    exit 1
fi
label_key="homelab/restore-check-run"
source_label_key="homelab/restore-check-source-volume"
# shellcheck disable=SC2034
readonly label_key source_label_key

base_name="rc-${pvc_name}-${run_id}"
if [[ ${#base_name} -gt 50 ]]; then
    # Keep every derived name within DNS-1123 limits for the Volume CR handle.
    base_name="rc-${pvc_name:0:20}-${run_id}"
fi
volume_cr_name="$base_name"
pv_name="$base_name"
pvc_out_name="$base_name"
configmap_name="${base_name}-goss"
pod_name="${base_name}-verify"

work_dir=$(mktemp -d "${TMPDIR:-/tmp}/longhorn-restore-check.XXXXXXXX")
cleanup_workdir() {
    rm -rf -- "$work_dir"
}
trap cleanup_workdir EXIT

printf 'Context: %s; mode: %s; run-id: %s\n' \
    "$context" \
    "$([[ "$cleanup" == true ]] && printf cleanup || { [[ "$apply" == true ]] && printf apply || printf dry-run; })" \
    "$run_id"

# ---------------------------------------------------------------------------
# Source identity checks (read-only).
# ---------------------------------------------------------------------------
if ! kubectl "${kubectl_args[@]}" -n "$namespace" get pvc "$pvc_name" -o json > "$work_dir/src-pvc.json"; then
    printf 'ERROR: PVC %s/%s not found or unreadable.\n' "$namespace" "$pvc_name" >&2
    exit 2
fi
jq -e --arg name "$pvc_name" --arg namespace "$namespace" '
    .metadata.name == $name and .metadata.namespace == $namespace
    and (.metadata.uid | type == "string" and length > 0)
    and .metadata.deletionTimestamp == null
    and .status.phase == "Bound"
    and .spec.storageClassName == "longhorn"
    and (.spec.volumeName | type == "string" and startswith("pvc-"))
' "$work_dir/src-pvc.json" >/dev/null || {
    printf 'ERROR: %s/%s is not a Bound Longhorn claim. Refusing to continue.\n' "$namespace" "$pvc_name" >&2
    exit 2
}
pvc_uid=$(jq -r '.metadata.uid' "$work_dir/src-pvc.json")
src_volume=$(jq -r '.spec.volumeName' "$work_dir/src-pvc.json")

if ! kubectl "${kubectl_args[@]}" get pv "$src_volume" -o json > "$work_dir/src-pv.json"; then
    printf 'ERROR: PV %s for %s/%s not found.\n' "$src_volume" "$namespace" "$pvc_name" >&2
    exit 2
fi
jq -e --arg volume "$src_volume" --arg name "$pvc_name" --arg namespace "$namespace" --arg uid "$pvc_uid" '
    .metadata.name == $volume
    and .metadata.deletionTimestamp == null
    and .status.phase == "Bound"
    and .spec.csi.driver == "driver.longhorn.io"
    and (.spec.csi.volumeHandle | type == "string" and length > 0)
    and .spec.claimRef.name == $name and .spec.claimRef.namespace == $namespace
    and .spec.claimRef.uid == $uid
' "$work_dir/src-pv.json" >/dev/null || {
    printf 'ERROR: PV %s binding does not match PVC %s/%s (UID %s). Refusing to continue.\n' \
        "$src_volume" "$namespace" "$pvc_name" "$pvc_uid" >&2
    exit 2
}
src_volume_handle=$(jq -r '.spec.csi.volumeHandle' "$work_dir/src-pv.json")
src_policy=$(jq -r '.spec.persistentVolumeReclaimPolicy' "$work_dir/src-pv.json")

if ! kubectl "${kubectl_args[@]}" -n "$longhorn_namespace" get volumes.longhorn.io "$src_volume_handle" -o json > "$work_dir/src-volume.json"; then
    printf 'ERROR: Longhorn volume %s not found in namespace %s.\n' "$src_volume_handle" "$longhorn_namespace" >&2
    exit 2
fi
jq -e --arg volume "$src_volume_handle" '
    .metadata.name == $volume
    and (.metadata.uid | type == "string" and length > 0)
' "$work_dir/src-volume.json" >/dev/null || {
    printf 'ERROR: Longhorn volume %s identity check failed.\n' "$src_volume_handle" >&2
    exit 2
}
src_volume_uid=$(jq -r '.metadata.uid' "$work_dir/src-volume.json")
src_replicas=$(jq -r '.spec.numberOfReplicas // 2' "$work_dir/src-volume.json")
src_data_engine=$(jq -r '.spec.dataEngine // "v1"' "$work_dir/src-volume.json")
src_volume_state=$(jq -r '.status.state' "$work_dir/src-volume.json")
src_volume_robustness=$(jq -r '.status.robustness' "$work_dir/src-volume.json")

printf 'Source PVC %s/%s (UID %s) -> PV %s (policy %s)\n' \
    "$namespace" "$pvc_name" "$pvc_uid" "$src_volume" "$src_policy"
printf 'Source Longhorn volume %s (UID %s, %s/%s, replicas %s, engine %s)\n' \
    "$src_volume_handle" "$src_volume_uid" "$src_volume_state" "$src_volume_robustness" "$src_replicas" "$src_data_engine"

# ---------------------------------------------------------------------------
# Backup selection (read-only).
# ---------------------------------------------------------------------------
kubectl "${kubectl_args[@]}" -n "$longhorn_namespace" get backups.longhorn.io -o json > "$work_dir/backups.json"
select_backup='
    [.items[]
        | select(.status.volumeName == $volume
            and .status.state == "Completed"
            and .status.progress == 100
            and (.status.url | type == "string" and length > 0))]
    | sort_by(.status.backupCreatedAt)
'
if [[ -n "$backup_name" ]]; then
    selected=$(jq -c --arg volume "$src_volume_handle" --arg name "$backup_name" \
        "$select_backup | map(select(.metadata.name == \$name)) | last" "$work_dir/backups.json")
else
    selected=$(jq -c --arg volume "$src_volume_handle" "$select_backup | last" "$work_dir/backups.json")
fi
if [[ -z "$selected" || "$selected" == "null" ]]; then
    printf 'NO BACKUP: no Completed backup for volume %s' "$src_volume_handle" >&2
    [[ -n "$backup_name" ]] && printf ' named %s' "$backup_name" >&2
    printf '.\n' >&2
    exit 3
fi
printf '%s' "$selected" > "$work_dir/selected-backup.json"
backup_name_selected=$(jq -r '.metadata.name' "$work_dir/selected-backup.json")
backup_volume_size=$(jq -r '.status.volumeSize' "$work_dir/selected-backup.json")
backup_created=$(jq -r '.status.backupCreatedAt' "$work_dir/selected-backup.json")

printf 'Backup listed: %s (state Completed, created %s, volumeSize %s bytes)\n' \
    "$backup_name_selected" "$backup_created" "$backup_volume_size"

# ---------------------------------------------------------------------------
# Cleanup mode: delete only resources owned by this run.
# ---------------------------------------------------------------------------
if [[ "$cleanup" == true ]]; then
    # Pods, PVCs, and ConfigMaps: search every namespace by ownership label.
    for kind in pods pvc configmap; do
        kubectl "${kubectl_args[@]}" get "$kind" --all-namespaces -l "$label_key=$run_id" -o json \
            > "$work_dir/own-$kind.json"
        jq -r '.items[] | [.metadata.namespace, .metadata.name] | @tsv' "$work_dir/own-$kind.json" |
            while IFS=$'\t' read -r res_ns res_name; do
                case "$kind:$res_name" in
                    pods:"$pod_name"|pvc:"$pvc_out_name"|configmap:"$configmap_name") ;;
                    *)
                        printf 'REFUSING to delete %s %s/%s: name does not match run-id %s resources.\n' \
                            "$kind" "$res_ns" "$res_name" "$run_id" >&2
                        exit 2 ;;
                esac
                kubectl "${kubectl_args[@]}" -n "$res_ns" delete "$kind" "$res_name" --wait=false
                printf 'Deleted %s %s/%s\n' "$kind" "$res_ns" "$res_name"
            done
    done
    # PVs: verify the CSI handle is a restore-check name, never the source volume.
    kubectl "${kubectl_args[@]}" get pv -l "$label_key=$run_id" -o json > "$work_dir/own-pv.json"
    jq -r '.items[] | .metadata.name' "$work_dir/own-pv.json" |
        while IFS= read -r res_name; do
            handle=$(kubectl "${kubectl_args[@]}" get pv "$res_name" -o jsonpath='{.spec.csi.volumeHandle}')
            if [[ -z "$handle" || "$handle" == "$src_volume_handle" || "$res_name" != "$pv_name" ]]; then
                printf 'REFUSING to delete PV %s: ownership check failed (handle %s).\n' \
                    "$res_name" "${handle:-unknown}" >&2
                exit 2
            fi
            kubectl "${kubectl_args[@]}" delete pv "$res_name" --wait=false
            printf 'Deleted PV %s (handle %s)\n' "$res_name" "$handle"
        done
    # Longhorn restore Volume CRs, last, after their PVs are gone.
    kubectl "${kubectl_args[@]}" -n "$longhorn_namespace" get volumes.longhorn.io -l "$label_key=$run_id" -o json \
        > "$work_dir/own-volumes.json"
    jq -r '.items[] | .metadata.name' "$work_dir/own-volumes.json" |
        while IFS= read -r res_name; do
            if [[ "$res_name" == "$src_volume_handle" || "$res_name" != "$volume_cr_name" ]]; then
                printf 'REFUSING to delete Longhorn volume %s: ownership check failed.\n' "$res_name" >&2
                exit 2
            fi
            kubectl "${kubectl_args[@]}" -n "$longhorn_namespace" delete volumes.longhorn.io "$res_name" --wait=false
            printf 'Deleted Longhorn volume %s\n' "$res_name"
        done
    printf 'Cleanup for run-id %s finished. No production resources were touched.\n' "$run_id"
    exit 0
fi

# ---------------------------------------------------------------------------
# Restore plan (always printed). In dry-run this is the final output.
# ---------------------------------------------------------------------------
cat <<EOF
Restore plan for run-id $run_id:
  Volume CR : $volume_cr_name (namespace $longhorn_namespace, size ${backup_volume_size}B, replicas $src_replicas, engine $src_data_engine)
  PV        : $pv_name (volumeHandle $volume_cr_name, reclaim Delete)
  PVC       : $pvc_out_name (namespace $namespace, static binding to $pv_name)
  ConfigMap : $configmap_name (goss file for the validation pod)
  Pod       : $pod_name (image $image, goss validate, read-only mount, restart Never)
EOF
if [[ -n "$goss_file" ]]; then
    printf '  Goss file : %s (user supplied)\n' "$goss_file"
else
    for expected in "${expect_files[@]}"; do
        printf '  Expect    : /mnt/%s exists\n' "$expected"
    done
    for entry in "${checksums[@]}"; do
        printf '  Checksum  : /mnt/%s == %s\n' "${entry%%=*}" "${entry#*=}"
    done
fi
if [[ -z "$goss_file" ]]; then
    for expected in "${expect_files[@]}"; do
        if [[ "$expected" == "PG_VERSION" || "$expected" == */PG_VERSION ]]; then
            cat <<'EOF'
  NOTE      : PG_VERSION is among the expected files. Filesystem checks alone
              do not prove PostgreSQL recovery. CNPG recovery needs a separate
              check: boot a throwaway postgres against this data directory and
              verify it reaches a consistent state (pg_controldata, SELECT 1).
EOF
            break
        fi
    done
fi
if [[ "$apply" == false ]]; then
    printf 'DRY RUN: no resources were created. Backup listed only; restore NOT performed, contents NOT verified.\n'
    printf 'Re-run with --apply to execute, then with --cleanup --run-id %s to remove test resources.\n' "$run_id"
    exit 0
fi

# ---------------------------------------------------------------------------
# Apply mode: refuse existing destinations, create, wait, validate.
# ---------------------------------------------------------------------------
for existing in \
    "volumes.longhorn.io|$longhorn_namespace|$volume_cr_name" \
    "pv||$pv_name" \
    "pvc|$namespace|$pvc_out_name" \
    "configmap|$namespace|$configmap_name" \
    "pod|$namespace|$pod_name"; do
    IFS='|' read -r kind exist_ns exist_name <<<"$existing"
    case "$kind" in
        pv)
            kubectl "${kubectl_args[@]}" get pv "$exist_name" --ignore-not-found -o json \
                > "$work_dir/destination.json" ;;
        *)
            kubectl "${kubectl_args[@]}" -n "$exist_ns" get "$kind" "$exist_name" --ignore-not-found -o json \
                > "$work_dir/destination.json" ;;
    esac
    if [[ -s "$work_dir/destination.json" ]]; then
        printf 'ERROR: destination %s %s already exists. Refusing to adopt it. Pick another --run-id.\n' \
            "$kind" "$exist_name" >&2
        exit 2
    fi
done

# Build or copy the goss file.
if [[ -n "$goss_file" ]]; then
    cp "$goss_file" "$work_dir/goss.yaml"
else
    {
        printf '# yaml-language-server: $schema=https://raw.githubusercontent.com/goss-org/goss/master/docs/schema.yaml\n'
        if [[ ${#expect_files[@]} -gt 0 ]]; then
            printf 'file:\n'
            for expected in "${expect_files[@]}"; do
                printf '  /mnt/%s:\n    exists: true\n' "$expected"
            done
        fi
        if [[ ${#checksums[@]} -gt 0 ]]; then
            printf 'sha256:\n'
            for entry in "${checksums[@]}"; do
                printf '  /mnt/%s: %s\n' "${entry%%=*}" "${entry#*=}"
            done
        fi
    } > "$work_dir/goss.yaml"
fi

# Volume CR manifest. size must be the exact byte count as a string.
jq -n --arg name "$volume_cr_name" --arg ns "$longhorn_namespace" \
      --arg size "$backup_volume_size" --arg from_backup "$(jq -r '.status.url' "$work_dir/selected-backup.json")" \
      --arg replicas "$src_replicas" --arg engine "$src_data_engine" \
      --arg run_id "$run_id" --arg source "$src_volume_handle" '
    {
        apiVersion: "longhorn.io/v1beta2",
        kind: "Volume",
        metadata: {
            name: $name,
            namespace: $ns,
            labels: {
                "homelab/restore-check-run": $run_id,
                "homelab/restore-check-source-volume": $source
            }
        },
        spec: {
            size: $size,
            fromBackup: $from_backup,
            numberOfReplicas: ($replicas | tonumber),
            frontend: "blockdev",
            dataEngine: $engine
        }
    }' > "$work_dir/volume-cr.json"
kubectl "${kubectl_args[@]}" -n "$longhorn_namespace" create -f "$work_dir/volume-cr.json" -o json > "$work_dir/volume-created.json"
volume_out_uid=$(jq -r '.metadata.uid' "$work_dir/volume-created.json")
printf 'Created Volume CR %s (UID %s). Waiting for restore (timeout %ss)...\n' \
    "$volume_cr_name" "$volume_out_uid" "$restore_timeout"

deadline=$((SECONDS + restore_timeout))
restored=false
while (( SECONDS < deadline )); do
    if ! kubectl "${kubectl_args[@]}" -n "$longhorn_namespace" get volumes.longhorn.io "$volume_cr_name" -o json > "$work_dir/volume-status.json"; then
        printf 'ERROR: could not read Volume CR %s during restore. Resources kept for inspection.\n' "$volume_cr_name" >&2
        exit 1
    fi
    state=$(jq -r '.status.state' "$work_dir/volume-status.json")
    restore_required=$(jq -r '.status.restoreRequired' "$work_dir/volume-status.json")
    if [[ "$state" == "faulted" ]]; then
        printf 'ERROR: restore faulted for Volume CR %s.\n' "$volume_cr_name" >&2
        exit 1
    fi
    if [[ "$restore_required" == "false" && "$state" == "detached" ]]; then
        restored=true
        break
    fi
    sleep "$poll_interval"
done
if [[ "$restored" != true ]]; then
    printf 'INCOMPLETE: restore did not finish within %ss. Volume CR %s kept for inspection.\n' \
        "$restore_timeout" "$volume_cr_name" >&2
    exit 4
fi
printf 'Restore completed: Volume CR %s (restoreRequired=false, state detached).\n' "$volume_cr_name"

# Static PV + PVC binding, following the documented 1.12 flow.
jq -n --arg name "$pv_name" --arg handle "$volume_cr_name" \
      --arg size "$backup_volume_size" --arg run_id "$run_id" --arg source "$src_volume_handle" '
    {
        apiVersion: "v1",
        kind: "PersistentVolume",
        metadata: {
            name: $name,
            labels: {
                "homelab/restore-check-run": $run_id,
                "homelab/restore-check-source-volume": $source
            }
        },
        spec: {
            capacity: {storage: $size},
            volumeMode: "Filesystem",
            accessModes: ["ReadWriteOnce"],
            persistentVolumeReclaimPolicy: "Delete",
            storageClassName: "longhorn",
            csi: {driver: "driver.longhorn.io", volumeHandle: $handle}
        }
    }' > "$work_dir/pv.json"
jq -n --arg name "$pvc_out_name" --arg ns "$namespace" --arg pv "$pv_name" \
      --arg size "$backup_volume_size" --arg run_id "$run_id" --arg source "$src_volume_handle" '
    {
        apiVersion: "v1",
        kind: "PersistentVolumeClaim",
        metadata: {
            name: $name,
            namespace: $ns,
            labels: {
                "homelab/restore-check-run": $run_id,
                "homelab/restore-check-source-volume": $source
            }
        },
        spec: {
            accessModes: ["ReadWriteOnce"],
            resources: {requests: {storage: $size}},
            volumeName: $pv,
            storageClassName: "longhorn"
        }
    }' > "$work_dir/pvc.json"
kubectl "${kubectl_args[@]}" create -f "$work_dir/pv.json" -o json > "$work_dir/pv-created.json"
kubectl "${kubectl_args[@]}" -n "$namespace" create -f "$work_dir/pvc.json" -o json > "$work_dir/pvc-created.json"
pv_uid=$(jq -r '.metadata.uid' "$work_dir/pv-created.json")
pvc_uid_out=$(jq -r '.metadata.uid' "$work_dir/pvc-created.json")
printf 'Created PV %s (UID %s) and PVC %s/%s (UID %s). Waiting for binding (timeout %ss)...\n' \
    "$pv_name" "$pv_uid" "$namespace" "$pvc_out_name" "$pvc_uid_out" "$bind_timeout"

deadline=$((SECONDS + bind_timeout))
bound=false
while (( SECONDS < deadline )); do
    phase=$(kubectl "${kubectl_args[@]}" -n "$namespace" get pvc "$pvc_out_name" -o jsonpath='{.status.phase}')
    if [[ "$phase" == "Bound" ]]; then
        bound=true
        break
    fi
    sleep "$poll_interval"
done
if [[ "$bound" != true ]]; then
    printf 'INCOMPLETE: PVC %s/%s not Bound within %ss. Resources kept for inspection.\n' \
        "$namespace" "$pvc_out_name" "$bind_timeout" >&2
    exit 4
fi
printf 'PVC %s/%s is Bound to PV %s.\n' "$namespace" "$pvc_out_name" "$pv_name"

# Goss ConfigMap and one-shot validation pod with a read-only mount.
kubectl "${kubectl_args[@]}" -n "$namespace" create configmap "$configmap_name" \
    --from-file=goss.yaml="$work_dir/goss.yaml" -o json > "$work_dir/configmap-created.json"
configmap_uid=$(jq -r '.metadata.uid' "$work_dir/configmap-created.json")
kubectl "${kubectl_args[@]}" -n "$namespace" label configmap "$configmap_name" \
    "$label_key=$run_id" "$source_label_key=$src_volume_handle" --overwrite >/dev/null
printf 'Created ConfigMap %s/%s (UID %s) with the goss file.\n' "$namespace" "$configmap_name" "$configmap_uid"

jq -n --arg name "$pod_name" --arg ns "$namespace" --arg pvc_name "$pvc_out_name" \
      --arg cm "$configmap_name" --arg image "$image" \
      --arg run_id "$run_id" --arg source "$src_volume_handle" '
    {
        apiVersion: "v1",
        kind: "Pod",
        metadata: {
            name: $name,
            namespace: $ns,
            labels: {
                "homelab/restore-check-run": $run_id,
                "homelab/restore-check-source-volume": $source
            }
        },
        spec: {
            restartPolicy: "Never",
            containers: [{
                name: "verify",
                image: $image,
                command: ["goss"],
                args: ["-g", "/goss/goss.yaml", "validate"],
                volumeMounts: [
                    {name: "data", mountPath: "/mnt", readOnly: true},
                    {name: "goss", mountPath: "/goss", readOnly: true}
                ]
            }],
            volumes: [
                {name: "data", persistentVolumeClaim: {claimName: $pvc_name, readOnly: true}},
                {name: "goss", configMap: {name: $cm}}
            ]
        }
    }' > "$work_dir/pod.json"
kubectl "${kubectl_args[@]}" -n "$namespace" create -f "$work_dir/pod.json" -o json > "$work_dir/pod-created.json"
pod_uid=$(jq -r '.metadata.uid' "$work_dir/pod-created.json")
printf 'Created validation pod %s/%s (UID %s, read-only mount). Waiting for goss (timeout %ss)...\n' \
    "$namespace" "$pod_name" "$pod_uid" "$verify_timeout"

deadline=$((SECONDS + verify_timeout))
verified=false
while (( SECONDS < deadline )); do
    phase=$(kubectl "${kubectl_args[@]}" -n "$namespace" get pod "$pod_name" -o jsonpath='{.status.phase}')
    case "$phase" in
        Succeeded) verified=true; break ;;
        Failed)
            printf 'VALIDATION FAILED: pod %s/%s exited Failed. Goss output follows.\n' "$namespace" "$pod_name" >&2
            kubectl "${kubectl_args[@]}" -n "$namespace" logs "$pod_name" >&2
            exit 4 ;;
    esac
    sleep "$poll_interval"
done
if [[ "$verified" != true ]]; then
    printf 'INCOMPLETE: validation pod %s/%s did not finish within %ss. Resources kept for inspection.\n' \
        "$namespace" "$pod_name" "$verify_timeout" >&2
    exit 4
fi
kubectl "${kubectl_args[@]}" -n "$namespace" logs "$pod_name" > "$work_dir/pod-logs.txt"
cat "$work_dir/pod-logs.txt"
if ! grep -qE 'Failed: 0|^Count: [0-9]+, Failed: 0' "$work_dir/pod-logs.txt"; then
    printf 'VALIDATION FAILED: goss did not report success in pod %s/%s.\n' "$namespace" "$pod_name" >&2
    exit 4
fi

cat <<EOF
RESULT: contents verified for $namespace/$pvc_name.
  backup listed    : $backup_name_selected (created $backup_created)
  restore completed: Volume CR $volume_cr_name (UID $volume_out_uid)
  contents verified: PVC $namespace/$pvc_out_name (UID $pvc_uid_out) via pod $pod_name (UID $pod_uid)
Test resources are kept for inspection. Remove them with:
  $0 --context $context --kubeconfig $kubeconfig --namespace $namespace --pvc $pvc_name --cleanup --run-id $run_id
EOF
