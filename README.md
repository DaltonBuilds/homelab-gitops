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
  configs/              # objects that need the controllers' CRDs (StorageClasses, secret stores, ...)
apps/
  base/<app>/           # shared manifests per app
  homelab-prod/         # the apps homelab-prod runs, with its patches
```

Flux applies `infra-controllers`, then `infra-configs`, then `apps` (`dependsOn`, with `wait: true`),
so a config never lands before the CRD it needs.

## Rules

- **No secrets in Git, encrypted or not.** Secrets come from OpenBao through External Secrets
  Operator; see [Secrets](#secrets).
- **Pin every version**: Helm chart versions, image tags, the Flux release. There is no Renovate yet,
  so versions are bumped by hand in a pull request.
- Every YAML file starts with `---` (generated `flux-system/` files excepted). `mise run lint`
  runs `scripts/validate.sh`: yamllint, then kubeconform against the Kubernetes and Flux schemas
  for every manifest and every kustomize build. CI runs the same check on each pull request,
  and `main` requires it to pass.
- Changes go through pull requests. `flux-system/` changes only through `flux bootstrap`.

## Secrets

External Secrets Operator (`infrastructure/controllers/external-secrets`, HOMELAB-109) copies
values from OpenBao KV into Kubernetes Secrets. Git holds only the `ExternalSecret` that names
them.

- **One store.** `ClusterSecretStore/openbao` (`infrastructure/configs/external-secrets`) logs in to
  `auth/k8s-homelab-prod` as role `eso`, whose policy reads `secret/k8s/homelab-prod/*` and nothing
  else. Apps use it and don't create their own SecretStores.
- **One KV path per app:** `secret/k8s/homelab-prod/<app>/<name>`, for example
  `secret/k8s/homelab-prod/miniflux/db` with fields `username` and `password`. In an
  `ExternalSecret` the key is relative to the `secret` mount: `k8s/homelab-prod/miniflux/db`.
- **Isolation is per cluster, not per app.** Any namespace's `ExternalSecret` can read any path
  under the cluster's prefix. Put only homelab-prod app secrets there.
- **Seeding is done outside Git, by the owner.** Use the root token on an OpenBao node's localhost from a plain
  terminal, never a file in a repo or a value on a command line. A generated value:
  `openbao/kv-seed-random.sh k8s/homelab-prod/<app>/<name> <field>` in homelab-infra. A chosen
  value: `bao kv put -mount=secret k8s/homelab-prod/<app>/<name> <field>=-` on the node, typing the
  value on stdin.
- **Rotation:** write a new KV version. ESO picks it up within the `ExternalSecret`'s
  `refreshInterval` (use `1h` unless the app needs faster); pods that read the Secret only at
  start need a restart.

```yaml
---
apiVersion: external-secrets.io/v1
kind: ExternalSecret
metadata:
  name: miniflux-db
  namespace: miniflux
spec:
  refreshInterval: 1h
  secretStoreRef:
    kind: ClusterSecretStore
    name: openbao
  target:
    name: miniflux-db
  dataFrom:
    - extract:
        key: k8s/homelab-prod/miniflux/db
```

Check: `kubectl -n <ns> get externalsecret` shows `SecretSynced`. A path outside the prefix shows
`SecretSyncedError` with OpenBao's `permission denied`. homelab-infra `openbao/eso-check.sh`
tests the whole path end to end.

## Certificates

cert-manager (`infrastructure/controllers/cert-manager`, HOMELAB-111) issues TLS certificates
from OpenBao's intermediate CA, which chains to the offline homelab root. Workstations and nodes
already trust that root; nothing outside the homelab does. There is no public issuer.

- **One issuer:** `ClusterIssuer/openbao-internal` (`infrastructure/configs/cert-manager`). It
  logs in to `auth/k8s-homelab-prod` as role `cert-manager` and may only sign with PKI role
  `homelab-prod-ingress`.
- **Names:** subdomains of `prod.homelab.internal`, including the wildcard
  `*.prod.homelab.internal`. Anything else is refused, `vault*.homelab.internal` included.
- **Keys must be ECDSA P-256.** cert-manager defaults to RSA, which the role refuses, so set
  `privateKey.algorithm: ECDSA` (on a Gateway, the annotation
  `cert-manager.io/private-key-algorithm: ECDSA`).
- **Lifetime:** at most 7 days, whatever the Certificate asks for. cert-manager renews at two
  thirds, so OpenBao can be down for about 2 days before anything expires. OpenBao doesn't
  store these certificates: expiry is the revocation.
- **Trust:** `tls.crt` carries the leaf and the intermediate. Clients need the homelab root
  (homelab-infra `pki/homelab-root-ca.crt`).

```yaml
---
apiVersion: cert-manager.io/v1
kind: Certificate
metadata:
  name: miniflux-tls
  namespace: miniflux
spec:
  secretName: miniflux-tls
  dnsNames:
    - miniflux.prod.homelab.internal
  privateKey:
    algorithm: ECDSA
    size: 256
    rotationPolicy: Always
  issuerRef:
    group: cert-manager.io
    kind: ClusterIssuer
    name: openbao-internal
```

Check: `kubectl -n <ns> get certificate` shows `Ready`. When it doesn't,
`kubectl -n <ns> describe certificaterequest` shows OpenBao's reason, for example
`... not allowed by this role`. homelab-infra `openbao/cert-manager-check.sh` tests issuance,
renewal and refusals end to end.

## Gateway

Apps are reached through one Cilium Gateway, `gateway/prod` (`infrastructure/configs/gateway`,
HOMELAB-113), at `https://<app>.prod.homelab.internal`.

- **Address:** `192.168.50.240`, held for the Gateway alone by pool `homelab-prod-gateway`
  (`infrastructure/configs/cilium-lb`). UniFi DNS points `*.prod.homelab.internal` there, and
  BGP announces it to UniFi. Over Tailscale it is reachable on 80/443 (homelab-infra
  `tailscale/policy.hujson`, `prod-lb`).
- **TLS:** the Gateway terminates it with `Certificate/prod-wildcard` (`*.prod.homelab.internal`,
  from `openbao-internal`). Apps serve plain HTTP inside the cluster and never reference that
  Secret. A name with two labels under `prod.` (`a.b.prod.homelab.internal`) isn't covered.
- **HTTP:** port 80 only answers with a 301 to HTTPS.
- **Routes:** only from namespaces labelled `homelab.internal/gateway: prod`, only `HTTPRoute`,
  only on listener `https`.
- **CRDs:** Gateway API v1.6.3, standard channel (`infrastructure/controllers/gateway-api`), the
  release Cilium 1.20 is built against. Move the pin only together with Cilium
  (homelab-infra `rke2_version`). Cilium's Gateway API support is on in homelab-infra's `rke2`
  role.

`apps/base/whoami` is the pattern for an app:

```yaml
---
apiVersion: v1
kind: Namespace
metadata:
  name: whoami
  labels:
    homelab.internal/gateway: prod
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: whoami
  namespace: whoami
spec:
  parentRefs:
    - name: prod
      namespace: gateway
      sectionName: https
  hostnames:
    - whoami.prod.homelab.internal
  rules:
    - backendRefs:
        - name: whoami
          port: 80
```

Check: `kubectl -n gateway get gateway prod` shows the address and `PROGRAMMED True`;
`kubectl -n <ns> get httproute <name> -o yaml` shows `Accepted` and `ResolvedRefs` under
`status.parents`. Then `curl https://whoami.prod.homelab.internal` (with the homelab root
trusted) and `curl -I http://whoami.prod.homelab.internal` (a 301).

## Tools

```bash
mise install    # flux, kubectl, yamllint, pre-commit
pre-commit install
```

The kubeconfig comes from homelab-infra (`~/.kube/homelab-prod.yaml`, credentials from `pass`).

## Bootstrap (homelab-prod)

Done once, on 2026-12-05. The GitHub token is used only while the command runs, to add a read-only
deploy key to this repository; the cluster keeps only that key. Bootstrap pushes to `main`
directly, so a fresh bootstrap (a rebuilt cluster) needs the `main` ruleset disabled for the
duration.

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

## Upgrading Flux

Upgrades go through a pull request like any other change, and Flux then upgrades itself:

1. Bump `flux2` in `mise.toml` and run `mise install`.
2. Regenerate the components:
   `flux install --export > clusters/homelab-prod/flux-system/gotk-components.yaml`
3. Open a PR; after it merges, `flux check` shows the new version.

## Checks

```bash
flux --context homelab-prod check
flux --context homelab-prod get sources git
flux --context homelab-prod get kustomizations
flux --context homelab-prod get helmreleases -A
```
