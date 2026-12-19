#!/usr/bin/env bash
# HOMELAB-130 (Phase 2.8b): restore test for an app's Postgres backups in Garage
# (components/postgres-backup). Run it against cnpg-test after a change to the backups, and
# against each app once its database holds data.
#
#   scripts/postgres-restore-check.sh [namespace]     # default: cnpg-test
#   PITR=1 scripts/postgres-restore-check.sh           # point-in-time recovery; cnpg-test only
#
# 1. Cluster "postgres" in the namespace is Ready and archives WAL through the Barman Cloud
#    plugin (condition ContinuousArchiving), to an ObjectStore in the namespace.
# 2. Takes a fresh base backup: a Backup with method plugin (SKIP_BACKUP=1 relies on the
#    newest one already in the object store).
# 3. PITR=1 only: writes a row "before" to table pitr_check, notes the server's time, then
#    writes a row "after".
# 4. Switches to a new WAL file and waits until it is archived, so everything written so
#    far is in Garage.
# 5. Creates a scratch Cluster "postgres-restore-check" in the same namespace (same major,
#    size, resources and affinity, so it lands where the source may run: a dedicated worker
#    and its toleration, for example) with bootstrap.recovery from the source's ObjectStore and serverName: to the
#    end of the archived WAL, or with PITR=1 to the noted time. The scratch Cluster doesn't
#    archive, so it never writes to the source's backups.
# 6. Compares the exact row count of every table in the source and the restored database.
#    The table lists must match. A count that differs fails, unless ALLOW_DRIFT=1: an app
#    that writes during the check can legitimately differ. With PITR=1 the restored
#    pitr_check must hold "before" and not "after"; the table is then dropped from the source.
# 7. Deletes the scratch Cluster and the check's Backup object. The backup itself stays in
#    Garage until the ObjectStore's retention removes it. The scratch volume is archived on
#    nfs-01 as archived-<namespace>-postgres-restore-check-1-<pv> (onDelete: archive); remove
#    it by hand.
#
# In a namespace with a default-deny NetworkPolicy, the scratch Cluster's pods
# (cnpg.io/cluster=postgres-restore-check) need their own way to the object store, the kube API
# and the CNPG operator; tenants/bigmvp/staging/networkpolicy.yaml is the example.
#
# Needs only kubectl (through mise). Reads no Secret: the counts come from psql as postgres
# inside the instance pods.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CLUSTER="homelab-prod"
KUBECONFIG="${KUBECONFIG:-$HOME/.kube/$CLUSTER.yaml}"
export KUBECONFIG
NS="${1:-cnpg-test}"
SOURCE="postgres"
SCRATCH="postgres-restore-check"
PLUGIN="barman-cloud.cloudnative-pg.io"
LABEL="homelab.internal/created-by=postgres-restore-check"
STAMP="$(date -u +%Y%m%d%H%M%S)"
BACKUP="postgres-check-$STAMP"
TIMEOUT="${TIMEOUT:-900s}"
PITR="${PITR:-0}"

die() { echo "error: $*" >&2; exit 1; }
say() { echo "$*" >&2; }
kc() { (cd "$ROOT_DIR" && mise exec -- kubectl --context "$CLUSTER" "$@"); }

cleanup() {
  kc -n "$NS" delete cluster,backup -l "$LABEL" --ignore-not-found --wait=false >/dev/null 2>&1 || true
}
trap cleanup EXIT

# Exact row count of every user table, "schema.table count" per line, sorted.
COUNT_SQL="SELECT format('%I.%I', n.nspname, c.relname) || ' ' ||
  (xpath('/row/n/text()', query_to_xml(format('SELECT count(*) AS n FROM %I.%I', n.nspname, c.relname), false, true, '')))[1]::text
FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE c.relkind IN ('r', 'p') AND n.nspname NOT IN ('pg_catalog', 'information_schema')
  AND n.nspname NOT LIKE 'pg_toast%' AND n.nspname NOT LIKE 'pg_temp%'
ORDER BY 1"

