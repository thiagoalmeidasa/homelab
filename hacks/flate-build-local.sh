#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
render_root="$(mktemp -d)"
render_root="$(cd -- "$render_root" && pwd -P)"
trap 'rm -rf -- "$render_root"' EXIT

cp -R "$repo_root/kubernetes" "$render_root/kubernetes"

# Exclude the external source and its Flux Kustomization from rendering only.
# An empty List keeps the Kustomize resource reference valid. The original
# manifests still receive schema validation in CI.
printf '%s\n' 'apiVersion: v1' 'kind: List' 'items: []' \
  > "$render_root/kubernetes/flux/repositories/git/casa-de-farinha-infraestrutura.yaml"

# Keep the source root inside the scanned input directory.
flate build ks --path "$render_root" --no-progress \
  --source-root "flux-system/home-kubernetes=$render_root" \
  --supply "$repo_root/hacks/flate-dummy-secrets.yaml" \
  "$@"
