#!/usr/bin/env bash
# HOMELAB-116 (FP-gate): restore Forgejo from Git and Garage alone, the way a lost namespace
# would be restored, and time it. Interactive: it stops twice for the operator.
#
#   scripts/forgejo-restore-check.sh
#
# Needs a pull request that switches apps/base/forgejo/cluster.yaml to bootstrap.recovery
# from the Cluster's current serverName, archiving to a new one (README "Restoring an app's
# database"). Open it before running; merge it only when step 6 asks.
#
# 1. Checks: Flux apps Ready, Cluster postgres Ready and archiving, Forgejo Ready, and the
#    pull request not yet merged (origin/main still archives to the live serverName).
# 2. Fingerprints the data: every repository's refs and a git fsck, the SHA-256 of the
#    volume's other durable files (avatars, attachments, LFS, packages, signing keys), and
#    row counts plus an md5 of users, repositories, issues, comments, 2FA and access tokens.
# 3. Suspends Flux's apps Kustomization and scales Forgejo to 0, so nothing writes from here.
# 4. Backs up the volume now (a one-off ReplicationSource "data-check", as
#    volume-restore-check.sh does) and the database (a Backup, then a WAL switch that is
#    archived), so both are from the same moment.
# 5. Until the namespace is deleted, any failure or Ctrl-C scales Forgejo back up and
#    resumes Flux: nothing is lost.
# 6. Asks for the pull request to be merged, and checks origin/main: recovery from the live
#    serverName, archiving to a new one.
# 7. Asks to type "forgejo", then deletes the namespace. The clock starts here.
# 8. Has Flux fetch main and resumes apps. Flux recreates the namespace: VolSync restores the
#    volume, CNPG recovers the database from Garage, and the chart starts Forgejo.
# 9. Compares every fingerprint, runs forgejo doctor's read-only checks, and prints the time.
#
# Then sign in with 2FA, and pull or push with the token: both prove that SECRET_KEY and the
# restored database fit together. The old volumes stay on nfs-01 as archived-forgejo-*
# (onDelete: archive); remove them by hand. Delete the old serverName's folder in Garage once
# the new one holds 14 days (README "Restoring an app's database").
#
# Needs kubectl and flux (through mise), git and jq. Reads no Secret.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CLUSTER="homelab-prod"
KUBECONFIG="${KUBECONFIG:-$HOME/.kube/$CLUSTER.yaml}"
export KUBECONFIG
NS="forgejo"
PVC="data"
PG="postgres"
PLUGIN="barman-cloud.cloudnative-pg.io"
CLUSTER_YAML="apps/base/forgejo/cluster.yaml"
STAMP="$(date -u +%Y%m%d%H%M%S)"
TIMEOUT="${TIMEOUT:-1200}"
STAGE="check"   # check -> stopped -> deleted -> done

die() { echo "error: $*" >&2; exit 1; }
say() { echo "$*" >&2; }
kc() { (cd "$ROOT_DIR" && mise exec -- kubectl --context "$CLUSTER" "$@"); }
fl() { (cd "$ROOT_DIR" && mise exec -- flux --context "$CLUSTER" "$@"); }
ask() { local reply; read -r -p "$1 " reply </dev/tty; printf '%s' "$reply"; }
wait_for() { # seconds description command...
  local limit="$1" what="$2"
  shift 2
  for _ in $(seq 1 $((limit / 5))); do
    "$@" && return 0
    sleep 5
  done
  die "timed out after ${limit}s waiting for $what"
}
elapsed() { local s=$((SECONDS - start)); printf '%dm%02ds' $((s / 60)) $((s % 60)); }

on_exit() {
  local rc=$?
  case "$STAGE" in
    stopped)
      say "restoring the app as it was (the namespace wasn't touched)"
      kc -n "$NS" delete replicationsource "$PVC-check" --ignore-not-found >/dev/null 2>&1 || true
      kc -n "$NS" scale deploy/forgejo --replicas=1 >/dev/null 2>&1 || say "  scale deploy/forgejo to 1 by hand"
      fl resume kustomization apps >/dev/null 2>&1 || say "  run: flux resume kustomization apps"
      ;;
    deleted)
      say ""
      say "stopped after the namespace was deleted. The backups in Garage are untouched."
      say "  flux get kustomization apps            # must not be suspended: flux resume kustomization apps"
      say "  kubectl -n $NS get cluster,pvc,pods      # then rerun only the checks by hand"
      ;;
  esac
  exit "$rc"
}
trap on_exit EXIT

