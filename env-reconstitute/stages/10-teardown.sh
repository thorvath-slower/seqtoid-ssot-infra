#!/usr/bin/env bash
# Stage: teardown. Destroy the env's stacks in REVERSE dependency order (consumers before
# foundation) so nothing is orphaned. Plan-only unless --apply.
set -euo pipefail
echo "[teardown] env=${RECON_ENV} mode=${RECON_MODE}"

# Consumers depend on the foundation, so they come down first.
# Reverse of provision (foundation -> data -> app -> addons): addons first, then app, data, foundation.
STACKS_REVERSE="state-foundation/workflows state-foundation/addons state-foundation/app state-foundation/data state-foundation/foundation"

for stack in $STACKS_REVERSE; do
  dir="${RECON_INFRA_DIR}/${stack}"
  [ -d "$dir" ] || { echo "[teardown] ${stack}: no such stack dir -- skipping"; continue; }
  echo "[teardown] ${stack}"
  ( cd "$dir"
    # Array, not a flat string: the backend path may contain a space; unquoted word-splitting breaks init.
    INIT_ARGS=(-input=false -reconfigure)
    [ -n "${RECON_BACKEND_HCL:-}" ] && INIT_ARGS+=(-backend-config="${RECON_BACKEND_HCL}")
    if ! terraform init "${INIT_ARGS[@]}" >/tmp/recon_tf_init.log 2>&1; then
      echo "REAL FAILURE: init ${stack} (backend=${RECON_BACKEND_HCL:-stack-default})"
      tail -25 /tmp/recon_tf_init.log | sed 's/^/  | /'
      exit 1
    fi
    terraform workspace select "${RECON_ENV}" 2>/dev/null || terraform workspace new "${RECON_ENV}" 2>/dev/null || true
    # Destroy must be computed with the SAME vars as the apply, or terraform mis-plans -- e.g.
    # create_github_oidc_provider=false keeps the account-global OIDC a DATA source (never destroyed);
    # a wrong name_prefix/vpc_cidr would target the wrong names. Mirrors provision's foundation block.
    ARGS="-input=false -var=environment=${RECON_ENV}"
    case "$stack" in
      state-foundation/foundation)
        ARGS="${ARGS} -var=single_nat_gateway=${RECON_SINGLE_NAT} -var=create_github_oidc_provider=${RECON_CREATE_GITHUB_OIDC:-true}"
        [ -n "${RECON_VPC_CIDR:-}" ]    && ARGS="${ARGS} -var=vpc_cidr=${RECON_VPC_CIDR}"
        [ -n "${RECON_NAME_PREFIX:-}" ] && ARGS="${ARGS} -var=name_prefix=${RECON_NAME_PREFIX}"
        ;;
      state-foundation/addons | state-foundation/data | state-foundation/app | state-foundation/workflows)
        [ -n "${RECON_NAME_PREFIX:-}" ] && ARGS="${ARGS} -var=name_prefix=${RECON_NAME_PREFIX}"
        ;;
    esac
    if [ "${RECON_MODE}" = "apply" ]; then
      terraform destroy -auto-approve $ARGS \
        || { echo "REAL FAILURE: destroy ${stack}"; exit 1; }
    else
      terraform plan -destroy $ARGS | tail -8 \
        || { echo "REAL FAILURE: destroy-plan ${stack}"; exit 1; }
    fi
  ) || exit 1
done
echo "[teardown] OK (${RECON_MODE})"
