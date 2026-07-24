#!/usr/bin/env bash
# Stage: data load. A running cluster with an empty DB is not 'ready to go'. Apply schema
# migrations and load the reference data (taxon lineage / NT / NR pointers) the app needs.
set -euo pipefail
echo "[dataload] env=${RECON_ENV} mode=${RECON_MODE}"

if [ "${RECON_MODE}" != "apply" ]; then
  echo "[dataload] plan: would run db:migrate and reference_data load against ${RECON_ENV}."
  echo "[dataload] OK (plan)"; exit 0
fi

[ -n "${RECON_MIGRATE_CMD:-}" ] || { echo "REAL FAILURE: RECON_MIGRATE_CMD unset -- refusing to declare ${RECON_ENV} ready with an unmigrated schema."; exit 1; }
echo "[dataload] applying migrations"
bash -c "${RECON_MIGRATE_CMD}" || { echo "REAL FAILURE: migrations failed"; exit 1; }

if [ -n "${RECON_REFDATA_CMD:-}" ]; then
  echo "[dataload] loading reference data"
  bash -c "${RECON_REFDATA_CMD}" || { echo "REAL FAILURE: reference-data load failed"; exit 1; }
else
  echo "[dataload] no RECON_REFDATA_CMD set -- schema migrated, reference data skipped"
fi
echo "[dataload] OK"
