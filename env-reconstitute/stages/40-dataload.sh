#!/usr/bin/env bash
# Stage: data load. A running cluster with an empty DB is not 'ready to go'.
#
# Migrations are CHART-OWNED: seqtoid-web ships a migrate-job (deploy/charts/seqtoid-web/
# templates/migrate-job.yaml) that Argo runs on sync, so the bootstrap stage already drives
# schema migration via the app-of-apps. This stage's job is therefore to (1) CONFIRM the
# migrate-job finished, and (2) load the reference data (taxon lineage / NT / NR pointers)
# the app needs -- the part Argo does not do on its own.
#
# The real actions differ per env and are richer than a single command, so they live in a
# per-env hook: hooks/dataload-<env>.sh (same convention as hooks/verify-backup-<env>.sh).
# The hook is handed RECON_ENV / RECON_MODE / RECON_INFRA_DIR and must fail closed itself.
# An explicit RECON_DATALOAD_CMD env var overrides the hook for one-offs / CI.
set -euo pipefail
echo "[dataload] env=${RECON_ENV} mode=${RECON_MODE}"

HOOK="${RECON_ROOT}/hooks/dataload-${RECON_ENV}.sh"
OVERRIDE="${RECON_DATALOAD_CMD:-}"

if [ "${RECON_MODE}" != "apply" ]; then
  if [ -n "$OVERRIDE" ]; then
    echo "[dataload] plan: would run RECON_DATALOAD_CMD override for ${RECON_ENV}"
  elif [ -x "$HOOK" ]; then
    echo "[dataload] plan: would run hooks/dataload-${RECON_ENV}.sh (confirm migrate-job + load reference data)"
  else
    echo "[dataload] plan: NO data-load wired for '${RECON_ENV}' yet -- would confirm the chart"
    echo "[dataload]       migrate-job then load reference data. Provide hooks/dataload-${RECON_ENV}.sh"
    echo "[dataload]       (or RECON_DATALOAD_CMD) before --apply; this stage fails closed without it."
  fi
  echo "[dataload] OK (plan)"; exit 0
fi

# --apply: a real reconstitution. Refuse to declare the env 'ready' with no proven data load.
# Ensure kubectl points at the cluster: reuse the bootstrap stage's isolated kubeconfig (same stable
# path), and refresh it so this stage also works standalone (ONLY="dataload"). Idempotent.
export KUBECONFIG="${RECON_KUBECONFIG:-${TMPDIR:-/tmp}/recon-kubeconfig-${RECON_ENV}}"
aws eks update-kubeconfig --name "${RECON_NAME_PREFIX:-czid}-${RECON_ENV}" --region "${RECON_REGION:-us-west-2}" >/dev/null 2>&1 || true

if [ -n "$OVERRIDE" ]; then
  echo "[dataload] running RECON_DATALOAD_CMD override"
  bash -c "$OVERRIDE" || { echo "REAL FAILURE: RECON_DATALOAD_CMD failed"; exit 1; }
elif [ -x "$HOOK" ]; then
  echo "[dataload] running hooks/dataload-${RECON_ENV}.sh"
  "$HOOK" || { echo "REAL FAILURE: dataload hook failed for ${RECON_ENV}"; exit 1; }
else
  echo "REAL FAILURE: no data load wired for '${RECON_ENV}' -- refusing to declare it ready with"
  echo "  unproven schema/reference data. Provide an executable hooks/dataload-${RECON_ENV}.sh"
  echo "  (confirm the chart migrate-job completed, then load reference data), or RECON_DATALOAD_CMD."
  exit 1
fi
echo "[dataload] OK"
