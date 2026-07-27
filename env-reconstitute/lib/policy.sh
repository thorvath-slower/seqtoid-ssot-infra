#!/usr/bin/env bash
# Policy lookup + the guard gauntlet. Sourced by reconstitute.sh.
#
# Design principle: FAIL CLOSED. Every helper defaults to the strictest posture when a
# value is missing or unexpected, so a config typo can only ever block reconstitution,
# never wave it through.

RECON_ROOT="${RECON_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
ENVS_CONF="${RECON_ROOT}/config/envs.conf"

# policy <env> <key> [default]
policy() {
  local env="$1" key="$2" def="${3:-}"
  local val
  val=$(grep -E "^${env}\.${key}=" "$ENVS_CONF" 2>/dev/null | head -1 | cut -d= -f2-)
  if [ -z "$val" ]; then echo "$def"; else echo "$val"; fi
}

# is_true <value> -- ONLY the literal string "true" is true. Anything else is false.
is_true() { [ "$1" = "true" ]; }

die() { echo "" >&2; echo "REFUSED: $*" >&2; echo "" >&2; exit 3; }

# require_bool_gate <env> <policy_key> <check_fn> -- runs check_fn only if the policy
# demands the gate; a demanded-but-unmet gate is fatal.
require_gate() {
  local env="$1" key="$2"; shift 2
  is_true "$(policy "$env" "$key" true)" || return 0   # gate not required -> pass
  "$@"                                                   # gate required -> must pass
}

# ---- individual gates ---------------------------------------------------------

gate_known_env() {
  local env="$1"
  case "$env" in dev|staging|prod|sandbox|exp-sandbox|prod-preview) ;; *) die "unknown environment '$env' (expected dev|staging|prod|sandbox|exp-sandbox|prod-preview)";; esac
}

gate_enabled() {
  local env="$1"
  if ! is_true "$(policy "$env" enabled false)"; then
    local reason; reason="$(policy "$env" held_reason "reconstitution is not enabled for ${env}")"
    die "environment '${env}' is HELD.
  ${reason}
  Lifting this requires editing config/envs.conf: set ${env}.enabled=true, deliberately."
  fi
}

# The account guard: reconstitution destroys and rebuilds. Doing it against the WRONG AWS
# account is catastrophic (e.g. pointed at prod creds while asking for dev). Verify the
# caller's account matches the env's expected account. No cross-account, ever.
gate_account() {
  local env="$1"
  local expected; expected="$(policy "$env" aws_account "")"
  [ -n "$expected" ] || die "no expected AWS account configured for '${env}' (${env}.aws_account is blank).
  Fill it in config/envs.conf before reconstituting ${env} -- the account guard fails closed without it."
  if [ "${RECON_SKIP_ACCOUNT_CHECK:-0}" = "1" ]; then
    echo "  [guard] account check SKIPPED (RECON_SKIP_ACCOUNT_CHECK=1) -- plan/dry-run only" >&2
    return 0
  fi
  command -v aws >/dev/null || die "aws CLI not available -- cannot verify the target account."
  local actual; actual="$(aws sts get-caller-identity --query Account --output text 2>/dev/null || echo "")"
  [ -n "$actual" ] || die "could not read the caller's AWS account (aws sts get-caller-identity failed).
  Refusing to touch '${env}' without proving which account we are in."
  [ "$actual" = "$expected" ] || die "ACCOUNT MISMATCH: caller is in ${actual}, but '${env}' expects ${expected}.
  Refusing to reconstitute the wrong environment. Check your AWS profile/credentials."
  echo "  [guard] account OK: ${actual} == ${env} expected" >&2
}

