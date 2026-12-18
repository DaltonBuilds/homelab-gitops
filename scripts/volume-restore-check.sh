#!/usr/bin/env bash
# HOMELAB-132 (Phase 2.18): restore test for VolSync's volume backups in Garage
# (components/volume-backup), the way a lost namespace would be restored: only by Flux.
# Run it after a change to VolSync, nfs-csi snapshots or the component.
#
#   scripts/volume-restore-check.sh
#
# Only against volsync-test: it deletes the namespace.
#
# 1. volsync-test's PVC "data" is Bound and its holder pod is Ready.
# 2. Writes a check file with random content into the volume, next to what is there, and
#    lists every file's SHA-256, and every file's and directory's owner and mode.
# 3. Takes a backup now: a one-off ReplicationSource "data-check", a copy of "data" with a
#    manual trigger, into the same restic repository. It waits for the backup to succeed.
# 4. Deletes the namespace and waits until it is gone.
# 5. Asks Flux to reconcile the apps Kustomization, which recreates the namespace. The PVC's
#    ReplicationDestination restores the newest backup into it; nothing else is done by hand.
# 6. Waits for the holder pod, then compares the lists with step 2.
#
# The deleted volume is archived on nfs-01 as archived-volsync-test-data-<pv>
# (onDelete: archive); remove it by hand.
# Needs kubectl and flux (through mise) and jq. Reads no Secret.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CLUSTER="homelab-prod"
KUBECONFIG="${KUBECONFIG:-$HOME/.kube/$CLUSTER.yaml}"
export KUBECONFIG
NS="volsync-test"
PVC="data"
STAMP="$(date -u +%Y%m%d%H%M%S)"
TIMEOUT="${TIMEOUT:-900}"

die() { echo "error: $*" >&2; exit 1; }
say() { echo "$*" >&2; }
kc() { (cd "$ROOT_DIR" && mise exec -- kubectl --context "$CLUSTER" "$@"); }
fl() { (cd "$ROOT_DIR" && mise exec -- flux --context "$CLUSTER" "$@"); }
holder_exec() { kc -n "$NS" exec deploy/holder -c holder -- "$@"; }
# Every regular file under /data as "sha256  path", then every file and directory (the
# volume's root included) as "uid:gid mode path", sorted. A restore must keep owners: an app
# can't write to files it doesn't own (HOMELAB-116).
sums() {
  holder_exec sh -c 'cd /data && find . -type f -print0 | xargs -0 -r sha256sum | sort -k2
    find . \( -type f -o -type d \) -print0 | xargs -0 -r stat -c "%u:%g %a %n" | sort -k3'
}
wait_for() { # seconds description command...
  local limit="$1" what="$2"
  shift 2
  for _ in $(seq 1 $((limit / 5))); do
    "$@" && return 0
    sleep 5
  done
  die "timed out after ${limit}s waiting for $what"
}

# --- 1. the volume -----------------------------------------------------------------------

kc get namespace kube-system >/dev/null || die "kubectl can't reach $CLUSTER (KUBECONFIG=$KUBECONFIG)"
[[ "$(kc -n "$NS" get pvc "$PVC" -o jsonpath='{.status.phase}' 2>/dev/null)" == Bound ]] \
  || die "PVC $NS/$PVC isn't Bound"
kc -n "$NS" get replicationsource "$PVC" >/dev/null 2>&1 || die "no ReplicationSource $NS/$PVC"
kc -n "$NS" rollout status deploy/holder --timeout=60s >/dev/null || die "deploy $NS/holder isn't ready"
kc -n "$NS" get replicationsource "$PVC-check" >/dev/null 2>&1 \
  && die "ReplicationSource $NS/$PVC-check exists; a check is running, or delete it first"

# --- 2. data -----------------------------------------------------------------------------

holder_exec sh -c "mkdir -p /data/check && head -c 1048576 /dev/urandom > /data/check/$STAMP"
before="$(sums)"
say "data: $(echo "$before" | wc -l | tr -d ' ') files, wrote check/$STAMP"

# --- 3. backup now -----------------------------------------------------------------------

say "backup: ReplicationSource $NS/$PVC-check (manual trigger $STAMP)"
kc -n "$NS" get replicationsource "$PVC" -o json \
  | jq --arg name "$PVC-check" --arg stamp "$STAMP" '{
      apiVersion, kind,
      metadata: {name: $name, namespace: .metadata.namespace,
                 labels: {"homelab.internal/created-by": "volume-restore-check"}},
      spec: (.spec | .trigger = {manual: $stamp})
    }' \
  | kc apply -f - >/dev/null
backed_up() {
  [[ "$(kc -n "$NS" get replicationsource "$PVC-check" -o jsonpath='{.status.lastManualSync}')" == "$STAMP" ]]
}
wait_for "$TIMEOUT" "the backup" backed_up
result="$(kc -n "$NS" get replicationsource "$PVC-check" -o jsonpath='{.status.latestMoverStatus.result}')"
[[ "$result" == Successful ]] \
  || die "backup result '$result': $(kc -n "$NS" get replicationsource "$PVC-check" -o jsonpath='{.status.latestMoverStatus.logs}')"
say "  $(kc -n "$NS" get replicationsource "$PVC-check" -o jsonpath='{.status.latestMoverStatus.logs}' | tail -n 4 | tr '\n' ' ')"

# --- 4. lose the namespace ---------------------------------------------------------------

say "delete: namespace $NS"
kc delete namespace "$NS" --wait=false >/dev/null
kc wait --for=delete "namespace/$NS" --timeout="${TIMEOUT}s" >/dev/null \
  || die "namespace $NS still exists after ${TIMEOUT}s"

# --- 5. Flux brings it back --------------------------------------------------------------

say "flux: reconcile kustomization apps"
start=$SECONDS
# The apps Kustomization may time out (5m) before the restore is done; it retries on its own.
fl reconcile kustomization apps --with-source >/dev/null 2>&1 || say "  (apps not Ready yet; waiting)"
pvc_bound() { [[ "$(kc -n "$NS" get pvc "$PVC" -o jsonpath='{.status.phase}' 2>/dev/null)" == Bound ]]; }
wait_for "$TIMEOUT" "PVC $NS/$PVC to be Bound" pvc_bound
holder_ready() { kc -n "$NS" rollout status deploy/holder --timeout=5s >/dev/null 2>&1; }
wait_for "$TIMEOUT" "deploy $NS/holder" holder_ready
say "  restored in $((SECONDS - start))s: $(kc -n "$NS" get replicationdestination "$PVC" \
  -o jsonpath='{.status.latestMoverStatus.result}, image {.status.latestImage.name}')"

# --- 6. compare --------------------------------------------------------------------------

after="$(sums)"
if [[ "$before" != "$after" ]]; then
  diff <(echo "$before") <(echo "$after") >&2 || true
  die "the restored volume differs from the backup"
fi
say "ok: $(grep -vc '^[0-9]*:[0-9]* ' <<<"$after") files identical, owners and modes included, with check/$STAMP"
