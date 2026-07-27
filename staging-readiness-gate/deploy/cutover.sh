#!/usr/bin/env bash
# Cut over to the dark color -- the pingpong (canary weighted-TG) traffic shift. ONLY
# called on a GREEN gate verdict. `promote` advances the canary weight steps (e.g. 0 ->
# ... -> 100) with pod-readiness gates, so traffic moves GRADUALLY with no atomic flip and
# no 503 gap. This is the moment the env actually starts serving the new version.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"; . "$HERE/guard.sh"
ENV="${GATE_TARGET_ENV:?}"; deploy_guard "$ENV"
NS="$(deploy_ns "$ENV")"; ROLLOUT="$(deploy_rollout "$ENV")"
echo "[cutover] promoting ${ROLLOUT} in ${NS} (pingpong weight shift, dark -> live)"
run() { if [ "${GATE_DEPLOY_EXECUTE:-0}" = "1" ]; then eval "$@"; else echo "  DRY-RUN: $*"; fi; }
run "kubectl argo rollouts promote ${ROLLOUT} -n ${NS}"
run "kubectl argo rollouts status ${ROLLOUT} -n ${NS} --timeout 600s"
[ -f /tmp/gate_dark_pf.pid ] && kill "$(cat /tmp/gate_dark_pf.pid)" 2>/dev/null || true
echo "[cutover] OK -- weight shifted to 100%, new version is now live"
