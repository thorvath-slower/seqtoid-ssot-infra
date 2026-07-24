#!/usr/bin/env bash
# Phase: reference data integrity. Guards the taxon-lineage class of regression -- e.g.
# the 2026-07-09 refresh that silently dropped the Viruses superkingdom while every health
# check stayed green. Wrong reference data produces wrong science, invisibly.
#
# Executes the app's own reference_data:integrity_check rake gate, which validates lineage
# sentinels (one per superkingdom), the default alignment_config, and ES-vs-DB row-count
# consistency, and aborts non-zero on any error-severity finding. The gate is the app's
# contract, so we run the real thing rather than reimplementing its checks.
set -euo pipefail

REPO="${GATE_WEB_REPO:-$GATE_ROOT/../seqtoid-web}"
CONTAINER="${GATE_TEST_CONTAINER:-}"
TEN="${GATE_TEST_ENV_NUMBER:-1}"

# The rake task must exist in the candidate (a removed integrity gate is itself a regression).
if ! grep -rq "integrity_check" "$REPO"/lib/tasks 2>/dev/null; then
  echo "REAL FAILURE: reference_data:integrity_check rake task not found in the candidate"; exit 1
fi
echo "[data_integrity] reference_data:integrity_check present"

# Execute it. Prefer a live/deployed target (GATE_RAILS_EXEC = how to run rake against the
# candidate); fall back to the local test container. If neither is wired we FAIL rather
# than pass on an unrun gate -- silent bad reference data is the whole thing we guard.
if [ -n "${GATE_RAILS_EXEC:-}" ]; then
  echo "[data_integrity] running via GATE_RAILS_EXEC against the candidate"
  eval "${GATE_RAILS_EXEC} 'RAILS_ENV=\${RAILS_ENV:-production} bin/rails reference_data:integrity_check'" \
    || { echo "REAL FAILURE: reference-data integrity check failed on the candidate"; exit 1; }
elif [ -n "$CONTAINER" ] && docker ps --filter "name=^${CONTAINER}$" --format '{{.Names}}' | grep -q "$CONTAINER"; then
  echo "[data_integrity] running in ${CONTAINER} (test DB idseq_test${TEN})"
  docker exec "$CONTAINER" bash -lc "cd /app && RAILS_ENV=test TEST_ENV_NUMBER=${TEN} bin/rails reference_data:integrity_check" \
    || { echo "REAL FAILURE: reference-data integrity check failed"; exit 1; }
else
  echo "REAL FAILURE: no way to execute the integrity check -- set GATE_RAILS_EXEC (deployed candidate) or GATE_TEST_CONTAINER (local). Refusing to pass on an unrun reference-data gate."
  exit 1
fi

echo "[data_integrity] OK"
