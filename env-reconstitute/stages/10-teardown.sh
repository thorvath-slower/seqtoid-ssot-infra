#!/usr/bin/env bash
# Stage: teardown. Destroy the env's stacks in REVERSE dependency order (consumers before
# foundation) so nothing is orphaned. Plan-only unless --apply.
set -euo pipefail
. "${RECON_ROOT}/lib/tiers.sh"
# Demo presentation layer (no-op unless RECON_DEMO=1) -- wraps the long terraform destroy with a heartbeat.
. "${RECON_ROOT}/lib/demo.sh"
echo "[teardown] env=${RECON_ENV} mode=${RECON_MODE} tier=${RECON_MODE_TIER:-full}"

# Consumers depend on the foundation, so they come down first.
# Reverse of provision (foundation -> data -> app -> addons): addons first, then app, data, foundation.
# search (OpenSearch) comes down after data and before foundation (it lives in the foundation VPC). In the
# full/mode-A path it IS destroyed here; the fast/mode-B tier filter (separate lever) will skip
# search+foundation to keep the persistent domain + its index up across an ephemeral re-spin.
STACKS_REVERSE="state-foundation/workflows state-foundation/addons state-foundation/app state-foundation/data state-foundation/search state-foundation/foundation"

# The AWS Load Balancer Controller creates ALBs + security groups OUTSIDE terraform (in response to the
# app's k8s Ingress). Once addons (the LBC) is destroyed they are ORPHANED, and their ENIs + SGs block
# the foundation VPC/IGW destroy (DependencyViolation -- a ~20 min hang, then failure requiring manual
# deletion). Sweep them from the env VPC right before the foundation destroy. Scoped to k8s-* resources
# so it NEVER touches terraform-managed ones; idempotent (no-op when there is nothing to clean).
cleanup_lbc_orphans() {
  command -v aws >/dev/null || return 0
  local name="${RECON_NAME_PREFIX:-czid}-${RECON_ENV}" region="${RECON_REGION:-us-west-2}" vpc
  vpc="$(aws ec2 describe-vpcs --filters "Name=tag:Name,Values=${name}-vpc" --region "$region" --query 'Vpcs[0].VpcId' --output text 2>/dev/null)"
  [ -n "$vpc" ] && [ "$vpc" != "None" ] || { echo "[teardown] LBC-sweep: no ${name}-vpc -- nothing to clean"; return 0; }
  echo "[teardown] LBC-sweep: clearing LBC-created ALBs/SGs in ${vpc} before the foundation destroy"
  local lb i enis pass sg
  # 1. delete k8s-* ALBs (LBC-created; the foundation creates none)
  for lb in $(aws elbv2 describe-load-balancers --region "$region" --query "LoadBalancers[?VpcId=='${vpc}' && starts_with(LoadBalancerName,'k8s-')].LoadBalancerArn" --output text 2>/dev/null); do
    echo "[teardown]   deleting orphaned ALB ${lb##*/}"
    aws elbv2 delete-load-balancer --load-balancer-arn "$lb" --region "$region" 2>/dev/null || true
  done
  # 2. wait (up to ~2 min) for the ELB ENIs to release so the SGs + VPC can be deleted
  for i in $(seq 1 12); do
    enis="$(aws ec2 describe-network-interfaces --filters "Name=vpc-id,Values=${vpc}" "Name=description,Values=ELB *" --region "$region" --query 'length(NetworkInterfaces)' --output text 2>/dev/null)"
    [ "${enis:-0}" = "0" ] && break
    sleep 10
  done
  # 3. delete k8s-* LBC security groups (two passes: they cross-reference each other)
  for pass in 1 2; do
    for sg in $(aws ec2 describe-security-groups --filters "Name=vpc-id,Values=${vpc}" --region "$region" --query "SecurityGroups[?starts_with(GroupName,'k8s-')].GroupId" --output text 2>/dev/null); do
      aws ec2 delete-security-group --group-id "$sg" --region "$region" 2>/dev/null && echo "[teardown]   deleted orphaned SG ${sg}" || true
    done
  done
}

for stack in $STACKS_REVERSE; do
  # Fast/mode-B: keep the persistent tier (foundation, search) UP -- the long poles + the persistent
  # OpenSearch index stay live across the ephemeral re-spin. Destroy them only on demand
  # (RECON_PERSIST_TEARDOWN=1) for a true full cleanup.
  if recon_skip_teardown "$stack"; then
    echo "[teardown] ${stack}: persistent tier kept up (mode=fast); set RECON_PERSIST_TEARDOWN=1 to destroy"
    continue
  fi
  dir="${RECON_INFRA_DIR}/${stack}"
  [ -d "$dir" ] || { echo "[teardown] ${stack}: no such stack dir -- skipping"; continue; }
  echo "[teardown] ${stack}"
  # Before destroying the foundation (which owns the VPC), clear the LBC's out-of-band ALBs/SGs that
  # would otherwise block the VPC/IGW destroy.
  if [ "$stack" = "state-foundation/foundation" ] && [ "${RECON_MODE}" = "apply" ]; then
    cleanup_lbc_orphans
  fi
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
      state-foundation/data)
        [ -n "${RECON_NAME_PREFIX:-}" ] && ARGS="${ARGS} -var=name_prefix=${RECON_NAME_PREFIX}"
        # Same var as the apply: data does not own OpenSearch (search does), so its destroy plan must not
        # reference the domain. Mismatched vars mis-plan a destroy.
        ARGS="${ARGS} -var=manage_opensearch=false"
        ;;
      state-foundation/search | state-foundation/addons | state-foundation/app)
        [ -n "${RECON_NAME_PREFIX:-}" ] && ARGS="${ARGS} -var=name_prefix=${RECON_NAME_PREFIX}"
        ;;
      state-foundation/workflows)
        [ -n "${RECON_NAME_PREFIX:-}" ] && ARGS="${ARGS} -var=name_prefix=${RECON_NAME_PREFIX}"
        # Must match the apply: deployment_environment names the swipe app + aligner queues, so the destroy
        # plan must reference the same names (a mismatched var mis-plans the destroy). Blank -> environment.
        [ -n "${RECON_DEPLOYMENT_ENVIRONMENT:-}" ] && ARGS="${ARGS} -var=deployment_environment=${RECON_DEPLOYMENT_ENVIRONMENT}"
        ;;
    esac
    if [ "${RECON_MODE}" = "apply" ]; then
      # Heartbeat in demo mode (streams to a per-stack log + elapsed/resource-count); raw otherwise.
      run_with_heartbeat "destroy ${stack##*/}" "/tmp/recon_tf_destroy_${stack##*/}.log" \
        -- terraform destroy -auto-approve $ARGS \
        || { echo "REAL FAILURE: destroy ${stack}"; exit 1; }
    else
      terraform plan -destroy $ARGS | tail -8 \
        || { echo "REAL FAILURE: destroy-plan ${stack}"; exit 1; }
    fi
  ) || exit 1
done
echo "[teardown] OK (${RECON_MODE})"
