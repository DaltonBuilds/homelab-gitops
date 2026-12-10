#!/usr/bin/env bash
# HOMELAB-115 (Phase 2.8): restore test for an app's pg_dump backups
# (components/postgres-dump). Run it against cnpg-test after a change to the backups, and
# against each app once its database holds data.
#
#   scripts/postgres-restore-check.sh [namespace]     # default: cnpg-test
#
# 1. Cluster "postgres" in the namespace is Ready, and so is its CronJob postgres-dump.
# 2. Takes a fresh dump: a Job from that CronJob (SKIP_DUMP=1 restores the newest existing
#    dump instead).
# 3. Creates a scratch Cluster "postgres-restore-check" in the same namespace (same major,
#    same size) and restores the newest dump into it with pg_restore as its app owner,
#    --no-owner --exit-on-error.
# 4. Compares the exact row count of every table in the source and the restored database.
#    The table lists must match. A count that differs fails, unless ALLOW_DRIFT=1: an app
#    that writes during the check can legitimately differ from its dump.
# 5. Deletes the scratch Cluster and Jobs. Its volume is archived on nfs-01 as
#    archived-<namespace>-postgres-restore-check-1-<pv> (onDelete: archive); remove it by hand.
#
# Needs only kubectl (through mise). Reads no Secret: the Jobs get credentials from the
# Secrets CNPG writes, and the counts come from psql as postgres inside the instance pods.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CLUSTER="homelab-prod"
KUBECONFIG="${KUBECONFIG:-$HOME/.kube/$CLUSTER.yaml}"
export KUBECONFIG
NS="${1:-cnpg-test}"
SOURCE="postgres"
SCRATCH="postgres-restore-check"
LABEL="homelab.internal/created-by=postgres-restore-check"
STAMP="$(date -u +%Y%m%d%H%M%S)"
DUMP_JOB="postgres-dump-check-$STAMP"
RESTORE_JOB="postgres-restore-check-$STAMP"
TIMEOUT="${TIMEOUT:-600s}"

die() { echo "error: $*" >&2; exit 1; }
say() { echo "$*" >&2; }
kc() { (cd "$ROOT_DIR" && mise exec -- kubectl --context "$CLUSTER" "$@"); }

cleanup() {
  kc -n "$NS" delete job,cluster -l "$LABEL" --ignore-not-found --wait=false >/dev/null 2>&1 || true
}
trap cleanup EXIT

# Exact row count of every user table, "schema.table count" per line, sorted.
COUNT_SQL="SELECT format('%I.%I', n.nspname, c.relname) || ' ' ||
  (xpath('/row/n/text()', query_to_xml(format('SELECT count(*) AS n FROM %I.%I', n.nspname, c.relname), false, true, '')))[1]::text
FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE c.relkind IN ('r', 'p') AND n.nspname NOT IN ('pg_catalog', 'information_schema')
  AND n.nspname NOT LIKE 'pg_toast%' AND n.nspname NOT LIKE 'pg_temp%'
ORDER BY 1"

counts() { # cluster dbname
  local primary
  primary="$(kc -n "$NS" get cluster "$1" -o jsonpath='{.status.currentPrimary}')"
  [[ -n "$primary" ]] || die "cluster $NS/$1 has no primary"
  kc -n "$NS" exec "$primary" -c postgres -- psql -X -q -v ON_ERROR_STOP=1 -At -d "$2" -c "$COUNT_SQL"
}

# --- 1. source ---------------------------------------------------------------------------

kc get namespace kube-system >/dev/null || die "kubectl can't reach $CLUSTER (KUBECONFIG=$KUBECONFIG)"
kc -n "$NS" get cluster "$SOURCE" >/dev/null 2>&1 || die "no Cluster $NS/$SOURCE"
kc -n "$NS" get cronjob postgres-dump >/dev/null 2>&1 \
  || die "no CronJob $NS/postgres-dump; does the app include components/postgres-dump?"
kc -n "$NS" wait cluster "$SOURCE" --for=condition=Ready --timeout=60s >/dev/null \
  || die "Cluster $NS/$SOURCE isn't Ready"
kc -n "$NS" get cluster "$SCRATCH" >/dev/null 2>&1 \
  && die "Cluster $NS/$SCRATCH already exists; a check is running, or delete it first"

major="$(kc -n "$NS" get cluster "$SOURCE" -o jsonpath='{.spec.imageCatalogRef.major}')"
size="$(kc -n "$NS" get cluster "$SOURCE" -o jsonpath='{.spec.storage.size}')"
dbname="$(kc -n "$NS" get cluster "$SOURCE" -o jsonpath='{.spec.bootstrap.initdb.database}')"
[[ -n "$major" ]] || die "Cluster $NS/$SOURCE doesn't use imageCatalogRef"
image="$(kc -n "$NS" get cronjob postgres-dump \
  -o jsonpath='{.spec.jobTemplate.spec.template.spec.containers[0].image}')"
say "source: $NS/$SOURCE, Postgres $major, $size, database ${dbname:-app}"

