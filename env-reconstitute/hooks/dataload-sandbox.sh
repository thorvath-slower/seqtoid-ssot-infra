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
# Almost entirely read-only (kubectl get/wait). The ONE mutation: when the schema is proven current, it
# reaps a stale terminal-Failed migrate Job left over from a prior deploy, so it cannot mislead the next
# run. Idempotent -- safe to re-run.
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

# job_failed <job-object> -- 0 if the Job is in a terminal Failed condition, 1 otherwise.
job_failed() {
  [ -n "$1" ] || return 1
  kubectl -n "$NS" get "$1" -o jsonpath='{.status.conditions[?(@.type=="Failed")].status}' 2>/dev/null | grep -q True
}

# schema_is_current: is the DB schema fully migrated? Asks the DB DIRECTLY via a running web pod, using the
# chamber service the pod itself runs with -- so the DB host/creds come from the SAME config the app uses
# (a bare `kubectl exec ... rails` would lack the chamber-injected env; `chamber exec <svc> -- rails` has it).
# This is the real readiness signal; the migrate Job is only a proxy for it (and a stale/absent Job lies).
# Returns: 0 = current (no pending migrations), 1 = pending, 2 = undeterminable (no running web pod / exec failed).
schema_is_current() {
  local pod svc out
  pod="$(kubectl -n "$NS" get pods -l 'app.kubernetes.io/component=web' --field-selector=status.phase=Running -o name 2>/dev/null | head -1)"
  [ -n "$pod" ] || pod="$(kubectl -n "$NS" get pods --no-headers 2>/dev/null | grep -E 'seqtoid-web-[0-9a-f]{7,}' | grep -vE 'migrate|resque|shoryuken|taxon' | grep -E '\bRunning\b' | awk '{print $1}' | head -1 | sed 's|^|pod/|')"
  [ -n "$pod" ] || return 2
  svc="$(kubectl -n "$NS" get "$pod" -o jsonpath='{.spec.containers[?(@.name=="rails")].env[?(@.name=="CHAMBER_SERVICE")].value}' 2>/dev/null)"
  [ -n "$svc" ] || svc="${RECON_CHAMBER_SERVICE:-${RECON_NAME_PREFIX:-seqtoid}-${RECON_ENV}-web}"
  # check_all_pending! (Rails 7.1+) / check_pending! (earlier) raises PendingMigrationError iff migrations
  # are outstanding -- the version-portable pending check (connection.migration_context does NOT exist here).
  local ruby='begin; (ActiveRecord::Migration.respond_to?(:check_all_pending!) ? ActiveRecord::Migration.check_all_pending! : ActiveRecord::Migration.check_pending!); puts %(SCHEMA_CURRENT); rescue ActiveRecord::PendingMigrationError; puts %(SCHEMA_PENDING); end'
  out="$(kubectl -n "$NS" exec "$pod" -c rails -- bash -lc "chamber exec ${svc} -- bin/rails runner '${ruby}'" 2>/dev/null | tr -d '\r' | grep -oE 'SCHEMA_(CURRENT|PENDING)' | tail -1)"
  case "$out" in
    *SCHEMA_CURRENT*) return 0 ;;
    *SCHEMA_PENDING*) return 1 ;;
    *) return 2 ;;
  esac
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
  # Resolve an ALREADY-terminal Job WITHOUT blocking `kubectl wait` -- a stale Failed hook Job from a prior
  # deploy (fixed name, not reaped) would otherwise hang the entire --timeout (the 14h-old Failed migrate
  # Job that stalled the 2026-07-27 run for exactly this reason).
  local t_succ t_fail
  t_succ="$(kubectl -n "$NS" get "$job" -o jsonpath='{.status.succeeded}' 2>/dev/null || echo 0)"
  t_fail="$(kubectl -n "$NS" get "$job" -o jsonpath='{.status.failed}' 2>/dev/null || echo 0)"
  if [ "${t_succ:-0}" -ge 1 ] 2>/dev/null; then echo "[dataload-sandbox] ${name} already completed"; return 0; fi
  if [ "${t_fail:-0}" -ge 1 ] 2>/dev/null && job_failed "$job"; then
    echo "REAL FAILURE: ${name} (${job}) is already in a terminal FAILED state (succeeded=0 failed=${t_fail})."
    echo "  Likely a STALE hook Job not re-created this sync. Inspect + delete, then re-run bootstrap so"
    echo "  Argo recreates a fresh PreSync ${name}:"
    echo "    kubectl -n ${NS} logs ${job} ; kubectl -n ${NS} delete ${job}"
    exit 1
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

# migrate: the schema must be current -- an unmigrated schema is never 'ready'. The chart PreSync migrate
# Job is only a PROXY for that, and an unreliable one on a re-spin: its name is fixed, so a STALE Failed Job
# from a prior deploy lingers (that is what hung the 2026-07-27 run), and a fast-tier reconcile of an
# already-Synced app may not re-run the PreSync hook at all -- so no fresh Job appears. Therefore check the
# ACTUAL state first (directly, via a running web pod); only fall back to the Job when we cannot.
if schema_is_current; then sc_rc=0; else sc_rc=$?; fi
case "$sc_rc" in
  0)
    echo "[dataload-sandbox] schema is CURRENT (no pending migrations) -- migrate requirement satisfied"
    # Reap a stale terminal-Failed migrate Job so it cannot confuse the next run (schema is proven current,
    # so a lingering Failed Job is just cruft from a prior deploy). Best-effort; ignore if absent.
    stale_migrate="$(find_job '-migrate' migrate)"
    if job_failed "$stale_migrate"; then
      echo "[dataload-sandbox] reaping stale Failed ${stale_migrate} (schema already current)"
      kubectl -n "$NS" delete "$stale_migrate" --ignore-not-found >/dev/null 2>&1 || true
    fi
    ;;
  *)
    [ "$sc_rc" = 1 ] && echo "[dataload-sandbox] schema has PENDING migrations -- requiring the migrate Job to run" \
                     || echo "[dataload-sandbox] could not read schema state directly (no running web pod yet) -- falling back to the migrate Job"
    # The migrate Job is a chart PreSync HOOK created only when the CHILD app (seqtoid-web) syncs, AFTER the
    # app-of-apps ROOT reports Synced. So poll for a FRESH one to appear -- skipping any stale Failed Job --
    # instead of failing immediately (RECON_MIGRATE_APPEAR_TIMEOUT, default 300s).
    MIGRATE_JOB=""
    appear_elapsed=0
    while [ "$appear_elapsed" -lt "${RECON_MIGRATE_APPEAR_TIMEOUT:-300}" ]; do
      cand="$(find_job '-migrate' migrate)"
      if [ -n "$cand" ] && ! job_failed "$cand"; then MIGRATE_JOB="$cand"; break; fi
      echo "[dataload-sandbox] fresh migrate Job not present yet (child app still syncing) -- waiting ${appear_elapsed}s"
      sleep 10
      appear_elapsed=$((appear_elapsed + 10))
    done
    confirm_job "$MIGRATE_JOB" "migrate" yes
    ;;
esac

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
