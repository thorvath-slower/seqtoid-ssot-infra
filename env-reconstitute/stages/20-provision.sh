#!/usr/bin/env bash
# Stage: provision. Rebuild the stacks in FORWARD dependency order (foundation before
# consumers). Sizing/resilience come from the env (single_nat etc.) so dev != prod
# without any code fork -- env parity by parameter, not by copy.
set -euo pipefail
echo "[provision] env=${RECON_ENV} single_nat=${RECON_SINGLE_NAT} mode=${RECON_MODE}"

# Foundation only for now. consumers/seqtoid-web is a remote-state-reader STUB that creates nothing
# and has its own required vars (state_bucket) + no `environment` var, so it is not part of the
# working one-button yet. Re-add it here once it holds real app-consumer infra AND its var wiring
# (state_bucket, etc.) is plumbed through provision. The app layer otherwise lives in web-infra.
STACKS_FORWARD="state-foundation/foundation"

for stack in $STACKS_FORWARD; do
  dir="${RECON_INFRA_DIR}/${stack}"
  [ -d "$dir" ] || { echo "[provision] ${stack}: no such stack dir -- skipping"; continue; }
  echo "[provision] ${stack}"
  ( cd "$dir"
    # Array, not a flat string: RECON_BACKEND_HCL is an absolute path that can contain a space
    # (e.g. ".../CSID - Refactor/..."), and an unquoted `$INIT_ARGS` would word-split it.
    INIT_ARGS=(-input=false -reconfigure)
    [ -n "${RECON_BACKEND_HCL:-}" ] && INIT_ARGS+=(-backend-config="${RECON_BACKEND_HCL}")
    if ! terraform init "${INIT_ARGS[@]}" >/tmp/recon_tf_init.log 2>&1; then
      echo "REAL FAILURE: init ${stack} (backend=${RECON_BACKEND_HCL:-stack-default})"
      tail -25 /tmp/recon_tf_init.log | sed 's/^/  | /'
      exit 1
    fi
    terraform workspace select "${RECON_ENV}" 2>/dev/null || terraform workspace new "${RECON_ENV}" 2>/dev/null || true
    ARGS="-input=false -var=environment=${RECON_ENV}"
    # single_nat_gateway + vpc_cidr + name_prefix are FOUNDATION vars (it owns the VPC + names the
    # resources); pass them only to that stack so other stacks don't warn on undeclared vars.
    if [ "$stack" = "state-foundation/foundation" ]; then
      ARGS="${ARGS} -var=single_nat_gateway=${RECON_SINGLE_NAT}"
      ARGS="${ARGS} -var=create_github_oidc_provider=${RECON_CREATE_GITHUB_OIDC:-true}"
      [ -n "${RECON_VPC_CIDR:-}" ]    && ARGS="${ARGS} -var=vpc_cidr=${RECON_VPC_CIDR}"
      [ -n "${RECON_NAME_PREFIX:-}" ] && ARGS="${ARGS} -var=name_prefix=${RECON_NAME_PREFIX}"
    fi
    if [ "${RECON_MODE}" = "apply" ]; then
      if [ "${RECON_APPLY_VIA_CI:-0}" = "1" ]; then
        echo "[provision] dispatching apply for ${stack} to CI (Rosetta wall)"
        "${RECON_ROOT}/lib/ci-apply.sh" "${stack}" "${RECON_ENV}" || { echo "REAL FAILURE: CI apply ${stack}"; exit 1; }
      else
        terraform apply -auto-approve $ARGS || { echo "REAL FAILURE: apply ${stack}"; exit 1; }
      fi
    else
      terraform plan $ARGS | tail -6 || { echo "REAL FAILURE: plan ${stack}"; exit 1; }
    fi
  ) || exit 1
done
echo "[provision] OK (${RECON_MODE})"