# --- 2. fresh dump -----------------------------------------------------------------------

if [[ "${SKIP_DUMP:-0}" != 1 ]]; then
  say "dump: job $DUMP_JOB"
  kc -n "$NS" create job "$DUMP_JOB" --from=cronjob/postgres-dump >/dev/null
  kc -n "$NS" label job "$DUMP_JOB" "$LABEL" >/dev/null
  kc -n "$NS" wait job "$DUMP_JOB" --for=condition=Complete --timeout="$TIMEOUT" >/dev/null \
    || { kc -n "$NS" logs "job/$DUMP_JOB" >&2 || true; die "dump job failed"; }
  kc -n "$NS" logs "job/$DUMP_JOB" >&2
fi
source_counts="$(counts "$SOURCE" "${dbname:-app}")"

# --- 3. scratch cluster and restore ------------------------------------------------------

say "restore: Cluster $NS/$SCRATCH"
kc -n "$NS" apply -f - >/dev/null <<EOF
apiVersion: postgresql.cnpg.io/v1
kind: Cluster
metadata:
  name: $SCRATCH
  labels:
    homelab.internal/created-by: postgres-restore-check
spec:
  instances: 1
  imageCatalogRef:
    apiGroup: postgresql.cnpg.io
    kind: ClusterImageCatalog
    name: postgresql
    major: $major
  enablePDB: false
  storage:
    storageClass: nfs-csi
    size: $size
  bootstrap:
    initdb:
      database: ${dbname:-app}
      owner: app
EOF
kc -n "$NS" wait cluster "$SCRATCH" --for=condition=Ready --timeout="$TIMEOUT" >/dev/null \
  || die "scratch Cluster $NS/$SCRATCH didn't become Ready"

kc -n "$NS" apply -f - >/dev/null <<EOF
apiVersion: batch/v1
kind: Job
metadata:
  name: $RESTORE_JOB
  labels:
    homelab.internal/created-by: postgres-restore-check
spec:
  backoffLimit: 0
  template:
    spec:
      restartPolicy: Never
      securityContext:
        runAsNonRoot: true
        runAsUser: 26
        runAsGroup: 26
        seccompProfile:
          type: RuntimeDefault
      containers:
        - name: pg-restore
          image: $image
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities:
              drop: ["ALL"]
          env:
            - name: PGHOST
              value: $SCRATCH-rw
            - name: PGSSLMODE
              value: verify-full
            - name: PGSSLROOTCERT
              value: /etc/postgres-ca/ca.crt
            - name: PGDATABASE
              valueFrom:
                secretKeyRef: {name: $SCRATCH-app, key: dbname}
            - name: PGUSER
              valueFrom:
                secretKeyRef: {name: $SCRATCH-app, key: username}
            - name: PGPASSWORD
              valueFrom:
                secretKeyRef: {name: $SCRATCH-app, key: password}
          command: ["/bin/bash", "-euo", "pipefail", "-c"]
          args:
            - |
              dump="\$(ls -1t /dumps/*.dump | head -n 1)"
              echo "restoring \$dump"
              pg_restore --no-owner --exit-on-error --dbname="\$PGDATABASE" "\$dump"
          volumeMounts:
            - {name: dumps, mountPath: /dumps, readOnly: true}
            - {name: ca, mountPath: /etc/postgres-ca, readOnly: true}
      volumes:
        - name: dumps
          persistentVolumeClaim: {claimName: postgres-dumps, readOnly: true}
        - name: ca
          secret:
            secretName: $SCRATCH-ca
            items: [{key: ca.crt, path: ca.crt}]
EOF
kc -n "$NS" wait job "$RESTORE_JOB" --for=condition=Complete --timeout="$TIMEOUT" >/dev/null \
  || { kc -n "$NS" logs "job/$RESTORE_JOB" >&2 || true; die "restore job failed"; }
kc -n "$NS" logs "job/$RESTORE_JOB" >&2

# --- 4. compare --------------------------------------------------------------------------

restored_counts="$(counts "$SCRATCH" "${dbname:-app}")"
[[ -n "$source_counts" ]] || die "the source database has no tables; nothing to compare"
say "tables (source | restored):"
diff_out="$(diff <(echo "$source_counts") <(echo "$restored_counts") || true)"
paste -d'|' <(echo "$source_counts") <(echo "$restored_counts") | sed 's/^/  /' >&2

if [[ "$(echo "$source_counts" | awk '{print $1}')" != "$(echo "$restored_counts" | awk '{print $1}')" ]]; then
  die "the restored database has different tables:"$'\n'"$diff_out"
fi
if [[ -n "$diff_out" ]]; then
  [[ "${ALLOW_DRIFT:-0}" == 1 ]] || die "row counts differ (ALLOW_DRIFT=1 accepts this for a live app):"$'\n'"$diff_out"
  say "warning: row counts differ, accepted with ALLOW_DRIFT=1"
fi
say "ok: $(echo "$restored_counts" | wc -l | tr -d ' ') tables restored from the newest dump in $NS"
