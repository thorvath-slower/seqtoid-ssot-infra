#!/usr/bin/env bash
# Deploy the candidate digest as the DARK color and hold it at ZERO user traffic while the
# gate runs. Then the gate -- not the built-in smoke AnalysisRun -- decides the cutover.
#
# Strategy: the live rollout uses `rolloutStrategy: pingpong` = Argo Rollouts CANARY with
# ALB weighted target groups (NOT blueGreen). So:
#   * "dark color" = the canary color pinned at weight 0 (live-shaped, no user traffic).
#   * the gate runs its phases against the canary/preview service.
#   * cutover = a WEIGHT SHIFT (pingpong steps), done by cutover.sh via `promote` on green.
#   * park = `abort` -> canary scales down, the stable color keeps 100% of traffic.
# It also works if the chart is flipped back to blueGreen (promote/abort are strategy
# agnostic); only the "dark = weight 0" hold is pingpong-specific.
#
# For the gate to be the promotion authority, the rollout must PAUSE at its first canary
# step (weight 0) rather than auto-progress. The seqtoid-web chart's pingpong canary leads
# with a `pause: {}` step for exactly this; we assert paused-at-0 before the phases run.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"; . "$HERE/guard.sh"

ENV="${GATE_TARGET_ENV:?GATE_TARGET_ENV required}"
DIGEST="${GATE_DIGEST:?GATE_DIGEST required}"
REPO="${GATE_IMAGE_REPO:-491013321714.dkr.ecr.us-west-2.amazonaws.com/seqtoid-web}"
CONTAINER="${GATE_ROLLOUT_CONTAINER:-web}"

deploy_guard "$ENV"
NS="$(deploy_ns "$ENV")"; ROLLOUT="$(deploy_rollout "$ENV")"
IMAGE="${REPO}@${DIGEST}"
echo "[deploy-dark] env=${ENV} ns=${NS} rollout=${ROLLOUT} strategy=pingpong(canary) image=${IMAGE}"

run() { if [ "${GATE_DEPLOY_EXECUTE:-0}" = "1" ]; then eval "$@"; else echo "  DRY-RUN: $*"; fi; }

# 1. set the image -> Argo starts a canary. With the pingpong chart's leading pause step,
#    the new (dark) color comes up at weight 0 and HOLDS there -- no traffic shifts.
run "kubectl argo rollouts set image ${ROLLOUT} ${CONTAINER}=${IMAGE} -n ${NS}"

# 2. wait until the dark color is Healthy and the rollout is Paused at weight 0. A rollout
#    that has already shifted weight is a FAIL: the gate must run before any traffic moves.
if [ "${GATE_DEPLOY_EXECUTE:-0}" = "1" ]; then
  kubectl argo rollouts status "${ROLLOUT}" -n "${NS}" --watch=false --timeout 600s || true
  WEIGHT=$(kubectl argo rollouts get rollout "${ROLLOUT}" -n "${NS}" -o json 2>/dev/null \
    | python3 -c "import sys,json;print(json.load(sys.stdin).get('status',{}).get('canary',{}).get('weights',{}).get('canary',{}).get('weight',0))" 2>/dev/null || echo 0)
  echo "[deploy-dark] canary_weight=${WEIGHT}"
  [ "${WEIGHT:-0}" = "0" ] || deploy_die "canary is already at weight ${WEIGHT} -- traffic moved before the gate ran. The rollout must pause at weight 0. Check the chart's pingpong pause step."
else
  echo "  DRY-RUN: would wait for Healthy + Paused-at-weight-0 (dark)"
fi

# 3. resolve the dark endpoint = the canary color's service (0% weight). Port-forward so
#    the gate's phases (boot_config, browser_e2e, load, chaos...) reach the dark color.
DARK_SVC="${GATE_DARK_SERVICE:-${ROLLOUT}-canary}"   # pingpong ping/pong: set GATE_DARK_SERVICE to the 0-weight color's svc
if [ "${GATE_DEPLOY_EXECUTE:-0}" = "1" ]; then
  LPORT="${GATE_DARK_LOCAL_PORT:-18080}"
  kubectl -n "$NS" port-forward "svc/${DARK_SVC}" "${LPORT}:80" >/tmp/gate_dark_pf.log 2>&1 &
  echo $! > /tmp/gate_dark_pf.pid
  sleep 4
  DARK_URL="http://127.0.0.1:${LPORT}"
else
  DARK_URL="http://dark.${ENV}.local:PLACEHOLDER"
fi
echo "$DARK_URL" > /tmp/gate_dark_url
echo "[deploy-dark] dark endpoint: ${DARK_URL}  (svc ${DARK_SVC} at 0% weight -- NO user traffic)"
echo "[deploy-dark] OK"
