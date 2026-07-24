#!/usr/bin/env bash
# Phase: observability proof (roadmap 744).
#
# Proves the safety net actually works. An alert rule that exists but never fires is
# worse than no alert: it manufactures false confidence. So this injects a SYNTHETIC
# fault and asserts the signal is (a) recorded and (b) ROUTED.
#
# Note the known gap: alert DELIVERY is off until the SMTP secret lands, so routing is
# asserted only when GATE_ALERT_CHECK_URL is wired. Without it this phase FAILS rather
# than passing on a half-proof.
set -euo pipefail

LOKI="${GATE_LOKI_URL:-}"
ALERT_CHECK="${GATE_ALERT_CHECK_URL:-}"
MARKER="gate-synthetic-$(date +%s)-$$"

fail() { echo "REAL FAILURE: $*"; exit 1; }

echo "[observability] marker=${MARKER}"

[ -n "$LOKI" ] || fail "GATE_LOKI_URL unset -- cannot prove signals land. An unproven alerting path is a false safety net."

# --- 1. emit a synthetic fault signal -------------------------------------------
if [ -n "${GATE_SYNTHETIC_FAULT_CMD:-}" ]; then
  echo "[observability] injecting synthetic fault"
  bash -c "$GATE_SYNTHETIC_FAULT_CMD" || true   # the fault is SUPPOSED to error
else
  fail "GATE_SYNTHETIC_FAULT_CMD unset -- without injecting a fault there is nothing to observe."
fi

# --- 2. assert it is queryable in Loki within a bounded window -------------------
echo "[observability] querying Loki for the marker"
found=0
for _ in $(seq 1 30); do
  if curl -s --get "${LOKI}/loki/api/v1/query_range" \
       --data-urlencode "query={job=~\".+\"} |= \"${MARKER}\"" 2>/dev/null | grep -q "$MARKER"; then
    found=1; break
  fi
  sleep 10
done
[ "$found" = "1" ] || fail "synthetic fault marker never appeared in Loki within 300s -- the logging path is broken, so real incidents would be invisible."
echo "[observability] signal landed in Loki"

# --- 3. assert the alert actually fired and routed -------------------------------
[ -n "$ALERT_CHECK" ] || fail "GATE_ALERT_CHECK_URL unset -- signal ingestion was proven but ROUTING was not. Alert delivery is currently gated on the SMTP secret; until it is wired this phase cannot certify the safety net."
echo "[observability] verifying the alert fired"
curl -s "$ALERT_CHECK" | grep -qi "firing" \
  || fail "no alert in FIRING state after the synthetic fault -- the rule exists but does not fire."

echo "[observability] OK -- signal recorded AND alert routed"
