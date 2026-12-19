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
  tenants.yaml          # Kustomization bigmvp, after infra-configs
infrastructure/
  controllers/          # HelmRepositories, HelmReleases, CRDs
  configs/              # objects that need the controllers' CRDs (StorageClasses, secret stores, ...)
apps/
  base/<app>/           # shared manifests per app
  homelab-prod/         # the apps homelab-prod runs, with its patches
components/             # kustomize Components an app includes (postgres-backup, volume-backup, homelab-root-ca)
tenants/
  bigmvp/               # big-mvp dev + staging: namespaces, RBAC, Flux sources (see big-mvp)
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

## Postgres

Apps that need Postgres get their own CloudNativePG `Cluster` in their own namespace
(`infrastructure/controllers/cloudnative-pg`, HOMELAB-115). No app runs a Postgres Deployment
or StatefulSet of its own, and apps don't share a database.

- **Image:** `ClusterImageCatalog/postgresql` (`infrastructure/configs/cloudnative-pg`) pins the
  image for each major version; a Cluster names only the major (`18`). A minor update is one
  change there.
- **Storage is NFS** (`nfs-csi`, nfs-01). Postgres on NFS is accepted for the homelab: the
  export is `sync`, NFSv4.1, and nfs-01 is a single point of failure anyway. One instance is
  the default: its volume isn't tied to a node, so the pod moves when a node drains, at the
  cost of a minute or so of downtime. A second instance only buys failover between nodes,
  on the same storage, for twice the writes.
- **Names are fixed** so the backup component needs no patches: the Cluster is `postgres`.
  CNPG then writes Secret `postgres-app` (`username`, `password`, `dbname`, `host`, `uri`, ...)
  and Secret `postgres-ca`, and creates Service `postgres-rw` for the primary.
- **Credentials** are generated by CNPG and never pass through OpenBao or Git. Dynamic
  credentials from OpenBao's database engine are deferred (0.10).

### Backups

Every Cluster backs up to Garage on garage-01 (`https://garage.homelab.internal`, bucket
`cnpg-homelab-prod`; homelab-infra HOMELAB-128) through the Barman Cloud CNPG-I plugin
(`infrastructure/controllers/plugin-barman-cloud`, HOMELAB-130). The in-tree
`barmanObjectStore` is deprecated and not used.

