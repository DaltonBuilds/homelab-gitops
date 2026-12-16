#!/usr/bin/env bash
# Validate the repository the way Flux sees it, without a cluster:
#   1. yamllint (house style; skips the generated flux-system/ files)
#   2. kubeconform on every manifest under clusters/
#   3. kustomize build of every kustomization.yaml, piped to kubeconform. Components are
#      skipped: they build only inside the kustomizations that include them, which are checked.
# Kubernetes kinds use kubeconform's default schemas; Flux kinds use the CRD schemas from the
# same Flux release as mise.toml. Kinds from charts installed later have no schema yet and are
# skipped (-ignore-missing-schemas); add their schemas here when they matter.
set -euo pipefail
cd "$(dirname "$0")/.."

yamllint .

flux_version="$(flux version --client | awk '{print $2}')"
schemas="$(mktemp -d)"
trap 'rm -rf "$schemas"' EXIT
mkdir -p "$schemas/master-standalone-strict"
curl -fsSL "https://github.com/fluxcd/flux2/releases/download/${flux_version}/crd-schemas.tar.gz" \
  | tar -xzf - -C "$schemas/master-standalone-strict"

kubeconform_args=(-strict -summary -ignore-missing-schemas
  -schema-location default -schema-location "$schemas")

echo "== cluster manifests"
find clusters -type f -name '*.yaml' ! -name kustomization.yaml -print0 \
  | xargs -0 kubeconform "${kubeconform_args[@]}"

echo "== kustomize builds"
while IFS= read -r -d '' file; do
  dir="$(dirname "$file")"
  if grep -q '^kind: Component$' "$file"; then
    echo "-- $dir (component; checked where it is included)"
    continue
  fi
  echo "-- $dir"
  kubectl kustomize "$dir" | kubeconform "${kubeconform_args[@]}" -
done < <(find . -type f -name kustomization.yaml -not -path './.git/*' -print0)