psql_in() { # cluster dbname sql
  local primary
  primary="$(kc -n "$NS" get cluster "$1" -o jsonpath='{.status.currentPrimary}')"
  [[ -n "$primary" ]] || die "cluster $NS/$1 has no primary"
  kc -n "$NS" exec "$primary" -c postgres -- psql -X -q -v ON_ERROR_STOP=1 -At -d "$2" -c "$3"
}
counts() { psql_in "$1" "$2" "$COUNT_SQL"; }
plugin_param() { # name
  kc -n "$NS" get cluster "$SOURCE" \
    -o jsonpath="{.spec.plugins[?(@.name==\"$PLUGIN\")].parameters.$1}"
}

# --- 1. source ---------------------------------------------------------------------------

kc get namespace kube-system >/dev/null || die "kubectl can't reach $CLUSTER (KUBECONFIG=$KUBECONFIG)"
[[ "$PITR" != 1 || "$NS" == cnpg-test ]] || die "PITR=1 writes a table into the database; cnpg-test only"
kc -n "$NS" get cluster "$SOURCE" >/dev/null 2>&1 || die "no Cluster $NS/$SOURCE"
kc -n "$NS" wait cluster "$SOURCE" --for=condition=Ready --timeout=60s >/dev/null \
  || die "Cluster $NS/$SOURCE isn't Ready"
kc -n "$NS" get cluster "$SCRATCH" >/dev/null 2>&1 \
  && die "Cluster $NS/$SCRATCH already exists; a check is running, or delete it first"

store="$(plugin_param barmanObjectName)"
server="$(plugin_param serverName)"
server="${server:-$SOURCE}"
[[ -n "$store" ]] || die "Cluster $NS/$SOURCE has no $PLUGIN in spec.plugins; see the README's Postgres section"
kc -n "$NS" get objectstore "$store" >/dev/null 2>&1 \
  || die "no ObjectStore $NS/$store; does the app include components/postgres-backup?"
kc -n "$NS" wait cluster "$SOURCE" --for=condition=ContinuousArchiving --timeout=60s >/dev/null \
  || die "Cluster $NS/$SOURCE doesn't archive WAL; kubectl -n $NS describe cluster $SOURCE shows why"

major="$(kc -n "$NS" get cluster "$SOURCE" -o jsonpath='{.spec.imageCatalogRef.major}')"
size="$(kc -n "$NS" get cluster "$SOURCE" -o jsonpath='{.spec.storage.size}')"
# As JSON, which is YAML too; empty when the source doesn't set them.
affinity="$(kc -n "$NS" get cluster "$SOURCE" -o jsonpath='{.spec.affinity}')"
resources="$(kc -n "$NS" get cluster "$SOURCE" -o jsonpath='{.spec.resources}')"
dbname="$(kc -n "$NS" get cluster "$SOURCE" \
  -o jsonpath='{.spec.bootstrap.initdb.database}{.spec.bootstrap.recovery.database}')"
dbname="${dbname:-app}"
[[ -n "$major" ]] || die "Cluster $NS/$SOURCE doesn't use imageCatalogRef"
destination="$(kc -n "$NS" get objectstore "$store" -o jsonpath='{.spec.configuration.destinationPath}')"
say "source: $NS/$SOURCE, Postgres $major, $size, database $dbname"
say "backups: $destination/$server (ObjectStore $store)"

# --- 2. fresh base backup ----------------------------------------------------------------

if [[ "${SKIP_BACKUP:-0}" != 1 ]]; then
  say "backup: $BACKUP"
  kc -n "$NS" apply -f - >/dev/null <<EOF
apiVersion: postgresql.cnpg.io/v1
kind: Backup
metadata:
  name: $BACKUP
  labels:
    homelab.internal/created-by: postgres-restore-check
spec:
  cluster:
    name: $SOURCE
  method: plugin
  pluginConfiguration:
    name: $PLUGIN
EOF
  phase=""
  for _ in $(seq 1 180); do
    phase="$(kc -n "$NS" get backup "$BACKUP" -o jsonpath='{.status.phase}')"
    [[ "$phase" == completed || "$phase" == failed ]] && break
    sleep 5
  done
  [[ "$phase" == completed ]] \
    || die "backup $BACKUP is '${phase:-pending}': $(kc -n "$NS" get backup "$BACKUP" -o jsonpath='{.status.error}')"
  say "  $(kc -n "$NS" get backup "$BACKUP" -o jsonpath='{.status.backupId}, {.status.startedAt} .. {.status.stoppedAt}')"
