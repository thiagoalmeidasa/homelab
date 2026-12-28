# Immich v4 migration

Use two migration PRs in this order. Keep the renderer path fix in a separate
third PR. Review and approve commit messages and PR text before posting them.

1. Add the PV protection script, its tests, and this runbook together with the
   app-template OCI 5.5.2 upgrade. Run the PV pre-step before merging this PR.
   Keep both Immich images on v3.4.3.
2. Upgrade both Immich images to v4.0.1 and add the server cache.

Stop on any error or departure from these steps. Record what changed, the exact
error, and what remains. Request guidance before another attempt. Do not delete
PVCs, uninstall the releases, or use a blanket Helm force upgrade.

## Recorded baseline

The read-only inspection on 2026-12-28 found:

| Item | Baseline |
| --- | --- |
| Kubernetes context | `k3s-home` |
| Server and ML images | v3.4.3 |
| Both Helm charts | app-template 3.7.3 |
| Photo directory | `nfs.lan:/volume1/k8s//immich` |
| Container media path | `/usr/src/app/upload` |
| ML cache | `default/immich-machine-learning-cache`, 10 GiB, Longhorn, RWO |
| Database | `databases/cnpg-immich`, PostgreSQL 17.5, VectorChord 0.4.3 |
| Database claim | `databases/cnpg-immich-1`, 10 GiB, Longhorn, RWO |
| Backup plugin | Last successful backup: 2026-12-27 05:46:41 UTC |

| Claim | PVC UID | PV / Longhorn volume handle |
| --- | --- | --- |
| ML cache | `0266ee61-5c88-4ce6-a8f1-dd1bcdd18dda` | `pvc-0266ee61-5c88-4ce6-a8f1-dd1bcdd18dda` |
| Database | `57e8670e-7255-426d-9f27-ff270bdfa89e` | `pvc-57e8670e-7255-426d-9f27-ff270bdfa89e` |

Recheck this baseline before each stage. The ML PVC has Helm's `keep` annotation.
Both PVs initially have reclaim policy `Delete`. No ML Longhorn backup was
recorded. The database has a Longhorn backup as well as CNPG plugin backups.
These observations do not prove that a restore will work.

