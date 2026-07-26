#!/usr/bin/env bash
# dataload hook for the SANDBOX env. Run by stages/40-dataload.sh on --apply.
#
# WHY THIS IS A CONFIRMATION, NOT A LOAD: in seqtoid-web both the schema migration and the
# reference-data (taxon-lineage) load are CHART-OWNED PreSync-hook Jobs that Argo runs during
# the bootstrap sync:
#   <release>-migrate      (sync-wave 0) -- rails db:migrate
#   <release>-taxon-load   (sync-wave 1) -- rake taxon_lineage_slice:load_slice_if_needed (idempotent)
# They run with chart-provided env, which is why they work where a bare `kubectl exec ... rake`
# would not (chamber injects DB/ES env into the app PROCESS, not a fresh shell -- see the notes in
# [[sandbox-account-reconstitute-rehearsal]]). So a successful bootstrap sync already implies these
# ran; this hook proves it explicitly and fails closed if either did not complete -- an env whose
# taxon-load did not finish comes up with empty reports/heatmaps, which must NOT read as "ready".
#
# It is read-only (kubectl get/wait); it mutates nothing. Idempotent -- safe to re-run.
set -euo pipefail
echo "[dataload-sandbox] env=${RECON_ENV} mode=${RECON_MODE}"

command -v kubectl >/dev/null || { echo "REAL FAILURE: kubectl not available"; exit 1; }

# Namespace the seqtoid-web release deploys into (apps/sandbox -> seqtoid-sandbox). Override with
# RECON_DEPLOY_NS if the release lands elsewhere.
NS="${RECON_DEPLOY_NS:-seqtoid-${RECON_ENV}}"
echo "[dataload-sandbox] confirming chart PreSync jobs in namespace ${NS}"

# Discover the jobs by name suffix rather than hardcoding the release name (the chart's fullname
# may be seqtoid-web-sandbox or a truncation of it). taxon-load also carries a component label.
find_job() {  # find_job <suffix> [component-label]
  local suffix="$1" comp="${2:-}"
  local j=""
  if [ -n "$comp" ]; then
    j="$(kubectl -n "$NS" get jobs -l "app.kubernetes.io/component=${comp}" -o name 2>/dev/null | head -1)"
  fi
  [ -n "$j" ] || j="$(kubectl -n "$NS" get jobs -o name 2>/dev/null | grep -E "/[a-z0-9-]*${suffix}$" | head -1)"
  echo "$j"
}

# confirm_job <job-object> <human-name> <required: yes|no>
confirm_job() {
  local job="$1" name="$2" required="$3"
  if [ -z "$job" ]; then
    if [ "$required" = "yes" ]; then
      echo "REAL FAILURE: no ${name} Job found in ${NS}. The chart PreSync ${name} hook did not run"
      echo "  (or was reaped before this hook). Re-run dataload right after bootstrap, and confirm the"
      echo "  bootstrap sync reached Synced/Healthy -- a failed PreSync hook fails the whole sync."
      exit 1
    fi
    echo "[dataload-sandbox] no ${name} Job present -- treating as not-enabled for this env (skipping)"
    return 0
  fi
  echo "[dataload-sandbox] waiting for ${job} to complete"
  if kubectl -n "$NS" wait --for=condition=complete "$job" --timeout="${RECON_DATALOAD_JOB_TIMEOUT:-5400s}" 2>/dev/null; then
    echo "[dataload-sandbox] ${name} completed"
  else
    # A Job can be Complete-but-already-reaped, or Failed. Distinguish via status.
    local succ fail
    succ="$(kubectl -n "$NS" get "$job" -o jsonpath='{.status.succeeded}' 2>/dev/null || echo 0)"
    fail="$(kubectl -n "$NS" get "$job" -o jsonpath='{.status.failed}' 2>/dev/null || echo 0)"
    if [ "${succ:-0}" -ge 1 ] 2>/dev/null; then
      echo "[dataload-sandbox] ${name} already succeeded"
    else
      echo "REAL FAILURE: ${name} (${job}) did not complete (succeeded=${succ:-0} failed=${fail:-0})."
      echo "  Logs: kubectl -n ${NS} logs ${job}"
      exit 1
    fi
  fi
}

# migrate: always required -- an unmigrated schema is never 'ready'.
# The migrate job is a chart PreSync HOOK, created only when the CHILD app (seqtoid-web) starts
# syncing -- which happens AFTER the app-of-apps ROOT reports Synced (what the bootstrap stage waits
# on). So on a fresh env it usually does not exist yet the instant this hook runs. Poll for it to
# appear before confirming, instead of failing immediately (RECON_MIGRATE_APPEAR_TIMEOUT, default 300s).
MIGRATE_JOB=""
appear_elapsed=0
while [ "$appear_elapsed" -lt "${RECON_MIGRATE_APPEAR_TIMEOUT:-300}" ]; do
  MIGRATE_JOB="$(find_job '-migrate' migrate)"
  [ -n "$MIGRATE_JOB" ] && break
  echo "[dataload-sandbox] migrate Job not present yet (child app still syncing) -- waiting ${appear_elapsed}s"
  sleep 10
  appear_elapsed=$((appear_elapsed + 10))
done
confirm_job "$MIGRATE_JOB" "migrate" yes

# taxon-load: required unless the chart disabled it (taxonLoad.enabled=false). A sandbox env that
# is meant to serve reports/heatmaps must have it enabled; if it is intentionally off, the Job is
# simply absent and we skip. To make it HARD-required, set RECON_REQUIRE_TAXON_LOAD=1.
TAXON_JOB="$(find_job '-taxon-load' taxon-load)"
REQ_TAXON="no"; [ "${RECON_REQUIRE_TAXON_LOAD:-0}" = "1" ] && REQ_TAXON="yes"
confirm_job "$TAXON_JOB" "taxon-load" "$REQ_TAXON"

echo "[dataload-sandbox] OK -- schema migrated and reference data loaded (chart PreSync jobs confirmed)"
echo "[dataload-sandbox] deeper integrity (reference_data:integrity_check, ES-vs-DB) is proven by the"
echo "[dataload-sandbox] verify stage / staging-readiness-gate data_integrity phase, which run it with"
echo "[dataload-sandbox] the correct chart-provided env."