# --- fingerprints ------------------------------------------------------------------------

forgejo_exec() { kc -n "$NS" exec deploy/forgejo -c forgejo -- "$@"; }
# Every repository's refs, then "fsck ok" or the failure, per repository.
repos() {
  # shellcheck disable=SC2016  # expands in the pod
  forgejo_exec sh -c 'cd /data/git/gitea-repositories && for d in */*.git; do
      [ -d "$d" ] || continue
      echo "== $d"
      git -C "$d" for-each-ref --format="%(objectname) %(refname)"
      if git -C "$d" fsck --no-progress --connectivity-only >/dev/null 2>&1; then echo "fsck ok"; else echo "fsck FAILED"; fi
    done'
}
# The volume's durable files outside the repositories. Left out: what Forgejo rewrites or
# regenerates (app.ini, queues, temp files, archives, the git home).
files() {
  forgejo_exec sh -c 'cd /data && find . -type f \
      -not -path "./git/gitea-repositories/*" -not -path "./gitea/conf/*" -not -path "./queues/*" \
      -not -path "./tmp/*" -not -path "./repo-archive/*" -not -path "./home/*" -not -path "./log/*" \
      -not -path "./avatars/tmp/*" -not -path "./gitea/git/*" -print0 | xargs -0 -r sha256sum | sort -k2'
}
DB_SQL="
select 'users', count(*), md5(coalesce(string_agg(id||':'||lower_name||':'||is_admin, ',' order by id), '')) from \"user\";
select 'repositories', count(*), md5(coalesce(string_agg(id||':'||owner_name||'/'||lower_name, ',' order by id), '')) from repository;
select 'issues', count(*), md5(coalesce(string_agg(id||':'||repo_id||':'||index||':'||name||':'||content, ',' order by id), '')) from issue;
select 'comments', count(*), md5(coalesce(string_agg(id||':'||issue_id||':'||type||':'||content, ',' order by id), '')) from comment;
select 'two_factor', count(*), md5(coalesce(string_agg(uid||':'||secret, ',' order by uid), '')) from two_factor;
select 'access_tokens', count(*), md5(coalesce(string_agg(uid||':'||name||':'||token_hash, ',' order by id), '')) from access_token;
"
psql_forgejo() { # sql
  local primary
  primary="$(kc -n "$NS" get cluster "$PG" -o jsonpath='{.status.currentPrimary}')"
  [[ -n "$primary" ]] || die "Cluster $NS/$PG has no primary"
  kc -n "$NS" exec -i "$primary" -c postgres -- psql -X -q -v ON_ERROR_STOP=1 -At -F' ' -d forgejo -c "$1"
}
db() { psql_forgejo "$DB_SQL"; }