gate_typed_confirm() {
  local env="$1"
  local phrase; phrase="$(policy "$env" typed_phrase "reconstitute ${env}")"
  if [ -n "${RECON_CONFIRM:-}" ]; then
    [ "$RECON_CONFIRM" = "$phrase" ] || die "typed confirmation did not match.
  Expected exactly: ${phrase}
  Got:              ${RECON_CONFIRM}"
  else
    [ -t 0 ] || die "typed confirmation required for '${env}' but no TTY. Pass RECON_CONFIRM=\"${phrase}\"."
    echo "" >&2
    echo "  This will TEAR DOWN and REBUILD the '${env}' environment. This is destructive." >&2
    printf "  Type exactly to confirm: %s\n  > " "$phrase" >&2
    local answer; read -r answer
    [ "$answer" = "$phrase" ] || die "confirmation phrase did not match -- aborting."
  fi
  echo "  [guard] typed confirmation OK" >&2
}

gate_reason() {
  local env="$1"
  [ -n "${RECON_REASON:-}" ] || die "a reason is required to reconstitute '${env}'. Pass RECON_REASON=\"...\" (ticket / incident / why)."
  echo "  [guard] reason: ${RECON_REASON}" >&2
}

# Refuse to destroy an env without a verified recent backup. The check is delegated to a
# per-env hook so it can assert whatever 'recoverable' means for that env (RDS snapshot,
# state backup, etc). Absent hook + demanded gate = fail closed.
gate_backup_verified() {
  local env="$1"
  if [ "${RECON_BACKUP_VERIFIED:-0}" = "1" ]; then
    echo "  [guard] backup verified (RECON_BACKUP_VERIFIED=1)" >&2; return 0
  fi
  local hook="${RECON_ROOT}/hooks/verify-backup-${env}.sh"
  [ -x "$hook" ] || die "backup verification required for '${env}' but not satisfied.
  Provide RECON_BACKUP_VERIFIED=1 (after you have checked), or an executable hook at
  hooks/verify-backup-${env}.sh that proves a recent recoverable backup exists.
  Refusing to destroy '${env}' with no proven way back."
  "$hook" || die "backup verification hook failed for '${env}' -- no proven recovery point. Aborting."
  echo "  [guard] backup verification hook passed" >&2
}

gate_approval_token() {
  local env="$1"
  [ -n "${RECON_APPROVAL_TOKEN:-}" ] || die "an approval token is required to reconstitute '${env}'.
  This is the second-person gate: someone with authority issues RECON_APPROVAL_TOKEN.
  Refusing a self-service teardown of '${env}'."
  echo "  [guard] approval token present" >&2
}

gate_understand_flag() {
  local env="$1"
  [ "${RECON_I_UNDERSTAND:-0}" = "1" ] || die "explicit acknowledgement required for '${env}'.
  Pass RECON_I_UNDERSTAND=1 to affirm you understand this DESTROYS the '${env}' environment.
  (Deliberately separate from the typed phrase so it cannot be muscle-memory.)"
  echo "  [guard] understand-flag set" >&2
}

# ---- the gauntlet -------------------------------------------------------------
# Ordered cheapest-first so a wrong env is rejected before we ever touch AWS. Only the
# gates a given env's policy demands actually fire; the rest are no-ops for that env.
run_guard_gauntlet() {
  local env="$1" mode="$2"   # mode: plan|apply
  echo "[guards] evaluating gauntlet for env='${env}' mode='${mode}'" >&2

  gate_known_env "$env"
  gate_enabled   "$env"

  # In plan/dry-run mode, do NOT require the destructive-intent gates -- planning is safe
  # and must stay low-friction so people actually preview. The account guard still runs
  # (a plan reads real state) but may be skipped for a pure offline dry-run.
  gate_account "$env"

  if [ "$mode" = "apply" ]; then
    require_gate "$env" require_understand_flag  gate_understand_flag  "$env"
    require_gate "$env" require_reason           gate_reason           "$env"
    require_gate "$env" require_backup_verified  gate_backup_verified  "$env"
    require_gate "$env" require_approval_token   gate_approval_token   "$env"
    require_gate "$env" require_typed_confirm    gate_typed_confirm    "$env"
  else
    echo "  [guards] plan mode -- destructive-intent gates deferred until --apply" >&2
  fi

  echo "[guards] all required gates satisfied for '${env}'" >&2
}
