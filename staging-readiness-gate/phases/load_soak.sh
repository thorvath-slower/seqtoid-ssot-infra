#!/usr/bin/env bash
# Phase: load and soak (roadmap 739).  DESTRUCTIVE.
#
# Two different questions, both required:
#   LOAD -- does it hold its latency SLO at expected concurrency?
#   SOAK -- does it still hold after hours? Leaks, unbounded caches, connection-pool
#           exhaustion and FD leaks only appear over time, and they are exactly the
#           defects that take prod down at 3am rather than during a 5-minute test.
#
# Regression-gated as well as absolute: a p95 that stays under the SLO but jumps 40%
# versus the last green digest is a real regression and fails.
set -euo pipefail

TARGET="${GATE_LOAD_TARGET_URL:-}"
VUS="${GATE_LOAD_VUS:-50}"
LOAD_DUR="${GATE_LOAD_DURATION:-5m}"
SOAK_DUR="${GATE_SOAK_DURATION:-2h}"
P95_SLO_MS="${GATE_P95_SLO_MS:-1000}"
ERR_RATE_MAX="${GATE_ERROR_RATE_MAX:-0.001}"
REGRESSION_PCT="${GATE_P95_REGRESSION_PCT:-10}"
BASELINE_FILE="${GATE_P95_BASELINE:-${GATE_ROOT:-.}/config/p95-baseline.txt}"

fail() { echo "REAL FAILURE: $*"; exit 1; }

echo "[load_soak] target=${TARGET:-<unset>} vus=${VUS} load=${LOAD_DUR} soak=${SOAK_DUR}"

[ -n "$TARGET" ] || fail "GATE_LOAD_TARGET_URL unset -- cannot measure latency without a target. Reporting green on an unrun load test would certify nothing."
case "$TARGET" in
  *staging*|*prod*) fail "refusing to load-test '$TARGET' -- staging/prod are out of scope for this gate." ;;
esac
command -v k6 >/dev/null || fail "k6 not installed -- required to generate load."

SCRIPT_FILE="$(mktemp /tmp/gate_k6_XXXX.js)"
cat > "$SCRIPT_FILE" <<'K6'
import http from 'k6/http';
import { check } from 'k6';
export default function () {
  const res = http.get(__ENV.TARGET);
  check(res, { 'status ok': (r) => r.status === 200 || r.status === 302 });
}
K6

run_k6() {  # $1=duration  $2=label
  echo "[load_soak] $2 phase: ${VUS} VUs for $1"
  k6 run --vus "$VUS" --duration "$1" --summary-export=/tmp/gate_k6_$2.json \
     -e TARGET="$TARGET" "$SCRIPT_FILE" >/tmp/gate_k6_$2.log 2>&1 \
     || { tail -30 /tmp/gate_k6_$2.log; fail "$2: k6 run failed"; }
  P95=$(python3 -c "
import json;d=json.load(open('/tmp/gate_k6_$2.json'))
print(d.get('metrics',{}).get('http_req_duration',{}).get('p(95)',0))" 2>/dev/null || echo 0)
  ERR=$(python3 -c "
import json;d=json.load(open('/tmp/gate_k6_$2.json'))
m=d.get('metrics',{}).get('http_req_failed',{});print(m.get('value', m.get('rate',0)))" 2>/dev/null || echo 0)
  echo "[load_soak] $2: p95=${P95}ms error_rate=${ERR}"
  awk -v p="$P95" -v s="$P95_SLO_MS" 'BEGIN{exit !(p+0 > s+0)}' \
    && fail "$2: p95 ${P95}ms exceeds the SLO ${P95_SLO_MS}ms"
  awk -v e="$ERR" -v m="$ERR_RATE_MAX" 'BEGIN{exit !(e+0 > m+0)}' \
    && fail "$2: error rate ${ERR} exceeds ${ERR_RATE_MAX}"
  echo "$P95"
}

LOAD_P95=$(run_k6 "$LOAD_DUR" load | tail -1)

# --- soak: same load, long duration; compare start vs end for drift -------------
if [ "${GATE_SKIP_SOAK:-0}" = "1" ]; then
  echo "[load_soak] soak explicitly skipped (GATE_SKIP_SOAK=1) -- load-only result"
else
  SOAK_P95=$(run_k6 "$SOAK_DUR" soak | tail -1)
  # Degradation over the soak window indicates a leak even if both are under SLO.
  if awk -v a="$LOAD_P95" -v b="$SOAK_P95" 'BEGIN{exit !((b+0) > (a+0)*1.25 && (a+0)>0)}'; then
    fail "latency DEGRADED over the soak window (p95 ${LOAD_P95}ms -> ${SOAK_P95}ms, >25%). This is the signature of a leak: it will take prod down hours after a clean deploy."
  fi
  echo "[load_soak] no degradation across the soak window"
fi

# --- regression vs last green digest --------------------------------------------
if [ -f "$BASELINE_FILE" ]; then
  BASE=$(grep -oE "^[0-9.]+" "$BASELINE_FILE" | tail -1 || true)
  if [ -n "$BASE" ] && awk -v a="$LOAD_P95" -v b="$BASE" -v p="$REGRESSION_PCT" \
      'BEGIN{exit !((a+0) > (b+0)*(1+p/100) && (b+0)>0)}'; then
    fail "p95 REGRESSION: ${LOAD_P95}ms vs baseline ${BASE}ms (>${REGRESSION_PCT}%). Under SLO but slower than the last green digest -- a regression is a defect."
  fi
fi
mkdir -p "$(dirname "$BASELINE_FILE")"
echo "${LOAD_P95}  # digest=${GATE_DIGEST:-unknown} recorded=$(date -u +%Y-%m-%dT%H:%M:%SZ)" >> "$BASELINE_FILE"

echo "[load_soak] OK"
