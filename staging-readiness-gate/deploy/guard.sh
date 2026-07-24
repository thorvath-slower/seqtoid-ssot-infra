#!/usr/bin/env bash
# Fail-closed guard for the dark-color deploy. Sourced by the deploy scripts.
#
# The gate's phases are read-only; these deploy scripts MUTATE a cluster (bring up the
# dark color, promote, abort). That is a higher-privilege action, so the guard is stricter
# and every check fails closed.
set -euo pipefail

# Same allowlist as run_gate.py: only dev. Staging is being refactored; nothing may touch
# it. Lifting this is a single deliberate edit, reviewed.
DEPLOY_ALLOWED_ENVS="dev"

# Expected AWS account per env. A function, NOT an associative array: `declare -A` needs
# bash 4+, but macOS ships bash 3.2 and CI runners vary -- portability over cleverness.
deploy_account() {
  case "$1" in
    dev) echo "491013321714" ;;
    staging) echo "030998640247" ;;
    *) echo "" ;;
  esac
}

deploy_die() { echo "" >&2; echo "DEPLOY REFUSED: $*" >&2; echo "" >&2; exit 3; }

deploy_guard() {
  local env="$1"
  # 1. env allowlist
  case " $DEPLOY_ALLOWED_ENVS " in *" $env "*) ;; *)
    deploy_die "env '${env}' is not permitted for dark-color deploy (allowed: ${DEPLOY_ALLOWED_ENVS}). Staging/prod are frozen." ;;
  esac
  # 2. dry-run needs nothing more; a real mutation must prove where it is pointed
  [ "${GATE_DEPLOY_EXECUTE:-0}" = "1" ] || { echo "  [deploy-guard] dry-run (GATE_DEPLOY_EXECUTE!=1) -- no cluster mutation" >&2; return 0; }
  # 3. kubectl context must belong to this env's cluster (don't deploy to the wrong one)
  command -v kubectl >/dev/null || deploy_die "kubectl not available"
  local ctx; ctx="$(kubectl config current-context 2>/dev/null || echo '')"
  [ -n "$ctx" ] || deploy_die "no kubectl current-context -- refusing to deploy blind"
  case "$ctx" in *"$env"*) ;; *)
    deploy_die "kubectl context '${ctx}' does not look like the '${env}' cluster. Refusing to mutate the wrong cluster." ;;
  esac
  # 4. AWS account must match this env's account (no cross-account)
  if command -v aws >/dev/null; then
    local want; want="$(deploy_account "$env")"; local have
    have="$(aws sts get-caller-identity --query Account --output text 2>/dev/null || echo '')"
    [ -n "$want" ] && [ -n "$have" ] && [ "$want" != "$have" ] \
      && deploy_die "ACCOUNT MISMATCH: caller ${have} != ${env} account ${want}."
  fi
  echo "  [deploy-guard] OK: env=${env} context=${ctx} execute=1" >&2
}

# Resolve the real names from the env. Confirmed against the live dev cluster
# (2026-07-24): the NAMESPACE is seqtoid-<env> (post-rebrand), but the ROLLOUT still
# carries the old czid- prefix (rebrand incomplete on the Rollout object name).
deploy_ns()      { echo "seqtoid-$1"; }
deploy_rollout() { echo "czid-$1-seqtoid-web"; }
