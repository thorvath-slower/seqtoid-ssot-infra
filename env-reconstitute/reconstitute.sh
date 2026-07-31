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
# Demo presentation layer (no-op unless RECON_DEMO=1). Only changes how progress is shown.
# shellcheck source=lib/demo.sh
. "${RECON_ROOT}/lib/demo.sh"

STAGES_DEFAULT="preflight teardown provision bootstrap dataload verify"

usage() {
  cat >&2 <<EOF
Usage: reconstitute.sh --env <dev|staging|prod|sandbox|prod-preview> [--apply] [--only "<stages>"] [--demo] [--list]

  --env ENV        target environment (required). sandbox = additive rehearsal in the idseq-support
                   account; prod-preview = locked-down pre-prod in the prod account (never real prod).
  --apply          perform the reconstitution (default is PLAN only)
  --only "a b c"   run only these stages (default: ${STAGES_DEFAULT})
  --demo           presentation mode: milestone-only output, a live heartbeat over long applies
                   (elapsed + resource count), per-stage timing, and a LIVE -> URL finale. Changes
                   only HOW progress is shown, never what runs. Env RECON_DEMO_HEARTBEAT_SECS (15).
                   PINNED TO SANDBOX: refuses any env but sandbox (account 941377154785) so a demo
                   never disturbs prod; --demo --apply also refuses RECON_SKIP_ACCOUNT_CHECK.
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
    --demo) RECON_DEMO=1; shift ;;
    --list) DO_LIST=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) usage; die "unknown argument: $1" ;;
  esac
done

# Presentation mode: exported so each stage (a separate bash process) shows the same milestone
# output + heartbeat. Refresh the demo color palette now that --demo has been parsed.
export RECON_DEMO="${RECON_DEMO:-0}"
demo_init_color

[ -n "$ENV" ] || { usage; die "--env is required"; }
gate_known_env "$ENV"

# --demo is PINNED to the sandbox account: a live demo must never disturb prod. Deny-by-default to any
# env but sandbox (the idseq-support rehearsal account). This is belt-and-suspenders with gate_account
# below -- sandbox resolves to STS-verified account 941377154785 -- so the chain is
# --demo => env sandbox => proven-in-941377154785 before anything is created. Retargeting the demo to
# another env is possible but must be DELIBERATE (RECON_DEMO_ENV=<env>); it is never sandbox by mistake.
if [ "$RECON_DEMO" = "1" ]; then
  DEMO_ENV="${RECON_DEMO_ENV:-sandbox}"
  [ "$ENV" = "$DEMO_ENV" ] || die "--demo is pinned to '${DEMO_ENV}' and refuses env '${ENV}'.
  A live demo must not touch prod. Run:  reconstitute.sh --env ${DEMO_ENV} --demo ...
  (To deliberately demo a different env, set RECON_DEMO_ENV=<env> -- it defaults to sandbox.)"
  # A demo APPLY must PROVE which account it is in -- never let the STS account guard be bypassed here.
  if [ "$MODE" = "apply" ] && [ "${RECON_SKIP_ACCOUNT_CHECK:-0}" = "1" ]; then
    die "--demo --apply must verify the target account: refusing RECON_SKIP_ACCOUNT_CHECK=1.
  The STS account check proves we are in the sandbox account before anything is created."
  fi
fi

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

# Tier mechanism (see lib/tiers.sh). full (default, mechanism A): every stack ephemeral -- build from
# scratch, tear all down. fast (mechanism B): keep the persistent tier (foundation, search) UP and recycle
# only the ephemeral tier (data restored from RECON_DB_SNAPSHOT, app, addons, workflows). On-demand escape
# hatches in fast mode: RECON_PERSIST_UPDATE=1 (re-apply persistent tier), RECON_PERSIST_TEARDOWN=1
# (also destroy it).
export RECON_MODE_TIER="${RECON_MODE_TIER:-full}"
case "$RECON_MODE_TIER" in full | fast) ;; *) echo "REAL FAILURE: RECON_MODE_TIER must be 'full' or 'fast' (got '${RECON_MODE_TIER}')"; exit 1 ;; esac

if demo_on; then
  demo_banner "$_D_C" "env-reconstitute   env=${ENV}   mode=${MODE}   tier=${RECON_MODE_TIER}"
else
  echo "=================================================================="
  echo " env-reconstitute  env=${ENV}  mode=${MODE}  tier=${RECON_MODE_TIER}"