fi

# --- 3. PITR marker rows -----------------------------------------------------------------

target_time=""
if [[ "$PITR" == 1 ]]; then
  psql_in "$SOURCE" "$dbname" "DROP TABLE IF EXISTS pitr_check;
    CREATE TABLE pitr_check (note text PRIMARY KEY);
    INSERT INTO pitr_check VALUES ('before')" >/dev/null
  sleep 2
  target_time="$(psql_in "$SOURCE" "$dbname" \
    "SELECT to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS.US') || '+00'")"
  sleep 2
  psql_in "$SOURCE" "$dbname" "INSERT INTO pitr_check VALUES ('after')" >/dev/null
  say "pitr: target $target_time, between rows 'before' and 'after'"
fi

# --- 4. archive the current WAL ----------------------------------------------------------

walfile="$(psql_in "$SOURCE" "$dbname" "SELECT pg_walfile_name(pg_switch_wal())")"
say "wal: waiting for $walfile to be archived"
archived=""
for _ in $(seq 1 60); do
  archived="$(psql_in "$SOURCE" "$dbname" "SELECT coalesce(last_archived_wal, '') FROM pg_stat_archiver")"
  [[ -n "$archived" && ! "$archived" < "$walfile" ]] && break
  sleep 5
done
[[ -n "$archived" && ! "$archived" < "$walfile" ]] \
  || die "$walfile wasn't archived within 5 minutes (last: ${archived:-none}); see the plugin-barman-cloud container's log in $NS/$SOURCE-1"
source_counts="$(counts "$SOURCE" "$dbname")"

# --- 5. scratch cluster from the object store --------------------------------------------

recovery_target=""
if [[ -n "$target_time" ]]; then
  recovery_target="      recoveryTarget:
        targetTime: \"$target_time\""
fi
say "restore: Cluster $NS/$SCRATCH from $destination/$server${target_time:+ to $target_time}"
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
  ${affinity:+affinity: $affinity}
  ${resources:+resources: $resources}
  storage:
    storageClass: nfs-csi
    size: $size
  bootstrap:
    recovery:
      source: origin
$recovery_target
  externalClusters:
    - name: origin
      plugin:
        name: $PLUGIN
        parameters:
          barmanObjectName: $store
          serverName: $server
EOF
kc -n "$NS" wait cluster "$SCRATCH" --for=condition=Ready --timeout="$TIMEOUT" >/dev/null \
  || die "scratch Cluster $NS/$SCRATCH didn't become Ready; see kubectl -n $NS get pods,jobs and the full-recovery job's log"

# --- 6. compare --------------------------------------------------------------------------

restored_counts="$(counts "$SCRATCH" "$dbname")"
if [[ "$PITR" == 1 ]]; then
  restored_notes="$(psql_in "$SCRATCH" "$dbname" "SELECT string_agg(note, ',' ORDER BY note) FROM pitr_check")"
  [[ "$restored_notes" == before ]] \
    || die "PITR to $target_time restored pitr_check rows '$restored_notes', want 'before'"
  say "ok: PITR restored 'before' and not 'after'"
  psql_in "$SOURCE" "$dbname" "DROP TABLE pitr_check" >/dev/null
  # pitr_check differs by design; compare the rest.
  source_counts="$(grep -v '^public\.pitr_check ' <<<"$source_counts" || true)"
  restored_counts="$(grep -v '^public\.pitr_check ' <<<"$restored_counts" || true)"
fi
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
say "ok: $(echo "$restored_counts" | wc -l | tr -d ' ') tables restored from $destination/$server"
say "recovery window: $(kc -n "$NS" get objectstore "$store" \
  -o jsonpath="{.status.serverRecoveryWindow.$server.firstRecoverabilityPoint} .. {.status.serverRecoveryWindow.$server.lastSuccessfulBackupTime}")"
