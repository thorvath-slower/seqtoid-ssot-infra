#!/usr/bin/env bash
# lib/ci-env.sh -- resolve ONE env's config from envs.conf for the CI tf-apply workflow.
#
# Emits shell `KEY=VALUE` lines on stdout (RECON_* consumed by lib/stack-vars.sh + CI_* helpers the
# workflow needs). The workflow appends them to $GITHUB_ENV. SSOT via policy() so CI and the reconstitute
# stages read the exact same config -- no second copy of the per-env values.
set -euo pipefail
ENV="${1:?usage: ci-env.sh <env>}"
HERE="$(cd "$(dirname "$0")" && pwd)"
export ENVS_CONF="${ENVS_CONF:-${HERE}/../config/envs.conf}"
. "${HERE}/policy.sh"

# Fail closed: an env must be explicitly enabled AND have a backend before CI may touch it.
[ "$(policy "$ENV" enabled false)" = "true" ] || { echo "ci-env: env '${ENV}' is not enabled=true in envs.conf" >&2; exit 1; }
BACKEND="$(policy "$ENV" backend_hcl "")"
[ -n "$BACKEND" ] || { echo "ci-env: env '${ENV}' has no backend_hcl in envs.conf (not wired for CI apply)" >&2; exit 1; }
ACCOUNT="$(policy "$ENV" aws_account "")"
[ -n "$ACCOUNT" ] || { echo "ci-env: env '${ENV}' has no aws_account in envs.conf" >&2; exit 1; }

echo "RECON_ENV=${ENV}"
echo "RECON_NAME_PREFIX=$(policy "$ENV" name_prefix "")"
echo "RECON_DEPLOYMENT_ENVIRONMENT=$(policy "$ENV" deployment_environment "")"
# Swipe MAIN batch queue ceiling by size_profile (MUST mirror reconstitute.sh so the CI tf-apply of the
# workflows stack passes the SAME spot/on_demand max_vcpus stack-vars.sh expects -- otherwise a CI apply
# reverts a prod env's main queue to the stack's 64 default and re-serializes host filtering). prod-shaped
# -> a real ceiling; lean/default -> nothing emitted -> stack-vars passes nothing -> the 64 default.
if [ "$(policy "$ENV" size_profile lean)" = "prod" ]; then
  echo "RECON_SPOT_MAX_VCPUS=4096"
  echo "RECON_ON_DEMAND_MAX_VCPUS=1024"
fi
echo "RECON_VPC_CIDR=$(policy "$ENV" vpc_cidr "")"
echo "RECON_SINGLE_NAT=$(policy "$ENV" single_nat false)"
echo "RECON_CREATE_GITHUB_OIDC=$(policy "$ENV" create_github_oidc true)"
# Aurora instance count (data stack). Emitted so a data-stack apply via the CI tf-apply channel matches the
# local reconstitute path -- staging=2 (Multi-AZ failover, SMP-1465), blank elsewhere -> data stack default (1).
echo "RECON_DB_INSTANCE_COUNT=$(policy "$ENV" db_instance_count "")"
echo "CI_AWS_ACCOUNT=${ACCOUNT}"
echo "CI_REGION=$(policy "$ENV" region us-west-2)"
echo "CI_BACKEND_HCL=${BACKEND}"
echo "CI_NAME_PREFIX=$(policy "$ENV" name_prefix "")"
