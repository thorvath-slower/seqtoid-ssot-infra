#!/usr/bin/env bash
# Stage: provision. Rebuild the stacks in FORWARD dependency order (foundation before
# consumers). Sizing/resilience come from the env (single_nat etc.) so dev != prod
# without any code fork -- env parity by parameter, not by copy.
set -euo pipefail
echo "[provision] env=${RECON_ENV} single_nat=${RECON_SINGLE_NAT} mode=${RECON_MODE}"

# foundation (network / EKS / KMS / ECR / IAM), then data (Aurora + Redis), then app (the
# seqtoid-web IRSA role + samples bucket + Chamber/SSM config), then addons (platform addons via
# eks-blueprints-addons installed onto the foundation's cluster). app is pure AWS (no helm), so it
# runs before addons; the app WORKLOADS are deployed later by the bootstrap stage (Argo). The
# consumers/seqtoid-web stub stays OUT (a remote-state stub that creates nothing + has unwired vars).
STACKS_FORWARD="state-foundation/foundation state-foundation/data state-foundation/app state-foundation/workflows state-foundation/addons"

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
    # Pass each stack ONLY the vars it declares (terraform errors on an undeclared -var). environment
    # is common; foundation owns single_nat/vpc_cidr/create_github_oidc; foundation+addons take name_prefix.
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