# The plugin's serverName (where the Cluster archives) and the recovery source's, from a
# Cluster manifest on stdin, as "archive source": source is empty for initdb.
server_names() {
  kc create --dry-run=client -o json -f - | jq -r --arg p "$PLUGIN" '
    [ (.spec.plugins[]? | select(.name == $p) | .parameters.serverName // "") ,
      (if .spec.bootstrap.recovery then
         (.spec.bootstrap.recovery.source as $s | .spec.externalClusters[]? | select(.name == $s) | .plugin.parameters.serverName // "")
       else "" end) ] | join(" ")'
}

# --- 1. checks ---------------------------------------------------------------------------

kc get namespace kube-system >/dev/null || die "kubectl can't reach $CLUSTER (KUBECONFIG=$KUBECONFIG)"
[[ "$(fl get kustomization apps --no-header 2>/dev/null | awk '{print $3}')" == False ]] \
  || die "Flux kustomization apps is suspended; resume it and let it settle first"
kc -n flux-system wait kustomization apps --for=condition=Ready --timeout=60s >/dev/null \
  || die "Flux kustomization apps isn't Ready"
kc -n "$NS" wait cluster "$PG" --for=condition=Ready --timeout=60s >/dev/null || die "Cluster $NS/$PG isn't Ready"
kc -n "$NS" wait cluster "$PG" --for=condition=ContinuousArchiving --timeout=60s >/dev/null \
  || die "Cluster $NS/$PG doesn't archive WAL"
kc -n "$NS" rollout status deploy/forgejo --timeout=60s >/dev/null || die "deploy $NS/forgejo isn't ready"
kc -n "$NS" get replicationsource "$PVC-check" >/dev/null 2>&1 \
  && die "ReplicationSource $NS/$PVC-check exists; a check is running, or delete it first"

live="$(kc -n "$NS" get cluster "$PG" -o json \
  | jq -r --arg p "$PLUGIN" '.spec.plugins[] | select(.name == $p) | .parameters.serverName')"
[[ -n "$live" ]] || die "Cluster $NS/$PG has no $PLUGIN serverName"
git -C "$ROOT_DIR" fetch -q origin main
read -r main_archive _ <<<"$(git -C "$ROOT_DIR" show "origin/main:$CLUSTER_YAML" | server_names)"
[[ "$main_archive" == "$live" ]] \
  || die "origin/main already archives to '$main_archive', not the live '$live': merge the recovery PR only when asked"
say "database: Cluster $NS/$PG archives to serverName $live; the PR must recover from it"

# --- 2. fingerprints ---------------------------------------------------------------------

repos_before="$(repos)"
grep -q "fsck FAILED" <<<"$repos_before" && die "git fsck fails before the restore: $repos_before"
files_before="$(files)"
say "repositories: $(grep -c '^== ' <<<"$repos_before" || true), files: $(grep -c . <<<"$files_before" || true)"
say "Don't use Forgejo until the check ends."

# --- 3. stop writes ----------------------------------------------------------------------

STAGE="stopped"
say "flux: suspend kustomization apps; forgejo: scale to 0"
fl suspend kustomization apps >/dev/null
kc -n "$NS" scale deploy/forgejo --replicas=0 >/dev/null
gone() { [[ -z "$(kc -n "$NS" get pods -l app.kubernetes.io/name=forgejo -o name)" ]]; }
wait_for 300 "Forgejo's pod to stop" gone
db_before="$(db)"
say "$db_before"

# --- 4. back up both ---------------------------------------------------------------------

say "volume: backup now (ReplicationSource $NS/$PVC-check, manual trigger $STAMP)"
kc -n "$NS" get replicationsource "$PVC" -o json \
  | jq --arg name "$PVC-check" --arg stamp "$STAMP" '{
      apiVersion, kind,
      metadata: {name: $name, namespace: .metadata.namespace,
                 labels: {"homelab.internal/created-by": "forgejo-restore-check"}},
      spec: (.spec | .trigger = {manual: $stamp})
    }' \
  | kc apply -f - >/dev/null
backed_up() {
  [[ "$(kc -n "$NS" get replicationsource "$PVC-check" -o jsonpath='{.status.lastManualSync}')" == "$STAMP" ]]
}
wait_for "$TIMEOUT" "the volume backup" backed_up
result="$(kc -n "$NS" get replicationsource "$PVC-check" -o jsonpath='{.status.latestMoverStatus.result}')"
[[ "$result" == Successful ]] || die "volume backup result '$result'"
say "  $(kc -n "$NS" get replicationsource "$PVC-check" -o jsonpath='{.status.latestMoverStatus.logs}' | tail -n 2 | tr '\n' ' ')"

say "database: Backup forgejo-check-$STAMP"
kc -n "$NS" apply -f - >/dev/null <<EOF
apiVersion: postgresql.cnpg.io/v1
kind: Backup
metadata:
  name: forgejo-check-$STAMP
  labels:
    homelab.internal/created-by: forgejo-restore-check
spec:
  cluster:
    name: $PG
  method: plugin
  pluginConfiguration:
    name: $PLUGIN
EOF
backup_done() {
  local phase
  phase="$(kc -n "$NS" get backup "forgejo-check-$STAMP" -o jsonpath='{.status.phase}')"
  [[ "$phase" == failed ]] && die "database backup failed: $(kc -n "$NS" get backup "forgejo-check-$STAMP" -o jsonpath='{.status.error}')"
  [[ "$phase" == completed ]]
}
wait_for "$TIMEOUT" "the database backup" backup_done
walfile="$(psql_forgejo "SELECT pg_walfile_name(pg_switch_wal())")"
archived_now() {
  local last
  last="$(psql_forgejo "SELECT coalesce(last_archived_wal, '') FROM pg_stat_archiver")"
  [[ -n "$last" && ! "$last" < "$walfile" ]]
}
wait_for 300 "WAL $walfile to be archived" archived_now
say "  base backup done; WAL archived through $walfile"

# --- 6. the recovery PR ------------------------------------------------------------------

say ""
say "Now merge the recovery PR (Flux is suspended, so nothing applies yet)."
while :; do
  ask "Press Enter once it's merged (Ctrl-C puts everything back):" >/dev/null
  git -C "$ROOT_DIR" fetch -q origin main
  read -r new_archive source <<<"$(git -C "$ROOT_DIR" show "origin/main:$CLUSTER_YAML" | server_names)"
  if [[ "$source" == "$live" && -n "$new_archive" && "$new_archive" != "$live" ]]; then
    break
  fi
  say "  origin/main: archive to '${new_archive:-?}', recover from '${source:-none (initdb)}'; want recovery from '$live' to a new serverName"
done
main_sha="$(git -C "$ROOT_DIR" rev-parse origin/main)"
say "origin/main $main_sha: recovers from $live, archives to $new_archive"

# --- 7. lose the namespace ---------------------------------------------------------------

say ""
[[ "$(ask "Type \"$NS\" to delete namespace $NS:")" == "$NS" ]] || die "not confirmed"
STAGE="deleted"
start=$SECONDS
say "delete: namespace $NS"
kc delete namespace "$NS" --wait=false >/dev/null
kc wait --for=delete "namespace/$NS" --timeout="${TIMEOUT}s" >/dev/null \
  || die "namespace $NS still exists after ${TIMEOUT}s"
say "  gone after $(elapsed)"

# --- 8. Flux brings it back --------------------------------------------------------------

fl reconcile source git flux-system >/dev/null
fetched="$(kc -n flux-system get gitrepository flux-system -o jsonpath='{.status.artifact.revision}')"
[[ "$fetched" == *"$main_sha"* ]] || die "Flux fetched $fetched, not $main_sha; rerun flux reconcile source git flux-system"
say "flux: resume kustomization apps ($fetched)"
# The apps Kustomization may time out (5m) before the restore is done; it retries on its own.
fl resume kustomization apps >/dev/null 2>&1 || say "  (apps not Ready yet; waiting)"

cluster_ready() { kc -n "$NS" wait cluster "$PG" --for=condition=Ready --timeout=5s >/dev/null 2>&1; }
wait_for "$TIMEOUT" "Cluster $NS/$PG to recover" cluster_ready
say "  database recovered after $(elapsed)"
pvc_bound() { [[ "$(kc -n "$NS" get pvc "$PVC" -o jsonpath='{.status.phase}' 2>/dev/null)" == Bound ]]; }
wait_for "$TIMEOUT" "PVC $NS/$PVC" pvc_bound
say "  volume restored after $(elapsed)"
forgejo_ready() { kc -n "$NS" rollout status deploy/forgejo --timeout=5s >/dev/null 2>&1; }
wait_for "$TIMEOUT" "deploy $NS/forgejo" forgejo_ready
say "  Forgejo ready after $(elapsed)"
archiving() { kc -n "$NS" wait cluster "$PG" --for=condition=ContinuousArchiving --timeout=5s >/dev/null 2>&1; }
wait_for 600 "Cluster $NS/$PG to archive to $new_archive" archiving

# --- 9. compare --------------------------------------------------------------------------

failed=0
compare() { # what before after
  if [[ "$2" == "$3" ]]; then
    say "ok: $1 identical"
  else
    say "FAIL: $1 differs (< before, > after)"
    diff <(echo "$2") <(echo "$3") >&2 || true
    failed=1
  fi
}
compare "repositories (refs, fsck)" "$repos_before" "$(repos)"
compare "volume files" "$files_before" "$(files)"
compare "database rows" "$db_before" "$(db)"
say "forgejo doctor (read-only checks):"
if forgejo_exec forgejo doctor check --run \
  check-db-version,check-db-consistency,check-user-type,storages,synchronize-repo-heads 2>&1 \
  | sed 's/\x1b\[[0-9;]*m//g' | grep -E '^\[|^ - \[[EW]\]|^(OK|FAIL)|All done' >&2; then
  :
else
  say "FAIL: forgejo doctor check"
  failed=1
fi
total="$(elapsed)"
STAGE="done"
[[ "$failed" == 0 ]] || die "restore finished in $total, but the data differs"
say ""
say "restored and verified in $total (namespace deleted -> data compared)"
say "Now: sign in with 2FA, and pull or push with your token. Then remove archived-forgejo-* on nfs-01."
