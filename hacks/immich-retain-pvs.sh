#!/usr/bin/env bash
# Protect the two existing Immich volumes. No PVC or workload is changed.
set -euo pipefail

usage() {
    printf '%s\n' \
        "Usage: $0 --context CONTEXT --kubeconfig FILE [--apply]" \
        "Default: validate both bindings and run server-side dry-run patches." \
        "--apply saves only the two PV reclaim-policy changes."
}

context=""
kubeconfig=""
apply=false
while [[ $# -gt 0 ]]; do
    case "$1" in
        --context|--kubeconfig)
            if [[ $# -lt 2 || -z "$2" || "$2" == --* ]]; then
                usage >&2
                exit 1
            fi
            if [[ "$1" == --context ]]; then
                context="$2"
            else
                kubeconfig="$2"
            fi
            shift 2
            ;;
        --apply) apply=true; shift ;;
        --help|-h) usage; exit 0 ;;
        *) usage >&2; exit 1 ;;
    esac
done

if [[ -z "$context" || -z "$kubeconfig" ]]; then
    usage >&2
    exit 1
fi
for dependency in kubectl jq; do
    if ! command -v "$dependency" >/dev/null 2>&1; then
        printf 'ERROR: %s is required.\n' "$dependency" >&2
        exit 1
    fi
done

kubectl_args=(--context "$context" --kubeconfig "$kubeconfig" --request-timeout=30s)
namespaces=(default databases)
claims=(immich-machine-learning-cache cnpg-immich-1)
volumes=()
completed=()
work_dir=$(mktemp -d "${TMPDIR:-/tmp}/immich-retain-pvs.XXXXXXXX")
cleanup() {
    local result=$?
    rm -rf -- "$work_dir"
    if [[ $result -ne 0 ]]; then
        printf 'Stopped. No further changes will be attempted.\n' >&2
        if [[ ${#completed[@]} -gt 0 ]]; then
            printf 'Saved Retain policy on: %s\n' "${completed[*]}" >&2
        fi
    fi
}
trap cleanup EXIT

printf 'Context: %s; mode: %s\n' "$context" "$([[ "$apply" == true ]] && printf apply || printf dry-run)"

# Check both bindings before the first patch. Claim UIDs prevent a stale binding
# from selecting a replacement PVC with the same name.
for i in 0 1; do
    namespace=${namespaces[$i]}
    claim=${claims[$i]}
    kubectl "${kubectl_args[@]}" -n "$namespace" get pvc "$claim" -o json > "$work_dir/$i-pvc.json"
    jq -e --arg name "$claim" --arg namespace "$namespace" '
        .metadata.name == $name and .metadata.namespace == $namespace
        and (.metadata.uid | type == "string" and length > 0)
        and .metadata.deletionTimestamp == null
        and .status.phase == "Bound"
        and .spec.storageClassName == "longhorn"
        and (.spec.volumeName | type == "string" and length > 0)
    ' "$work_dir/$i-pvc.json" >/dev/null
    volume=$(jq -r '.spec.volumeName' "$work_dir/$i-pvc.json")
    uid=$(jq -r '.metadata.uid' "$work_dir/$i-pvc.json")
    kubectl "${kubectl_args[@]}" get pv "$volume" -o json > "$work_dir/$i-pv.json"
    jq -e --arg volume "$volume" --arg name "$claim" --arg namespace "$namespace" --arg uid "$uid" '
        .metadata.name == $volume
        and (.metadata.uid | type == "string" and length > 0)
        and .metadata.deletionTimestamp == null
        and .status.phase == "Bound"
        and .spec.csi.driver == "driver.longhorn.io"
        and (.spec.csi.volumeHandle | type == "string" and length > 0)
        and .spec.claimRef.name == $name and .spec.claimRef.namespace == $namespace
        and .spec.claimRef.uid == $uid
        and (.spec.persistentVolumeReclaimPolicy == "Delete" or .spec.persistentVolumeReclaimPolicy == "Retain")
    ' "$work_dir/$i-pv.json" >/dev/null
    volumes+=("$volume")
    printf 'Checked %s/%s -> %s (PVC UID %s)\n' "$namespace" "$claim" "$volume" "$uid"
done

for i in 0 1; do
    volume=${volumes[$i]}
    # Test the PV UID and claimRef again on the API server to catch a binding
    # change between the preflight reads and this patch.
    jq '[
        {op:"test", path:"/metadata/uid", value:.metadata.uid},
        {op:"test", path:"/spec/claimRef", value:.spec.claimRef},
        {op:"test", path:"/spec/csi/volumeHandle", value:.spec.csi.volumeHandle},
        {op:"test", path:"/spec/persistentVolumeReclaimPolicy", value:.spec.persistentVolumeReclaimPolicy},
        {op:"replace", path:"/spec/persistentVolumeReclaimPolicy", value:"Retain"}
    ]' "$work_dir/$i-pv.json" > "$work_dir/$i-patch.json"
    patch_args=(--type=json --patch-file "$work_dir/$i-patch.json" -o json)
    if [[ "$apply" == false ]]; then
        patch_args+=(--dry-run=server)
    fi
    kubectl "${kubectl_args[@]}" patch pv "$volume" "${patch_args[@]}" > "$work_dir/$i-result.json"
    if [[ "$apply" == true ]]; then
        completed+=("$volume")
    fi
    jq -e --slurpfile before "$work_dir/$i-pv.json" '
        .metadata.uid == $before[0].metadata.uid
        and .spec == ($before[0].spec | .persistentVolumeReclaimPolicy = "Retain")
    ' "$work_dir/$i-result.json" >/dev/null

    kubectl "${kubectl_args[@]}" -n "${namespaces[$i]}" get pvc "${claims[$i]}" -o json > "$work_dir/$i-after-pvc.json"
    jq -e --slurpfile before "$work_dir/$i-pvc.json" '
        .metadata.uid == $before[0].metadata.uid and .spec == $before[0].spec
        and .metadata.deletionTimestamp == null and .status.phase == "Bound"
    ' "$work_dir/$i-after-pvc.json" >/dev/null
    kubectl "${kubectl_args[@]}" get pv "$volume" -o json > "$work_dir/$i-after-pv.json"
    expected=$(jq -r '.spec.persistentVolumeReclaimPolicy' "$work_dir/$i-pv.json")
    if [[ "$apply" == true ]]; then expected=Retain; fi
    jq -e --arg expected "$expected" --slurpfile before "$work_dir/$i-pv.json" '
        .metadata.uid == $before[0].metadata.uid
        and .metadata.deletionTimestamp == null and .status.phase == "Bound"
        and .spec == ($before[0].spec | .persistentVolumeReclaimPolicy = $expected)
    ' "$work_dir/$i-after-pv.json" >/dev/null
    printf 'Verified %s: %s (%s)\n' "$volume" "$expected" "$([[ "$apply" == true ]] && printf saved || printf unchanged)"
done
