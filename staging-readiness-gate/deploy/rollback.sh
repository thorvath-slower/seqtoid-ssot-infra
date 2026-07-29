#!/usr/bin/env bash
# Park/abort the dark color. Called on a RED verdict (or on error). `abort` scales the
# canary (dark) color back down; the STABLE color kept 100% of the weight the whole time,
# so no user ever saw the candidate. Staging keeps serving the previous known-good version.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"; . "$HERE/guard.sh"
ENV="${GATE_TARGET_ENV:?}"; deploy_guard "$ENV"
NS="$(deploy_ns "$ENV")"; ROLLOUT="$(deploy_rollout "$ENV")"
echo "[rollback] aborting ${ROLLOUT} in ${NS} -- parking the dark color, active unchanged"
run() { if [ "${GATE_DEPLOY_EXECUTE:-0}" = "1" ]; then eval "$@"; else echo "  DRY-RUN: $*"; fi; }
run "kubectl argo rollouts abort ${ROLLOUT} -n ${NS}"
[ -f /tmp/gate_dark_pf.pid ] && kill "$(cat /tmp/gate_dark_pf.pid)" 2>/dev/null || true
echo "[rollback] OK -- candidate parked, staging still serving the previous version"
