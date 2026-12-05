# homelab-gitops

Everything that runs in the homelab Kubernetes clusters, reconciled by [Flux](https://fluxcd.io).
Nothing is applied to a cluster by hand: a change merged to `main` is what changes the cluster.

Design and acceptance criteria live in [homelab-odyssey](https://github.com/DaltonBuilds/homelab-odyssey)
(Tier 2, Phase 2.12; ADR-002). The VMs and the RKE2 install come from
[homelab-infra](https://github.com/DaltonBuilds/homelab-infra). Status is tracked in YouTrack,
starting with [HOMELAB-101](https://daltonbuilds.youtrack.cloud/issue/HOMELAB-101).

> Before December 2026 this repository held the v4 homelab (k3s, ArgoCD app-of-apps, Flux on a
> mgmt VM). That history is still in Git; the last v4 commit is `9a3ffe6`.

## Clusters

| Cluster | Distribution | Flux path |
|---|---|---|
| homelab-prod | RKE2, 1 control plane + 3 workers | `clusters/homelab-prod` |

homelab-dev and homelab-mgmt come later.

## Layout

```
clusters/homelab-prod/
  flux-system/          # written by `flux bootstrap`; don't edit by hand
  infrastructure.yaml   # Kustomizations infra-controllers -> infra-configs
  apps.yaml             # Kustomization apps, after infra-configs
infrastructure/
  controllers/          # HelmRepositories, HelmReleases, CRDs
  configs/              # objects that need the controllers' CRDs (StorageClasses, issuers, ...)
apps/
  base/<app>/           # shared manifests per app
  homelab-prod/         # the apps homelab-prod runs, with its patches
```

Flux applies `infra-controllers`, then `infra-configs`, then `apps` (`dependsOn`, with `wait: true`),
so a config never lands before the CRD it needs.

## Rules

- **No secrets in Git, encrypted or not.** Secrets come from OpenBao through External Secrets
  Operator. Until ESO exists (HOMELAB-108), nothing that needs a secret is deployed.
- **Pin every version**: Helm chart versions, image tags, the Flux release. There is no Renovate yet,
  so versions are bumped by hand in a pull request.
- Every YAML file starts with `---` (generated `flux-system/` files excepted). `mise run lint`
  runs `scripts/validate.sh`: yamllint, then kubeconform against the Kubernetes and Flux schemas
  for every manifest and every kustomize build. CI runs the same check on each pull request,
  and `main` requires it to pass.
- Changes go through pull requests. `flux-system/` changes only through `flux bootstrap`.

## Tools

```bash
mise install    # flux, kubectl, yamllint, pre-commit
pre-commit install
```

The kubeconfig comes from homelab-infra (`~/.kube/homelab-prod.yaml`, credentials from `pass`).

## Bootstrap (homelab-prod)

Run once, and again to upgrade Flux. The GitHub token is used only while the command runs, to add a
read-only deploy key to this repository; the cluster keeps only that key.

```bash
export KUBECONFIG=~/.kube/homelab-prod.yaml
GITHUB_TOKEN=$(gh auth token) flux bootstrap github \
  --context=homelab-prod \
  --owner=DaltonBuilds \
  --repository=homelab-gitops \
  --personal \
  --branch=main \
  --path=clusters/homelab-prod \
  --read-write-key=false
```

Image automation controllers are left out until Harbor exists.

## Checks

```bash
flux --context homelab-prod check
flux --context homelab-prod get sources git
flux --context homelab-prod get kustomizations
flux --context homelab-prod get helmreleases -A
```
