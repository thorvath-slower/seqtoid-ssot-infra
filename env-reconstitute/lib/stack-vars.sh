#!/usr/bin/env bash
# lib/stack-vars.sh -- SSOT for the terraform -var flags each stack takes.
#
# Sourced by BOTH the reconstitute provision/teardown stages AND the CI tf-apply workflow, so the two
# never drift. `stack_tf_vars <stack>` echoes the -var args for exactly one stack, reading the same RECON_*
# environment the reconstitute config resolves (RECON_ENV, RECON_NAME_PREFIX, RECON_VPC_CIDR,
# RECON_SINGLE_NAT, RECON_CREATE_GITHUB_OIDC, RECON_DB_SNAPSHOT, RECON_DEPLOYMENT_ENVIRONMENT,
# RECON_SPOT_MAX_VCPUS, RECON_ON_DEMAND_MAX_VCPUS).
#
# terraform errors on an UNDECLARED -var, so each stack must receive ONLY the vars it declares. The output
# is intentionally word-split by the caller (a flat string of `-var=k=v` flags), so values must not contain
# spaces -- they are resource-name fragments, CIDRs, and booleans, none of which do.
stack_tf_vars() {
  local stack="$1"
  local args="-var=environment=${RECON_ENV}"
  case "$stack" in
    state-foundation/foundation)
      args="${args} -var=single_nat_gateway=${RECON_SINGLE_NAT} -var=create_github_oidc_provider=${RECON_CREATE_GITHUB_OIDC:-true}"
      [ -n "${RECON_VPC_CIDR:-}" ]    && args="${args} -var=vpc_cidr=${RECON_VPC_CIDR}"
      [ -n "${RECON_NAME_PREFIX:-}" ] && args="${args} -var=name_prefix=${RECON_NAME_PREFIX}"
      # Foundation reads deployment_environment ONLY to scope the gha-tf-apply role's IAM to this env's
      # isolated swipe namespace (idseq-swipe-<DE>-*). Blank -> the stack falls back to environment.
      [ -n "${RECON_DEPLOYMENT_ENVIRONMENT:-}" ] && args="${args} -var=deployment_environment=${RECON_DEPLOYMENT_ENVIRONMENT}"
      # Compute scale-to-zero node sizing (prod-preview only). Blank -> the foundation's min2/max6/desired4
      # default, unchanged for dev/staging/sandbox/prod. Each guarded so lean envs never pass them.
      [ -n "${RECON_EKS_NODE_MIN_SIZE:-}" ]     && args="${args} -var=eks_node_min_size=${RECON_EKS_NODE_MIN_SIZE}"
      [ -n "${RECON_EKS_NODE_MAX_SIZE:-}" ]     && args="${args} -var=eks_node_max_size=${RECON_EKS_NODE_MAX_SIZE}"
      [ -n "${RECON_EKS_NODE_DESIRED_SIZE:-}" ] && args="${args} -var=eks_node_desired_size=${RECON_EKS_NODE_DESIRED_SIZE}"
      ;;
    state-foundation/data)
      [ -n "${RECON_NAME_PREFIX:-}" ] && args="${args} -var=name_prefix=${RECON_NAME_PREFIX}"
      # data does NOT own the OpenSearch heatmap domain (the `search` stack does); it must not try to
      # recreate a second domain of the same name. Reconstitute always pairs data+search.
      args="${args} -var=manage_opensearch=false"
      # Optional: restore Aurora FROM a data-carrying snapshot instead of an empty cluster + re-import.
      [ -n "${RECON_DB_SNAPSHOT:-}" ] && args="${args} -var=db_snapshot_identifier=${RECON_DB_SNAPSHOT}"
      # Aurora instance count. staging sets 2 (writer + reader across AZs = Multi-AZ failover, SMP-1465);
      # blank for other envs -> not passed -> the stack default (1). Independent of ha_profile: staging
      # gets the reader on PROVISIONED instances without switching to Serverless v2 + RDS Proxy.
      [ -n "${RECON_DB_INSTANCE_COUNT:-}" ] && args="${args} -var=db_instance_count=${RECON_DB_INSTANCE_COUNT}"
      # HA/autoscaling profile (prod-preview only): turns on Aurora Serverless v2 + multi-AZ Aurora/Redis
      # failover. Blank (dev/staging/sandbox/prod) -> not passed -> the stack's lean defaults, unchanged.
      [ -n "${RECON_HA_PROFILE:-}" ] && args="${args} -var=ha_profile=${RECON_HA_PROFILE}"
      ;;
    state-foundation/search)
      [ -n "${RECON_NAME_PREFIX:-}" ] && args="${args} -var=name_prefix=${RECON_NAME_PREFIX}"
      # HA/autoscaling profile (prod-preview only): zone-aware multi-AZ OpenSearch + dedicated masters.
      # Blank (dev/staging/sandbox/prod) -> not passed -> the stack's lean single-node default, unchanged.
      [ -n "${RECON_HA_PROFILE:-}" ] && args="${args} -var=ha_profile=${RECON_HA_PROFILE}"
      ;;
    state-foundation/addons)
      [ -n "${RECON_NAME_PREFIX:-}" ] && args="${args} -var=name_prefix=${RECON_NAME_PREFIX}"
      # Karpenter (prod-preview only). Blank (other envs) -> not passed -> the stack default (false), unchanged.
      [ -n "${RECON_ENABLE_KARPENTER:-}" ] && args="${args} -var=enable_karpenter=${RECON_ENABLE_KARPENTER}"
      ;;
    state-foundation/app)
      [ -n "${RECON_NAME_PREFIX:-}" ] && args="${args} -var=name_prefix=${RECON_NAME_PREFIX}"
      # Samples-bucket CORS origin = the env's own host (scoped like dev). A single scheme+host token (no
      # spaces/brackets) so it is safe through the intentional word-split. Blank -> the stack default "*".
      [ -n "${RECON_CORS_ALLOWED_ORIGIN:-}" ] && args="${args} -var=cors_allowed_origin=${RECON_CORS_ALLOWED_ORIGIN}"
      ;;
    state-foundation/workflows)
      [ -n "${RECON_NAME_PREFIX:-}" ] && args="${args} -var=name_prefix=${RECON_NAME_PREFIX}"
      # deployment_environment isolates the swipe app_name + aligner queues from a live legacy
      # idseq-swipe-<env> sharing the account (blank -> the stack falls back to environment).
      [ -n "${RECON_DEPLOYMENT_ENVIRONMENT:-}" ] && args="${args} -var=deployment_environment=${RECON_DEPLOYMENT_ENVIRONMENT}"
      # Swipe MAIN queue ceiling by size_profile (reconstitute derives these; prod-shaped only). Blank on
      # a lean env -> not passed -> the stack's 64 default. Without this a prod env serializes host-filter.
      [ -n "${RECON_SPOT_MAX_VCPUS:-}" ]      && args="${args} -var=spot_max_vcpus=${RECON_SPOT_MAX_VCPUS}"
      [ -n "${RECON_ON_DEMAND_MAX_VCPUS:-}" ] && args="${args} -var=on_demand_max_vcpus=${RECON_ON_DEMAND_MAX_VCPUS}"
      ;;
  esac
  echo "$args"
}