- **WAL is archived continuously**, so a restore can reach any moment up to the last archived
  WAL file (Postgres switches files at least every 5 minutes; CNPG's `archive_timeout`).
- **Base backups** run nightly at 02:17 UTC, and once as soon as a Cluster exists.
- **Retention** is a 14-day recovery window: any point in the last 14 days can be restored.
  garage-01's ZFS snapshots on pve-07 (every 6 h, 14 days) cover objects deleted through S3.
- **Layout:** `s3://cnpg-homelab-prod/<namespace>/<serverName>/{base,wals}`. The namespace
  prefix comes from `components/postgres-backup`; `serverName` from the Cluster's plugin
  parameters. A new Cluster won't start archiving into a folder that already holds WAL, so a
  recovered Cluster archives to a new `serverName` (`postgres-2`, ...).
- **Credentials:** one Garage key for all of homelab-prod's Postgres, its secret at
  `secret/k8s/homelab-prod/garage/cnpg` in OpenBao. ESO copies it into Secret
  `postgres-backup-s3` in each namespace, with the homelab root CA for Garage's certificate.
- Backups are on-premises only until the off-site copy (1.11c/d) exists: pve-07 holds them,
  pve-01 (nfs-01) holds the data.

### Adding Postgres to an app

Add `cluster.yaml` to `apps/base/<app>/`:

```yaml
---
apiVersion: postgresql.cnpg.io/v1
kind: Cluster
metadata:
  name: postgres
  namespace: miniflux
spec:
  instances: 1
  imageCatalogRef:
    apiGroup: postgresql.cnpg.io
    kind: ClusterImageCatalog
    name: postgresql
    major: 18
  enablePDB: false   # a PDB on one instance blocks every node drain
  storage:
    storageClass: nfs-csi
    size: 2Gi
  resources:
    requests:
      cpu: 100m
      memory: 256Mi
    limits:
      memory: 512Mi
  plugins:
    - name: barman-cloud.cloudnative-pg.io
      isWALArchiver: true
      parameters:
        barmanObjectName: garage
        serverName: postgres
  bootstrap:
    initdb:
      database: miniflux
      owner: miniflux
```

and the backups to its `kustomization.yaml`. The app must have its own `namespace.yaml`: the
component names the bucket folder after it.

```yaml
---
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
namespace: miniflux
resources:
  - namespace.yaml
  - cluster.yaml
  # ...
components:
  - ../../../components/postgres-backup
  - ../../../components/homelab-root-ca   # once, even with volume-backup too
```

Point the app at the database with the Secret's keys, for example `DATABASE_URL` from
`postgres-app`/`uri`, or `host`, `dbname`, `username` and `password` one by one. The server
certificate is signed by the Cluster's own CA, and `uri` doesn't ask for verification
(libpq's default `sslmode=prefer`). An app that verifies it mounts `ca.crt` from `postgres-ca`
and connects to `postgres-rw` with `sslmode=verify-full`. `apps/base/cnpg-test` is a working
example.

Check: `kubectl -n <ns> get cluster postgres` shows `Cluster in healthy state`, and
`kubectl -n <ns> get cluster postgres -o jsonpath='{.status.conditions[?(@.type=="ContinuousArchiving")].status}'`
shows `True`. `kubectl -n <ns> get backup` shows the first base backup `completed`. Then run
`scripts/postgres-restore-check.sh <ns>`: it takes a backup and restores it into a scratch
Cluster beside the app's, and compares every table's row count. A restore has been tested only
when it has passed.

### Restoring an app's database

A restore is a new Cluster that bootstraps from the object store. CNPG ignores `bootstrap`
on a Cluster that already exists, so the old one has to go, and its replacement is a change
in Git. Use the newest `serverName` the app has archived to; `n` below is one more.

1. If the app is still writing to a broken or empty database, stop it first, for example by
   scaling its Deployment to 0 or with `flux suspend kustomization apps`.
2. In the app's `cluster.yaml`, replace `bootstrap.initdb` with a recovery from the current
   `serverName`, and archive to a new one:

   ```yaml
     plugins:
       - name: barman-cloud.cloudnative-pg.io
         isWALArchiver: true
         parameters:
           barmanObjectName: garage
           serverName: postgres-<n>         # new; was postgres (or postgres-<n-1>)
     bootstrap:
       recovery:
         source: origin
         database: miniflux                 # as in initdb
         owner: miniflux
         # recoveryTarget:                  # to stop before a bad change instead of at the end
         #   targetTime: "2026-12-15 10:00:00+00"
     externalClusters:
       - name: origin
         plugin:
           name: barman-cloud.cloudnative-pg.io
           parameters:
             barmanObjectName: garage
             serverName: postgres           # the folder to restore from
   ```

3. Merge it. If the namespace is gone, Flux recreates it and the Cluster recovers on its own.
   If the old Cluster still exists, delete it (`kubectl -n <ns> delete cluster postgres`; its
   volume is archived on nfs-01) and Flux recreates it from Git.
4. `kubectl -n <ns> get cluster postgres` shows `Cluster in healthy state`, and
   ContinuousArchiving is `True` again; check the app's data, then `flux resume` or scale the
   app back up.
5. Leave `bootstrap.recovery` in Git: CNPG reads it only when it creates the Cluster. The next
   restore recovers from `postgres-<n>` and archives to `postgres-<n+1>`. The plugin's
   retention covers only the folder a Cluster archives to, so delete the old folder in Garage
   by hand once the new one holds 14 days.

A namespace deleted by accident comes back through Flux with the Cluster as Git describes it:
empty from `initdb`, or stale from an earlier restore's source. Either way its archiving fails,
because the folder it archives to already holds WAL, and the backups stay untouched. Stop the
app and follow the steps above from step 1.

## Volume backups

An app's files on a PVC back up with VolSync and restic to Garage on garage-01
(`infrastructure/controllers/volsync`, HOMELAB-132, ADR-015), and come back on their own: a
recreated PVC fills itself from the newest backup. Delete a namespace, let Flux recreate it,
and the app returns with its data. Databases don't go here; they're CNPG's (see
[Postgres](#postgres)). Velero, for whole-cluster recovery, comes later (Phase 4.14).

- **Backups** run nightly at 01:37 UTC, restic over the live volume (`copyMethod: Direct`).
  restic deduplicates, so a night uploads only what changed. A backup of a volume that is
  written meanwhile isn't a point-in-time copy; an empty volume isn't backed up at all.
- **Retention:** 7 daily, 4 weekly and 3 monthly snapshots; a weekly `restic prune` frees
  space. garage-01's ZFS snapshots on pve-07 (every 6 h, 14 days) cover objects deleted
  through S3.
- **Layout:** one restic repository per app at `s3://volsync-homelab-prod/<namespace>/data`.
  The namespace comes from `components/volume-backup`.
- **Credentials:** one Garage key for all of homelab-prod's volumes, its secret at
  `secret/k8s/homelab-prod/garage/volsync`. Each app has its own restic password at
  `secret/k8s/homelab-prod/volsync/<namespace>` (field `restic_password`); it encrypts the
  repository, so **losing it loses the app's backups**. OpenBao's Raft snapshots
  (homelab-infra, nfs-01) keep it. ESO puts both, with the repository URL, in Secret
  `volsync-restic` in the app's namespace.
- **Restores** use VolSync's volume populator: the PVC's `dataSourceRef` is
  `ReplicationDestination/data`, which restores once, when it is created. It restores into a
  temporary volume, snapshots it with nfs-csi (`VolumeSnapshotClass/nfs-csi`, a tar.gz on
  nfs-01) and creates the PVC from that snapshot. The snapshot stays as long as the
  ReplicationDestination: one extra, compressed copy of the volume on nfs-01.
- **Scratch space:** restic's caches and the temporary volumes use StorageClass
  `nfs-csi-scratch` (`onDelete: delete`), so they don't pile up as `archived-*` directories.
- **Movers run unprivileged**, as the app's user, and meet Pod Security "restricted": no
  namespace label or `volsync.backube/privileged-movers` annotation. The component defaults to
  65534:65534. A mover can only read files its user can read.
- Backups are on-premises only until the off-site copy (1.11c/d) exists: pve-07 holds them,
  pve-01 (nfs-01) holds the data.

### Adding backups to an app's volume

1. Seed the app's restic password once, from a plain terminal with the root token, in
   homelab-infra, before the app's first sync:

   ```bash
   openbao/kv-seed-random.sh k8s/homelab-prod/volsync/<namespace> restic_password
   ```

2. Name the app's volume `data` and give it the ReplicationDestination as its data source.
   The component copies `storage` into the restore's capacity.

   ```yaml
   ---
   apiVersion: v1
   kind: PersistentVolumeClaim
   metadata:
     name: data
     namespace: forgejo
   spec:
     storageClassName: nfs-csi
     accessModes:
       - ReadWriteOnce
     resources:
       requests:
         storage: 10Gi
     dataSourceRef:
       apiGroup: volsync.backube
       kind: ReplicationDestination
       name: data
   ```

3. Include the component. The app must have its own `namespace.yaml`: the component names the
   repository and the password's path after it.

   ```yaml
   ---
   apiVersion: kustomize.config.k8s.io/v1beta1
   kind: Kustomization
   namespace: forgejo
   resources:
     - namespace.yaml
     - pvc.yaml
     # ...
   components:
     - ../../../components/volume-backup
     - ../../../components/homelab-root-ca   # once, even with postgres-backup too
   ```

4. If the app doesn't run as 65534:65534, give the movers its user, so they can read its files
   and restored files belong to it. Patch both objects the same way:

   ```yaml
   patches:
     - target:
         group: volsync.backube
         name: data
       patch: |
         - op: replace
           path: /spec/restic/moverSecurityContext/runAsUser
           value: 1000
         - op: replace
           path: /spec/restic/moverSecurityContext/runAsGroup
           value: 1000
         - op: replace
           path: /spec/restic/moverSecurityContext/fsGroup
           value: 1000
   ```

   The app's pod should set the same `fsGroup`, with `fsGroupChangePolicy: OnRootMismatch` so
   a large volume isn't chowned on every start (nfs-csi applies `fsGroup`).

The PVC of a new app is Pending until its ReplicationDestination has run (a minute or so):
with no backup yet, restic initializes the repository and the volume starts empty. The
ReplicationSource backs it up from the next night on. `apps/base/volsync-test` is a working
example.

`dataSourceRef` is immutable. To add backups to a volume that already holds data: add the
component without the `dataSourceRef`, take a backup (a ReplicationSource copy with a
`manual` trigger, as `scripts/volume-restore-check.sh` does), then scale the app to 0, delete
the PVC, and merge the `dataSourceRef`; the PVC comes back from that backup.

Check: `kubectl -n <ns> get replicationsource data -o jsonpath='{.status.latestMoverStatus.result}'`
shows `Successful` after the first night, and `kubectl -n <ns> get replicationdestination data`
shows a `latestImage`. `scripts/volume-restore-check.sh` tests the whole path on
`volsync-test`: it writes a file, takes a backup, deletes the namespace, lets Flux recreate it
and compares every file's checksum. A restore has been tested only when it has passed. It
leaves the deleted volume as `archived-volsync-test-data-<pv>` on nfs-01; remove it by hand.

### Restoring an app's volume

- **The namespace or the PVC is gone:** let Flux recreate it. The new ReplicationDestination
  restores the newest backup.
- **Roll back a volume that still exists** (bad data, not lost data): suspend Flux
  (`flux suspend kustomization apps`), scale the app to 0, delete the PVC and the
  ReplicationDestination `data`, then resume. A new ReplicationDestination restores the
  newest backup; to restore an older one, set `spec.restic.restoreAsOf` (RFC 3339) or
  `spec.restic.previous` (1 = the one before newest) on it in Git first, and remove it
  afterwards.
- A restore uses whatever is newest in the repository. If a broken volume has been backed up
  since, restore an older one: `restic snapshots` lists them (the repository and password are
  in Secret `volsync-restic`).

## Forgejo

`apps/base/forgejo` (HOMELAB-116) runs Forgejo, the LTS line, at
`https://git.prod.homelab.internal`. It's one replica of the rootless image (1000:1000), with
data on PVC `data` (VolSync to Garage) and Postgres from CNPG (Barman to Garage). Accounts are
local and registration is closed: the admin creates users. Only Git over HTTPS works for
now; SSH would need its own LoadBalancer IP. Sign-in is required to see anything.

**Seed OpenBao before the first sync**, from a plain terminal with the root token, in
homelab-infra. Each command writes only if the path doesn't exist yet. Off the LAN, first
`export OPENBAO_SSH_JUMP=root@192.168.40.58`.

```bash
openbao/kv-seed-random.sh k8s/homelab-prod/volsync/forgejo restic_password
openbao/kv-seed-random.sh k8s/homelab-prod/forgejo/secret-key value
openbao/kv-seed-random.sh k8s/homelab-prod/forgejo/internal-token value
openbao/kv-seed-random.sh k8s/homelab-prod/forgejo/jwt-secret value base64url
openbao/kv-seed-random.sh k8s/homelab-prod/forgejo/lfs-jwt-secret value base64url
openbao/kv-seed-random.sh k8s/homelab-prod/forgejo/admin password
```

- **Keys.** The chart writes the four Forgejo keys into `app.ini` on the volume the first
  time and keeps them there. They're also in OpenBao, because `SECRET_KEY` encrypts 2FA
  secrets and other credentials in the database. Never rotate them in place.
- **Admin.** The user is `forgejo-admin`. The chart resets its password to OpenBao's on every
  start. Read it with
  `kubectl -n forgejo get secret forgejo-admin -o jsonpath='{.data.password}' | base64 -d`, and
  use the account to create your own user.
- **Restore.** The volume restores itself when the namespace is recreated, but the database
  doesn't (see [Restoring an app's database](#restoring-an-apps-database)). After a deleted
  namespace, stop Flux before it starts Forgejo against an empty database, and recover both.
  Afterwards, run `forgejo doctor check` with the read-only checks that
  `scripts/forgejo-restore-check.sh` uses. Its `paths` check fails by design, because
  Forgejo logs to the console rather than to `/data/log`.
- **Restore check.** `scripts/forgejo-restore-check.sh` runs the whole thing and times it. It
  fingerprints the data, stops Forgejo, backs up the volume and the database at the same
  moment, waits for you to merge the recovery PR, deletes the namespace once you type its
  name, and compares everything after Flux brings it back. Open the recovery PR first, and
  run the script from a terminal (it asks twice).

Check: `kubectl -n forgejo get externalsecret,cluster,replicationdestination,helmrelease`
shows everything synced and Ready, and `https://git.prod.homelab.internal` signs in.

## big-mvp

`tenants/bigmvp` (HOMELAB-126, big-mvp ADR 0027) hosts big-mvp's dev and staging environments
in namespaces `bigmvp-dev` and `bigmvp-staging`. Unlike the apps above, their manifests live in
big-mvp (`deploy/k8s`): its CI renders each environment with the images pinned by digest and
pushes it to GHCR as a Flux OCI artifact. This repository holds only the platform around them.

| | dev | staging |
|---|---|---|
| Artifact | `oci://ghcr.io/daltonbuilds/bigmvp-deploy-dev` | `oci://ghcr.io/daltonbuilds/bigmvp-deploy-staging` |
| Follows | tag `dev`, moved on every merge to main | the highest `vX.Y.Z` (semver `>=0.1.0`) |
| Hostname | `dev.daltonbuilds.com` | `app.daltonbuilds.com` |
| Postgres backups | none (reset nightly) | Barman to Garage, as every other Cluster |

The only way in is big-mvp's cloudflared tunnel behind Cloudflare Access (HOMELAB-124): no
Gateway label, no LoadBalancer, no NodePort.

- **Two layers.** Kustomization `bigmvp` (`clusters/homelab-prod/tenants.yaml`) applies this
  directory with the controller's own rights: the namespaces, quotas, RBAC, pull secrets,
  admission policies and the Flux sources. It then hands each artifact to its own Kustomization,
  `bigmvp-dev` or `bigmvp-staging`, which applies it as ServiceAccount `flux-system/bigmvp-<env>`.
  That account's only rights are Role `flux-reconciler` in its namespace (`base/rbac.yaml`):
  the kinds big-mvp renders, and no Secrets, RBAC, SecretStores or cluster-scoped objects. A
  new kind in big-mvp's manifests fails the reconcile until it is added there.
- **Dedicated worker.** prod-w-03's taint (homelab-infra HOMELAB-123) keeps everything else off
  it; admission policy `bigmvp-dedicated-worker` refuses any pod in these namespaces that doesn't
  select it (`nodeSelector: {workload: bigmvp}`). A pod for a check needs that selector and the
  toleration too; `scripts/postgres-restore-check.sh` copies them from the source Cluster, and
  `tenants/bigmvp/staging/networkpolicy.yaml` lets its scratch Cluster through big-mvp's default
  deny. If staging is written to during the check, its row counts differ; `ALLOW_DRIFT=1`
  accepts that.
- **Secrets.** Each environment reads only `secret/k8s/homelab-prod/bigmvp-<env>/*`: policy
  `bigmvp-secret-scope` refuses any other key, store or `find` in an ExternalSecret that its
  reconciler applies. The platform's own ExternalSecrets here aren't limited by it.
- **Pod Security** is `restricted` (enforce, warn and audit), which RKE2's CIS profile enforces
  anyway; the labels make it explicit. No ServiceAccount in these namespaces is bound to a Role
  except the one CNPG binds for its Postgres instances. big-mvp's pods mount no token.
- **Quota.** Each namespace gets 1.5 CPU and 3 GiB requested, 5 GiB of memory limits, 20 pods
  and 4 PVCs (20 GiB), so both together fit prod-w-03 (4 vCPU, 12 GiB). Containers without
  their own requests or memory limit get the LimitRange's (50m, 64Mi, limit 256Mi).
- **Pull secrets.** big-mvp's GHCR packages are private. One read-only token, copied by ESO into
  `flux-system/ghcr-bigmvp` (artifacts) and `ghcr-pull` in each namespace (images). The
  Kustomizations add `ghcr-pull` to every Deployment and CronJob in the artifact.
- **Staging's database** backs up like any other (see [Postgres](#postgres)):
  `tenants/bigmvp/staging` includes the backup component, plus a NetworkPolicy that lets the
  Postgres pods reach Garage through big-mvp's default deny, and `bigmvp-staging`'s
  Kustomization patches the plugin into big-mvp's Cluster. Restoring it follows
  [Restoring an app's database](#restoring-an-apps-database), with the recovery as a patch
  in `tenants/bigmvp/sync-staging.yaml`, because the Cluster lives in big-mvp.

**Seed OpenBao before the first sync**, from a plain terminal with the root token, in
homelab-infra. GHCR accepts only a classic personal access token, not a fine-grained one. Use
one with `read:packages` alone and an expiry; `username` is the GitHub login that owns it. A
classic token can't be limited to a package: it reads every package its account can, so made
from the owner's account it also reads their other private packages. A machine account given
Read on big-mvp's four packages alone would narrow that; it isn't used for now. Off the LAN,
first `export OPENBAO_SSH_JUMP=root@192.168.40.58`.

```bash
openbao/kv-put-prompt.sh k8s/homelab-prod/bigmvp/ghcr username token
```

To renew the token before it expires, run
`openbao/kv-put-prompt.sh --patch k8s/homelab-prod/bigmvp/ghcr token`; ESO picks it up within
the hour, and running pods are unaffected. An expired token stops new pulls and new artifacts.

The environments' own secrets (`clerk`, `source-token-key`, `cloudflared`) are seeded under
`k8s/homelab-prod/bigmvp-<env>/` (HOMELAB-124, HOMELAB-125).

Check: `flux get kustomizations` shows `bigmvp`, `bigmvp-dev` and `bigmvp-staging` Ready (the
last two only after big-mvp has pushed an artifact), and
`kubectl -n bigmvp-dev get pods -o wide` shows every pod Running on prod-w-03.
`kubectl get validatingadmissionpolicy bigmvp-dedicated-worker bigmvp-secret-scope -o yaml`
shows no `typeChecking` warnings.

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