fi
[ "$RECON_MODE_TIER" = "fast" ] && echo "   persistent tier KEPT (foundation, search)  persist_update=${RECON_PERSIST_UPDATE:-0} persist_teardown=${RECON_PERSIST_TEARDOWN:-0}  db_seed=${RECON_DB_SNAPSHOT:-<none>}"
demo_on || echo "=================================================================="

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
# Pipeline deployment-environment identity (workflows stack -var=deployment_environment + Chamber
# SWIPE_APP_NAME). Blank -> the stack falls back to environment (unchanged for dev/sandbox). Set to a
# unique token (e.g. seqtoid-staging) where a live legacy idseq-swipe-<env> shares the account, so the
# swipe app_name (idseq-swipe-<deployment_environment>) + aligner queues never collide. See envs.conf.
export RECON_DEPLOYMENT_ENVIRONMENT="${RECON_DEPLOYMENT_ENVIRONMENT:-$(policy "$ENV" deployment_environment "")}"
# Swipe MAIN Batch queue sizing (host-filter/postprocess/experimental) by size_profile. The workflows
# stack defaults spot/on_demand max_vcpus to 64 -- fine for a lean throwaway, but a prod-shaped env then
# serializes a burst of samples behind ~4 concurrent 128GB host-filter jobs (samples taking hours). A
# prod profile gets a real ceiling (min stays 0, so it still idles free). Blank on lean/default -> not
# passed -> the stack's 64 default, unchanged. (The aligner queues are already sized 9600 in-stack.)
export RECON_SIZE_PROFILE="${RECON_SIZE_PROFILE:-$(policy "$ENV" size_profile lean)}"
if [ "$RECON_SIZE_PROFILE" = "prod" ]; then
  export RECON_SPOT_MAX_VCPUS="${RECON_SPOT_MAX_VCPUS:-4096}"
  export RECON_ON_DEMAND_MAX_VCPUS="${RECON_ON_DEMAND_MAX_VCPUS:-1024}"
fi
# Whether the foundation creates the account-global GitHub OIDC provider (false = data-source the
# existing one; needed where it already exists, e.g. sandbox's legacy account). Default true.
export RECON_CREATE_GITHUB_OIDC="${RECON_CREATE_GITHUB_OIDC:-$(policy "$ENV" create_github_oidc true)}"
# external-dns per-env DNS scoping (state-foundation/addons). Exported as TF_VAR_ rather than plumbed
# through 20-provision's $ARGS so the LIST value (zone_id_filters) sidesteps that stage's intentional
# unquoted word-split/glob expansion; stacks that do not declare these vars ignore the env vars, so this
# is inert for every stack but addons. Each is guarded on a non-blank policy value, so envs that do not
# configure external-dns (dev/sandbox/prod-preview) keep the addons stack's own defaults untouched.
#   external_dns_domain            -> external-dns domainFilter (records it will manage).
#   external_dns_zone_id           -> the single in-account hosted zone id; drives BOTH the runtime
#     zone-id-filter AND the IRSA policy's route53 resource scope, so they can never drift. Scoping the
#     IAM grant matters specifically in the same-account case: external-dns writes route53 with its OWN
#     role (no assume-role hop), so that role MUST be allowed on the target zone -- the addons default
#     scopes route53:ChangeResourceRecordSets to the PROD zone, which would AccessDeny the in-account one.
#   external_dns_same_account=true -> force the assume-role EMPTY: the zone is in THIS account, so
#     external-dns uses its local IRSA route53 grant directly instead of assuming the prod writer role
#     (the addons default). Only exported when true, so it never overrides a cross-account env's default.
_recon_edns_domain="$(policy "$ENV" external_dns_domain "")"
_recon_edns_zone="$(policy "$ENV" external_dns_zone_id "")"
_recon_edns_same_account="$(policy "$ENV" external_dns_same_account "")"
[ -n "$_recon_edns_domain" ] && export TF_VAR_external_dns_domain="$_recon_edns_domain"
if [ -n "$_recon_edns_zone" ]; then
  export TF_VAR_external_dns_zone_id_filters="[\"${_recon_edns_zone}\"]"
  export TF_VAR_external_dns_zone_arns="[\"arn:aws:route53:::hostedzone/${_recon_edns_zone}\"]"
fi
[ "$_recon_edns_same_account" = "true" ] && export TF_VAR_external_dns_assume_role_arn=""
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
# TEMPORARY cross-env seed sources (env-staging reuses dev's Auth0 tenant + user accounts until it gets
# its own). Blank => the matching hook no-ops, so this is inert for any env that does not opt in:
#   auth0_src_env    -> chamber-seed-<env>.sh overrides AUTH0_* from that env's chamber (dev tenant).
#   seed_users_src_env -> seed-users-<env>.sh copies that env's User rows into this env's fresh DB.
# The hooks read these from the environment; export them from the SSOT so the operator need not.
export RECON_AUTH0_SRC_ENV="${RECON_AUTH0_SRC_ENV:-$(policy "$ENV" auth0_src_env "")}"
export RECON_SEED_USERS_SRC_ENV="${RECON_SEED_USERS_SRC_ENV:-$(policy "$ENV" seed_users_src_env "")}"