PostgreSQL 17 and VectorChord 0.4.3 can stay in place for this migration. Do not
apply the Docker Compose PostgreSQL upgrade-container steps to CloudNativePG.
See the [Immich v4 guide](https://immich.app/blog/v4-migration).

## 1. Protect the current PVs

Run from the repository root. Set an explicit context and kubeconfig:

```bash
IMMICH_CONTEXT=k3s-home
IMMICH_KUBECONFIG=/Users/thiagoalmeida/.kube/config
kc() { kubectl --context "$IMMICH_CONTEXT" --kubeconfig "$IMMICH_KUBECONFIG" "$@"; }
fx() { flux --context "$IMMICH_CONTEXT" --kubeconfig "$IMMICH_KUBECONFIG" "$@"; }

bash hacks/immich-retain-pvs.sh \
  --context "$IMMICH_CONTEXT" --kubeconfig "$IMMICH_KUBECONFIG"
```

The default mode checks both PVC-to-PV bindings, submits server-side dry-run
patches, and confirms that live policies and bindings did not change. Check the
printed names and UIDs against the baseline. If a target differs, stop.

After the PV protection changes are reviewed, and before the combined chart PR
is merged, run:

```bash
bash hacks/immich-retain-pvs.sh \
  --context "$IMMICH_CONTEXT" --kubeconfig "$IMMICH_KUBECONFIG" --apply
```

Require both PVs to report `Retain`, with the same PVC UIDs, PV names, and storage
handles. Leave the policies at `Retain` after migration. The script can run again
after a successful run. If it fails, get guidance before repeating it; the first
PV may already have changed.

`Retain` keeps backing storage after claim deletion. It does not keep a deleted
claim bound and does not provide a backup. Keep the existing PVC objects.
Changing a StorageClass would not update these existing PVs.

## 2. Chart upgrade preparation

Use an Immich-only OCIRepository named `app-template-immich` in `flux-system`.
Pin app-template 5.5.2 to:

```text
sha256:81aab42275a1cbb1f627d1eda582c76a9f156437868876db83bef20b6d857c70
```

Keep the shared OCIRepository unchanged. Keep both application images on the
baseline v3.4.3 digests for this PR. Preserve the release and Service names,
NFS source, media path, OAuth secret mount, and CNPG configuration.

Set the ML cache `forceRename` to `immich-machine-learning-cache`. Without this
override, chart 5.5.2 creates a different claim named `immich-machine-learning`.
Keep the current claim chart-managed, with `retain: true`, 10 GiB, Longhorn, and
ReadWriteOnce. Do not change to `existingClaim` or transfer claim ownership.

The [v3-to-v4 chart guide](https://bjw-s-labs.github.io/helm-charts/docs/app-template/upgrades/3-to-4/)
requires Deployment recreation because controller selector labels change from
`app.kubernetes.io/component` to `app.kubernetes.io/controller`.
The [v4-to-v5 guide](https://bjw-s-labs.github.io/helm-charts/docs/app-template/upgrades/4-to-5/)
also changes ServiceAccount and monitoring defaults. Check them in the render.

Before merging the chart PR, save the old release manifests, values, desired
Git revision, and storage baseline to a private directory outside the repo.
Use directory permissions 0700 and file permissions 0600. Helm values can
contain private configuration. Do not commit the exports.

Validate the PR's YAML, Helm values, and rendered resources. Require:

- Both images remain on v3.4.3.
- The ML PVC name and spec remain unchanged, including `retain: true`.
- Both Services keep their names and ports; the HTTPRoutes still target them.
- The NFS and OAuth mounts remain unchanged.
- Service selectors match new pod labels; the PDB and spread constraints match.
- The ServiceMonitor still selects the server metrics Service and produces the
  expected `job="immich-server"` label.
- Both controllers use `Recreate`. There is no database resource change.

## 3. Maintenance and backup gate

Use this gate before the chart upgrade and repeat it before the v4 upgrade.
Block external uploads and API writes for the window. Suspend the Immich
Kustomization, then suspend both HelmReleases:

```bash
fx suspend kustomization cluster-apps-immich -n flux-system
fx suspend helmrelease immich-server -n default
fx suspend helmrelease immich-machine-learning -n default
kc -n default scale deployment immich-server immich-machine-learning --replicas=0
kc -n default wait --for=delete pod \
  -l 'app.kubernetes.io/instance in (immich-server,immich-machine-learning)' \
  --timeout=10m
```

Confirm that no other process writes to the Immich media directory or database.
Keep CloudNativePG running. Request a fresh plugin backup after the writers stop:

```bash
IMMICH_BACKUP="immich-pre-upgrade-$(date -u +%Y%m%d%H%M%S)"
kc -n databases create -f - <<EOF
apiVersion: postgresql.cnpg.io/v1
kind: Backup
metadata:
  name: ${IMMICH_BACKUP}
spec:
  cluster:
    name: cnpg-immich
  method: plugin
  pluginConfiguration:
    name: barman-cloud.cloudnative-pg.io
EOF
kc -n databases wait --for=jsonpath='{.status.phase}'=completed \
  "backup/$IMMICH_BACKUP" --timeout=30m
```

Take a NAS snapshot of the complete Immich directory, including hidden files,
originals, profiles, and generated files. Verify a current independent backup
of that directory, using the existing Kopia backup where available. An rsync
mirror with `--delete` is not a historical recovery point.

Before any upgrade, test a media restore to separate storage and a CNPG restore
to a separate cluster. Check photo checksums, restored extension versions, and
representative database records. Record the backup ID, recovery target, snapshot
ID, restore commands, elapsed time, and results in a private maintenance record.
The tested procedure must include how to point Immich at the restored database.
Do not restore over the live source as a test.

Record the ML cache contents and take a Longhorn snapshot if they must be
restored. The models can be downloaded again, but the migration must preserve
the existing claim and binding.

Keep uploads closed until validation passes. If any backup or restore check
fails, stop before upgrading.

## 4. Recreate only the Deployments for the chart upgrade

After the backup gate, merge only the reviewed chart PR. Reconcile the Git source
and the root Kustomization so the new OCI source is created. Resume the app
Kustomization without waiting for workload readiness; the HelmReleases must
remain suspended while their new desired specs load:

```bash
fx reconcile kustomization cluster -n flux-system --with-source
fx resume kustomization cluster-apps-immich -n flux-system --wait=false
kc -n default wait --for=jsonpath='{.spec.chartRef.name}'=app-template-immich \
  helmrelease/immich-server helmrelease/immich-machine-learning --timeout=5m
kc -n default get helmrelease immich-server immich-machine-learning -o yaml
```

Before deleting anything, check that **both** HelmReleases still have
`spec.suspend: true`, refer to `app-template-immich`, and specify v3.4.3 images.
Check that the OCIRepository is Ready at the recorded digest. If either release
is not suspended, stop. Do not add a suspend value to Git that would later
overwrite the manual resume.

```bash
kc -n default delete deployment immich-server immich-machine-learning --wait=true
fx resume helmrelease immich-machine-learning -n default
fx reconcile helmrelease immich-machine-learning -n default
fx resume helmrelease immich-server -n default
fx reconcile helmrelease immich-server -n default
kc -n default rollout status deployment/immich-machine-learning --timeout=15m
kc -n default rollout status deployment/immich-server --timeout=15m
```

Require both releases to be Ready on chart 5.5.2 and application v3.4.3. Compare
PVC UIDs, PV names, storage handles, and NFS mounts with the baseline. Require
both original PVs to remain `Retain` and `Bound`. Run the acceptance checks below
before reopening access or starting the next PR.

## 5. Immich v4 preparation and rollout

Merge this PR only after the chart stage passes:

- Pin server v4.0.1 to
  `sha256:f77527b0defb6cb2a031913d654664096258383d80888cae77c15661b9593907`.
- Pin ML v4.0.1 to
  `sha256:0d8d2f2fcb6da353f4b1ed033300f96748b4a22153bea0d7c47f95053637ccc5`.
- Add a separate 5 GiB Longhorn RWO claim named `immich-server-cache`, retain it,
  and mount it at server `/cache`. Confirm that its backing disks are suitable
  for cache I/O. The contents are disposable; do not move photos into it.
- Keep the media location and the existing 10 GiB ML cache unchanged. Check ML
  cache free space and access to model-download hosts. Set model revision `v2`.
- Use `IMMICH_CONFIG_LOGGING_LEVEL` for server logging and
  `IMMICH_CONFIG_MACHINE_LEARNING_URLS` for the ML URL list. Keep the JSON OAuth
  configuration file and secret reference unchanged.
- Set upgrade remediation retries to zero and `remediateLastFailure: false` on
  both releases. A database migration must not trigger an automatic image
  rollback.

Review every item in the [v4 migration guide](https://immich.app/blog/v4-migration)
and record applicable or not applicable in the maintenance record:

| Item | Required check |
| --- | --- |
| PostgreSQL / VectorChord | Keep PG17 and installed VectorChord 0.4.3; no Compose upgrade image. |
| Server cache | New `/cache` mount is writable and separate from the media directory. |
| ML v2 | New models download, fit the cache, load, and return search/face results. |
| Layered config | Privately export saved admin settings; review settings previously hidden by the OAuth-only file. |
| Environment variables | Check the current names and list encoding in the environment-variable reference. |
| Mobile | Upgrade v2 clients to v3 or v4 before the server upgrade. |
| Helmet headers | Test custom map hosts, iframe use, and both routes; use specific policy exceptions if needed. |
| Form bodies / OpenAPI | Custom clients send JSON where required and support OpenAPI 3.1. |
| Search | Replace page pagination with cursor/nextCursor where needed. |
| Asset responses | Remove reliance on `resized`; use the original-download endpoint instead of the `original` media-size value. |
| Album / jobs | Use the actual user ID instead of `me`; update `LibraryRemoveAsset` to `LibraryOfflineAssets`. |
| Admin config API | Account for PATCH support and the announced PUT removal schedule. |
| Birth dates / passwords | Send date-only birth dates; do not send empty passwords. |
| Shared links | Set `allowUpload: true` explicitly when upload access is intended. |
| Nullable fields | Audit all listed user, session, album, person, and profile fields; do not assume empty strings. |

Repeat the maintenance and backup gate. Merge the reviewed v4 PR while the app
Kustomization and releases are suspended. Resume the Kustomization to load the
new specs, as in the chart stage. Wait for the intended image tags to appear:

```bash
kc -n default wait \
  --for=jsonpath='{.spec.values.controllers.immich-server.containers.app.image.tag}'=v4.0.1@sha256:f77527b0defb6cb2a031913d654664096258383d80888cae77c15661b9593907 \
  helmrelease/immich-server --timeout=5m
kc -n default wait \
  --for=jsonpath='{.spec.values.controllers.immich-machine-learning.containers.main.image.tag}'=v4.0.1@sha256:0d8d2f2fcb6da353f4b1ed033300f96748b4a22153bea0d7c47f95053637ccc5 \
  helmrelease/immich-machine-learning --timeout=5m
```

Confirm that both releases remain suspended and automatic rollback is disabled.

At this point both Deployments must still have zero replicas and no pods. Resume
and reconcile ML first, then the server, using the commands from the chart
stage. No Deployment deletion is needed for this image upgrade. Allow the new
models and database migrations to finish. Inspect logs for migration errors and
schema drift. Rebuild vector indexes only if the release requires it or logs
show that it is needed.

## Acceptance checks

For each upgrade stage:

- Both Flux releases and the OCI source are Ready at the intended versions.
- Both original PVC UIDs, PV names, handles, and NFS mounts match the baseline.
- The database is healthy and backup archiving is still working.
- Server probes pass. Both `/server/ping` and `/api/server/ping` returned 200
  before migration; test the configured probe against the upgraded server.
- OAuth login, albums, representative original downloads, thumbnails, and video
  playback work. Compare baseline asset and album counts before test uploads.
- Smart search and face recognition work with the loaded models.
- Internal and public routes, mobile sync, and security headers work.
- The server metrics target is up with `job="immich-server"`; existing alerts and
  dashboards still select it.
- After the v4 stage, the new server cache claim is Bound and mounted at `/cache`.

Permit one controlled upload while normal client access remains blocked. Check
its original file, thumbnail, and database entry. Then reopen access. Keep the
recovery points until the agreed observation period ends. Treat later deletion
of backups or retained volumes as separate work.

## Recovery

For a chart-stage failure, keep access blocked and suspend reconciliation. Use
the reviewed chart-only reversal to restore app-template 3.7.3 and the recorded
v3.4.3 images. Load the old desired specs while the releases remain suspended,
delete only the two stopped Deployments, then resume the releases. Preserve both
PVCs and the NFS directory. Verify the baseline again.

For a v4 failure after database migration, keep all writes stopped. Use the
backup restoration procedure tested at the maintenance gate. Restore a matching
database and media recovery point, point Immich at the restored database as
tested, and restore the recorded v3.4.3 images on chart 5.5.2. Do not downgrade
the images against a migrated database or restore over the only recovery copy.
Record any controlled test upload that must be recovered separately.

Any failure requires guidance before another attempt. Do not improvise claim
deletion, rebinding, or database recovery commands during the incident.

## Local verification

```bash
bash -n hacks/immich-retain-pvs.sh
shellcheck hacks/immich-retain-pvs.sh
PYTHONDONTWRITEBYTECODE=1 python3 -m unittest discover -s hacks/tests -p 'test_immich_retain_pvs.py' -v
flux schema validate kubernetes --config .fluxschema.yml
bash hacks/flate-build-local.sh > /private/tmp/immich-rendered.yaml
flux schema validate /private/tmp/immich-rendered.yaml --config .fluxschema.yml
```

Also render and validate both HelmReleases against the pinned chart. Compare the
storage resources and mounts with the old render before each stage. The unit
tests use a fake kubectl and never contact the cluster.
