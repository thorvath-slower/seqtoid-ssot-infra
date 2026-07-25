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
Usage: reconstitute.sh --env <dev|staging|prod|sandbox|prod-preview> [--apply] [--only "<stages>"] [--list]

  --env ENV        target environment (required). sandbox = additive rehearsal in the idseq-support
                   account; prod-preview = locked-down pre-prod in the prod account (never real prod).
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
  echo "  vpc_cidr               : $(policy "$ENV" vpc_cidr '<unset -- foundation default>')"
  echo "  name_prefix            : $(policy "$ENV" name_prefix '<unset -- foundation default (czid)>')"
  echo "  default_mode           : $(policy "$ENV" default_mode plan)"
  echo "  gates on --apply       : understand=$(policy "$ENV" require_understand_flag true) reason=$(policy "$ENV" require_reason true) backup=$(policy "$ENV" require_backup_verified true) approval=$(policy "$ENV" require_approval_token true) typed=$(policy "$ENV" require_typed_confirm true)"
  echo "  typed phrase           : $(policy "$ENV" typed_phrase "reconstitute ${ENV}")"
  echo "  wiring: appofapps      : $(policy "$ENV" appofapps_manifest '<unwired -- bootstrap fails closed on apply>')"
  echo "  wiring: smoke_url      : $(policy "$ENV" smoke_url '<unwired -- verify fails closed on apply>')"
  echo "  wiring: dataload hook  : $([ -x "${RECON_ROOT}/hooks/dataload-${ENV}.sh" ] && echo "hooks/dataload-${ENV}.sh" || echo '<unwired -- dataload fails closed on apply>')"
  echo "  wiring: backend_hcl    : $(policy "$ENV" backend_hcl '<unset -- init uses stack-default backend>')"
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
# Per-env VPC CIDR passed to the foundation (-var=vpc_cidr). Blank -> foundation uses its own
# default; kept non-overlapping across envs (see the allocation note in config/envs.conf).
export RECON_VPC_CIDR="${RECON_VPC_CIDR:-$(policy "$ENV" vpc_cidr "")}"
# Per-env resource-name prefix passed to the foundation (-var=name_prefix). dev stays `czid` (live);
# fresh builds (sandbox, prod-preview) use `seqtoid` so the NEW resources carry the new naming scheme
# without renaming any live object. Blank -> foundation default.
export RECON_NAME_PREFIX="${RECON_NAME_PREFIX:-$(policy "$ENV" name_prefix "")}"
# Whether the foundation creates the account-global GitHub OIDC provider (false = data-source the
# existing one; needed where it already exists, e.g. sandbox's legacy account). Default true.
export RECON_CREATE_GITHUB_OIDC="${RECON_CREATE_GITHUB_OIDC:-$(policy "$ENV" create_github_oidc true)}"
export RECON_INFRA_DIR="${RECON_INFRA_DIR:-$(cd "${RECON_ROOT}/.." && pwd)/infra}"
# Workspace root: the common parent of the sibling repos (seqtoid-ssot-infra, cypherid-web-infra,
# seqtoid-web, ...). Used to resolve workspace-relative wiring paths like the app-of-apps manifest.
export RECON_WORKSPACE="${RECON_WORKSPACE:-$(cd "${RECON_ROOT}/../.." && pwd)}"

# WIRING RESOLUTION -- pull each stage's per-env inputs from the SSOT (config/envs.conf) so the
# operator does not hand-pass them. An explicit RECON_* env var always wins (override for one-offs
# / CI); otherwise we take the env's configured value. A blank value stays blank, so a stage whose
# input is not yet wired for this env fails closed on --apply (and explains itself on plan) rather
# than guessing. The data-load action is NOT resolved here: it is a per-env hook (see the dataload
# stage) because migrate + reference-data steps are richer than a single string.
export RECON_APPOFAPPS_MANIFEST="${RECON_APPOFAPPS_MANIFEST:-$(policy "$ENV" appofapps_manifest "")}"
# The Argo AppProject the app-of-apps root declares (bootstrap applies it BEFORE the root, or Argo
# rejects the root Application). Empty -> bootstrap skips it (env reuses an existing project).
export RECON_APPPROJECT_MANIFEST="${RECON_APPPROJECT_MANIFEST:-$(policy "$ENV" appproject_manifest "")}"
# App namespace + ServiceAccount bootstrap pre-creates (with the IRSA role) to break the fresh-namespace
# migrate-hook/SA deadlock. Empty app_service_account -> bootstrap skips the pre-create.
export RECON_APP_NAMESPACE="${RECON_APP_NAMESPACE:-$(policy "$ENV" app_namespace "")}"
export RECON_APP_SERVICE_ACCOUNT="${RECON_APP_SERVICE_ACCOUNT:-$(policy "$ENV" app_service_account "")}"
export RECON_SMOKE_URL="${RECON_SMOKE_URL:-$(policy "$ENV" smoke_url "")}"

# Per-env terraform S3 backend config (each env's state in its OWN account -- no cross-account
# state). Resolved to an ABSOLUTE path (from infra/state-foundation/) so the provision/teardown
# stages can pass it as -backend-config from inside any stack dir. If the configured file does
# not exist yet (e.g. sandbox before its bootstrap), RECON_BACKEND_HCL stays empty and init falls
# back to whatever the stack's backend.tf configures -- honest unwired state, no silent default.
_bhcl="${RECON_BACKEND_HCL:-$(policy "$ENV" backend_hcl "")}"
if [ -n "$_bhcl" ]; then
  case "$_bhcl" in /*) ;; *) _bhcl="${RECON_INFRA_DIR}/state-foundation/${_bhcl}" ;; esac
  [ -f "$_bhcl" ] && export RECON_BACKEND_HCL="$_bhcl" || { echo "  [wiring] backend_hcl '${_bhcl}' not found -- init will use the stack default backend" >&2; export RECON_BACKEND_HCL=""; }
else
  export RECON_BACKEND_HCL=""
fi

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