# Full taxon lineage load (dataload stage, hooks/full-taxon-load-<env>.sh). The chart's PreSync taxon-load
# seeds a fast SLICE; this runs the blue/green FULL load over it so a rebuilt user-facing env serves the
# whole lineage. Gated + idempotent (skips when the DB already holds >= min_rows). Blank/absent policy =>
# the hook's own defaults; taxon_full_load=false disables it. Bump version/file_key on a taxon refresh.
export RECON_TAXON_FULL_LOAD="${RECON_TAXON_FULL_LOAD:-$(policy "$ENV" taxon_full_load "")}"
export RECON_TAXON_FULL_VERSION="${RECON_TAXON_FULL_VERSION:-$(policy "$ENV" taxon_full_version "")}"
export RECON_TAXON_FULL_FILE_KEY="${RECON_TAXON_FULL_FILE_KEY:-$(policy "$ENV" taxon_full_file_key "")}"
export RECON_TAXON_FULL_MIN_ROWS="${RECON_TAXON_FULL_MIN_ROWS:-$(policy "$ENV" taxon_full_min_rows "")}"

# HA/autoscaling profile (data + search stacks). Blank for dev/staging/sandbox/prod -> the stacks' lean
# defaults (single-AZ, fixed sizing), unchanged. prod-preview sets ha_profile=multi-region -> Aurora
# Serverless v2 + multi-AZ Aurora/Redis failover (see infra/state-foundation/data + PROD-HA-MULTIREGION-DESIGN.md).
export RECON_HA_PROFILE="${RECON_HA_PROFILE:-$(policy "$ENV" ha_profile "")}"

# Aurora instance count (data stack). Blank for dev/sandbox/prod -> the stack default (1, single instance),
# unchanged. staging sets db_instance_count=2 -> a writer + a reader RDS spreads across AZs for Multi-AZ
# automatic failover, WITHOUT ha_profile (staging stays provisioned, not Serverless v2 + RDS Proxy). This
# is the lean failover knob (SMP-1465); prod-preview leaves it blank because ha_profile already forces >=2.
export RECON_DB_INSTANCE_COUNT="${RECON_DB_INSTANCE_COUNT:-$(policy "$ENV" db_instance_count "")}"

# Karpenter (addons stack). Blank/false for dev/staging/sandbox/prod -> managed nodegroup + cluster-autoscaler
# only, unchanged. prod-preview sets enable_karpenter=true -> the addons module installs the Karpenter
# controller + node role + SQS interruption (NodePool/EC2NodeClass come via Argo from the deploy repo).
export RECON_ENABLE_KARPENTER="${RECON_ENABLE_KARPENTER:-$(policy "$ENV" enable_karpenter "")}"

# Samples-bucket CORS allowed origin (app stack) = the env's own host, scoped like dev (browser upload).
# Derived from the smoke_url (scheme+host, no path). Blank smoke_url -> not set -> the stack default "*".
[ -n "${RECON_SMOKE_URL:-}" ] && export RECON_CORS_ALLOWED_ORIGIN="${RECON_CORS_ALLOWED_ORIGIN:-${RECON_SMOKE_URL}}"

# Compute scale-to-zero node sizing (foundation EKS managed nodegroup). Blank for dev/staging/sandbox/prod
# -> the foundation's min2/max6/desired4 default, unchanged. prod-preview sets a lean floor (min/desired 1)
# so it idles cheap and the cluster-autoscaler + HPA scale up on demand (see envs.conf prod-preview).
export RECON_EKS_NODE_MIN_SIZE="${RECON_EKS_NODE_MIN_SIZE:-$(policy "$ENV" eks_node_min_size "")}"
export RECON_EKS_NODE_MAX_SIZE="${RECON_EKS_NODE_MAX_SIZE:-$(policy "$ENV" eks_node_max_size "")}"
export RECON_EKS_NODE_DESIRED_SIZE="${RECON_EKS_NODE_DESIRED_SIZE:-$(policy "$ENV" eks_node_desired_size "")}"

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
  sstart=$(date -u +%s)
  if bash "$match"; then
    RESULTS+=("${stage}=OK")
    if demo_on; then demo_ok "stage ${stage} complete  ($(demo_since "$sstart"))"; else echo "----- ${stage}: OK -----"; fi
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
durstr="$(printf '%dm%02ds' $(( dur / 60 )) $(( dur % 60 )))"
echo ""
if demo_on && [ "$MODE" = "apply" ] && [ -n "${RECON_SMOKE_URL:-}" ]; then
  # The money shot: env is fully reconstituted and PROVEN serving (verify GET / -> 2xx/3xx ran above).
  demo_banner "$_D_G" "${ENV} is LIVE in ${durstr}" "->  ${RECON_SMOKE_URL}/"
  printf '   %s\n' "${RESULTS[@]}"
elif demo_on; then
  demo_banner "$_D_C" "${ENV} reconstitution ${MODE} complete in ${durstr}"
  printf '   %s\n' "${RESULTS[@]}"
  [ "$MODE" = "plan" ] && echo " (PLAN only -- nothing changed. Re-run with --apply to execute.)"
else
  echo "=================================================================="
  echo " ${ENV} reconstitution ${MODE} complete in ${dur}s"
  printf '   %s\n' "${RESULTS[@]}"
  if [ "$MODE" = "plan" ]; then
    echo ""
    echo " This was a PLAN. Nothing was changed. Re-run with --apply (APPLY=1) to execute,"
    echo " which will require the '${ENV}' guard gauntlet above to be satisfied."
  fi
  echo "=================================================================="
fi
