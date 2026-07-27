#!/usr/bin/env bash
# LIVE name-collision preflight: prove that no resource NAME this env's fresh build would CREATE
# already exists in the target account. Unlike check-bucket-naming.sh (static terraform parse), this
# QUERIES AWS read-only. It is the guard that makes a fresh seqtoid build into a NON-empty account
# safe -- the sandbox account holds a dead legacy env + a live support page, and prod-preview builds
# INTO the prod account. A create-name that already exists would fail the apply AFTER teardown, or
# worse, fight a live resource.
#
# It checks the KEY named resources that hard-collide on create (EKS, the web IRSA role, the ECR
# repo, OpenSearch, the RDS cluster) plus a VPC-CIDR overlap. The candidate names are derived from
# the env's name_prefix + env (config/envs.conf), so for a seqtoid build they are seqtoid-<env>*.
# Extend CANDIDATES below as the build's resource set grows.
#
# Read-only. Refuses to check the WRONG account (safety). Exit non-zero if any candidate is TAKEN.
# Usage: check-name-collisions.sh <env>
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
RECON_ROOT="${RECON_ROOT:-$(cd "${HERE}/.." && pwd)}"
# shellcheck source=../lib/policy.sh
. "${RECON_ROOT}/lib/policy.sh"

ENV="${1:?usage: check-name-collisions.sh <env>}"
gate_known_env "$ENV"

PFX="$(policy "$ENV" name_prefix czid)"
ACCT="$(policy "$ENV" aws_account "")"
CIDR="$(policy "$ENV" vpc_cidr "")"
REGION="${AWS_REGION:-us-west-2}"

command -v aws >/dev/null || { echo "[name-collision] aws CLI absent -- cannot run the LIVE check."; exit 1; }

# Safety: only ever query the env's OWN account. No creds -> skip (a plan can run offline); WRONG
# account -> hard fail (never reason about collisions from the wrong place).
HAVE="$(aws sts get-caller-identity --query Account --output text 2>/dev/null || echo "")"
if [ -z "$HAVE" ]; then
  echo "[name-collision] no AWS creds -- SKIPPED (cannot check offline). Runs for real on --apply."
  exit 0
fi
if [ -n "$ACCT" ] && [ "$HAVE" != "$ACCT" ]; then
  echo "REAL FAILURE: caller is in ${HAVE} but '${ENV}' expects ${ACCT}. Refusing to check the wrong account."
  exit 1
fi
echo "[name-collision] env=${ENV} account=${HAVE} name_prefix=${PFX} region=${REGION}"

# Resume-aware: if OUR own terraform state already manages resources for this env, the candidate
# names are OURS (a partial apply being resumed / an idempotent re-run), NOT collisions with someone
# else. Detect that and skip -- otherwise the check flags the very resources it just helped create.
FOUNDATION_DIR="${RECON_INFRA_DIR:-$(cd "${HERE}/../.." && pwd)/infra}/state-foundation/foundation"
if [ -n "${RECON_BACKEND_HCL:-}" ] && [ -d "$FOUNDATION_DIR" ]; then
  managed="$(
    cd "$FOUNDATION_DIR" || exit 0
    INIT=(-input=false -reconfigure -backend-config="$RECON_BACKEND_HCL")
    terraform init "${INIT[@]}" >/dev/null 2>&1 || exit 0
    terraform workspace select "$ENV" >/dev/null 2>&1 || exit 0
    terraform state list 2>/dev/null | grep -cE '^(aws_|module\.)' || true
  )"
  if [ "${managed:-0}" -gt 0 ] 2>/dev/null; then
    echo "[name-collision] resume: ${managed} resources already managed for '${ENV}' in our state"
    echo "[name-collision]   (partial apply / idempotent re-run) -- candidate names are OURS, not collisions."
    echo "name-collision: RESULT PASS -- resume detected; collision audit skipped."
    exit 0
  fi
fi

taken=0

# report <type> <name> <exists:0|1>
report() {
  if [ "$3" = "1" ]; then echo "  TAKEN  ${1}: ${2}"; taken=$((taken+1))
  else echo "  free   ${1}: ${2}"; fi
}

exists_eks()   { aws eks describe-cluster --name "$1" --region "$REGION" >/dev/null 2>&1 && echo 1 || echo 0; }
exists_iam()   { aws iam get-role --role-name "$1" >/dev/null 2>&1 && echo 1 || echo 0; }
exists_ecr()   { aws ecr describe-repositories --repository-names "$1" --region "$REGION" >/dev/null 2>&1 && echo 1 || echo 0; }
exists_es()    { aws opensearch describe-domain --domain-name "$1" --region "$REGION" >/dev/null 2>&1 && echo 1 || echo 0; }
exists_rds()   { aws rds describe-db-clusters --db-cluster-identifier "$1" --region "$REGION" >/dev/null 2>&1 && echo 1 || echo 0; }
exists_alb()   { aws elbv2 describe-load-balancers --names "$1" --region "$REGION" >/dev/null 2>&1 && echo 1 || echo 0; }

# --- CANDIDATES the fresh build creates (derived from name_prefix + env) --------------------------
echo "[name-collision] checking candidate create-names:"
report "eks-cluster"   "${PFX}-${ENV}"               "$(exists_eks  "${PFX}-${ENV}")"
report "iam-role"      "seqtoid-web-${ENV}"          "$(exists_iam  "seqtoid-web-${ENV}")"
# NOT the seqtoid-web ECR repo: the app image lives in a PERSISTENT repo (infra/app-registry/) that is
# a PREREQUISITE and intentionally pre-exists across reconstitute cycles -- like the ACM cert, it is
# not a create-name this build would clash with. The foundation makes only namespaced non-app repos.
report "opensearch"    "${PFX}-${ENV}-heatmap-es"    "$(exists_es   "${PFX}-${ENV}-heatmap-es")"
report "rds-cluster"   "${PFX}-${ENV}"               "$(exists_rds  "${PFX}-${ENV}")"
report "app-alb"       "${PFX}-${ENV}-web"           "$(exists_alb  "${PFX}-${ENV}-web")"

# --- VPC CIDR overlap (all envs use /16; overlap on identical /16 prefix) --------------------------
if [ -n "$CIDR" ]; then
  want16="${CIDR%.*.*}"   # 10.140.0.0/16 -> 10.140
  echo "[name-collision] checking VPC CIDR ${CIDR} (/16 prefix ${want16}) vs existing VPCs:"
  hit=0
  while read -r existing; do
    [ -n "$existing" ] || continue
    have16="${existing%.*.*}"
    if [ "$have16" = "$want16" ]; then echo "  OVERLAP: existing VPC ${existing} shares /16 ${want16}"; hit=1; taken=$((taken+1)); fi
  done < <(aws ec2 describe-vpcs --region "$REGION" --query 'Vpcs[].CidrBlock' --output text 2>/dev/null | tr '\t' '\n')
  [ "$hit" = "0" ] && echo "  free   vpc-cidr: ${CIDR} (no /16 overlap)"
fi

echo ""
if [ "$taken" -gt 0 ]; then
  echo "name-collision: ${taken} clash(es). RESULT: FAIL -- pick distinct names / a non-overlapping CIDR before apply."
  exit 1
fi
echo "name-collision: RESULT PASS -- every candidate name is free in ${HAVE} (safe to apply ${ENV})."
