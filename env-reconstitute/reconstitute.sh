#!/usr/bin/env bash
# Push-button environment reconstitution: one command to tear down and rebuild an
# environment from the SSOT into a known-good, ready-to-go state.
#
#   make env-reconstitute ENV=dev                 # PLAN (safe, the default)
#   make env-reconstitute ENV=dev APPLY=1         # actually do it (through the guard gauntlet)
#
# Works for all three environments; the pipeline is identical (env parity), only the
# per-env SIZING/RESILIENCE (single_nat, node counts, AZ spread) and the GUARDS differ:
#   dev     -- the playground: enabled, one typed confirmation.
#   staging -- HELD while it is being refactored: fails closed.
#   prod    -- maximum guards: typed phrase + reason + verified backup + approval token +
#              explicit understand-flag, and plan-is-the-default.
#
# SAFE BY DEFAULT: without --apply this only PLANS. Nothing is destroyed or created. The
# destructive-intent guards fire only on --apply.
#
# It does NOT bypass the SSOT: applies go through the same terraform stacks and (for the
# heavy stacks that cannot apply locally on arm64 -- the "Rosetta wall") the same CI apply
# path. This is an orchestrator over the sanctioned mechanisms, not a side door.
set -euo pipefail

RECON_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export RECON_ROOT
# shellcheck source=lib/policy.sh
. "${RECON_ROOT}/lib/policy.sh"

STAGES_DEFAULT="preflight teardown provision bootstrap dataload verify"

usage() {
  cat >&2 <<EOF
Usage: reconstitute.sh --env <dev|staging|prod> [--apply] [--only "<stages>"] [--list]

  --env ENV        target environment (required)
  --apply          perform the reconstitution (default is PLAN only)
  --only "a b c"   run only these stages (default: ${STAGES_DEFAULT})
  --list           list stages and the env's guard policy, then exit

  Guard inputs (env-dependent; see config/envs.conf):
    RECON_CONFIRM="<phrase>"      typed confirmation (non-interactive)
    RECON_REASON="..."           why (ticket/incident)
    RECON_APPROVAL_TOKEN="..."   second-person approval
    RECON_BACKUP_VERIFIED=1      or provide hooks/verify-backup-<env>.sh
    RECON_I_UNDERSTAND=1         affirm this destroys the env
    RECON_SKIP_ACCOUNT_CHECK=1   plan/offline only -- skip the STS account guard
EOF
}

ENV=""; MODE="plan"; ONLY=""; DO_LIST=0
while [ $# -gt 0 ]; do
  case "$1" in
    --env) ENV="${2:-}"; shift 2 ;;
    --apply) MODE="apply"; shift ;;
    --plan) MODE="plan"; shift ;;
    --only) ONLY="${2:-}"; shift 2 ;;
    --list) DO_LIST=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) usage; die "unknown argument: $1" ;;
  esac
done

[ -n "$ENV" ] || { usage; die "--env is required"; }
gate_known_env "$ENV"

if [ "$DO_LIST" = "1" ]; then
  echo "Environment: ${ENV}"
  echo "  enabled                : $(policy "$ENV" enabled false)"
  echo "  aws_account            : $(policy "$ENV" aws_account '<unset>')"
  echo "  single_nat (dev-sizing): $(policy "$ENV" single_nat false)"
  echo "  default_mode           : $(policy "$ENV" default_mode plan)"
  echo "  gates on --apply       : understand=$(policy "$ENV" require_understand_flag true) reason=$(policy "$ENV" require_reason true) backup=$(policy "$ENV" require_backup_verified true) approval=$(policy "$ENV" require_approval_token true) typed=$(policy "$ENV" require_typed_confirm true)"
  echo "  typed phrase           : $(policy "$ENV" typed_phrase "reconstitute ${ENV}")"
  echo ""
  echo "Stages (in order): ${STAGES_DEFAULT}"
  exit 0
fi

STAGES="${ONLY:-$STAGES_DEFAULT}"

echo "=================================================================="
echo " env-reconstitute  env=${ENV}  mode=${MODE}"
echo "=================================================================="

# THE GUARD GAUNTLET -- runs before any stage. Fails closed.
run_guard_gauntlet "$ENV" "$MODE"

# Context handed to every stage.
export RECON_ENV="$ENV"
export RECON_MODE="$MODE"
export RECON_SINGLE_NAT="$(policy "$ENV" single_nat false)"
export RECON_INFRA_DIR="${RECON_INFRA_DIR:-$(cd "${RECON_ROOT}/.." && pwd)/infra}"

start_ts=$(date -u +%s)
declare -a RESULTS
for stage in $STAGES; do
  script="${RECON_ROOT}/stages/$(printf '%s' "$stage" | sed -E 's/^([0-9]+-)?//')"
  # resolve NN-name.sh
  match=$(ls "${RECON_ROOT}/stages/"[0-9][0-9]-"${stage}".sh 2>/dev/null | head -1 || true)
  [ -n "$match" ] || { echo "  stage '${stage}' has no script -- skipping"; continue; }
  echo ""
  echo "----- stage: ${stage} (${MODE}) -----"
  if bash "$match"; then
    RESULTS+=("${stage}=OK")
    echo "----- ${stage}: OK -----"
  else
    RESULTS+=("${stage}=FAIL")
    echo "----- ${stage}: FAILED -----"
    echo ""
    echo "RECONSTITUTION HALTED at stage '${stage}'. Environment may be partially built."
    echo "Stages are idempotent: fix the cause and re-run (optionally --only \"${stage} ...\")."
    exit 1
  fi
done

dur=$(( $(date -u +%s) - start_ts ))
echo ""
echo "=================================================================="
echo " ${ENV} reconstitution ${MODE} complete in ${dur}s"
printf '   %s\n' "${RESULTS[@]}"
if [ "$MODE" = "plan" ]; then
  echo ""
  echo " This was a PLAN. Nothing was changed. Re-run with --apply (APPLY=1) to execute,"
  echo " which will require the '${ENV}' guard gauntlet above to be satisfied."
fi
echo "=================================================================="
