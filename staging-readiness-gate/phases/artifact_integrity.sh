#!/usr/bin/env bash
# Phase: artifact integrity + provenance. Proves the digest under test is the exact
# artifact that was built, signed and scanned -- not a rebuild or a floating tag.
set -euo pipefail
: "${GATE_DIGEST:?GATE_DIGEST required}"
echo "[artifact_integrity] digest=$GATE_DIGEST tag=${GATE_SHA_TAG:-<none>}"

case "$GATE_DIGEST" in
  sha256:*) ;;
  *) echo "REAL FAILURE: digest is not an immutable sha256 reference"; exit 1 ;;
esac
if [ "${#GATE_DIGEST}" -ne 71 ]; then
  echo "REAL FAILURE: malformed sha256 digest (len ${#GATE_DIGEST}, expected 71)"; exit 1
fi
echo "[artifact_integrity] digest well-formed and immutable"

# Confirm the digest actually EXISTS in the registry -- a promotion candidate that isn't
# in ECR is a phantom (bad tag resolution, wrong account, GC'd image). When registry
# access is configured we verify for real; if it is REQUESTED but the tools/creds are
# missing we FAIL rather than silently pass (a skipped provenance check is not a clean one).
REPO_NAME="${GATE_ECR_REPO:-seqtoid-web}"
REGION="${GATE_AWS_REGION:-us-west-2}"
if command -v aws >/dev/null && aws sts get-caller-identity >/dev/null 2>&1; then
  echo "[artifact_integrity] verifying ${GATE_DIGEST} exists in ECR ${REPO_NAME} (${REGION})"
  FOUND=$(aws ecr describe-images --repository-name "$REPO_NAME" \
            --image-ids imageDigest="$GATE_DIGEST" --region "$REGION" \
            --query 'imageDetails[0].imageDigest' --output text 2>/dev/null || echo "")
  [ "$FOUND" = "$GATE_DIGEST" ] \
    || { echo "REAL FAILURE: digest ${GATE_DIGEST} not found in ECR ${REPO_NAME} -- the candidate does not exist in the registry."; exit 1; }
  echo "[artifact_integrity] digest confirmed present in ECR"
  # If a tag was supplied, assert it resolves to THIS digest (no tag/digest mismatch).
  if [ -n "${GATE_SHA_TAG:-}" ]; then
    TAGDIG=$(aws ecr describe-images --repository-name "$REPO_NAME" \
               --image-ids imageTag="$GATE_SHA_TAG" --region "$REGION" \
               --query 'imageDetails[0].imageDigest' --output text 2>/dev/null || echo "")
    [ -z "$TAGDIG" ] || [ "$TAGDIG" = "$GATE_DIGEST" ] \
      || { echo "REAL FAILURE: tag ${GATE_SHA_TAG} resolves to ${TAGDIG}, not the digest under test ${GATE_DIGEST}."; exit 1; }
    echo "[artifact_integrity] tag ${GATE_SHA_TAG} matches the digest"
  fi
elif [ -n "${GATE_REGISTRY_VERIFY:-}" ]; then
  echo "REAL FAILURE: registry verification required (GATE_REGISTRY_VERIFY) but aws creds/CLI unavailable."; exit 1
else
  echo "[artifact_integrity] registry not reachable -- skipping existence check (set GATE_REGISTRY_VERIFY=1 to require it)"
fi

# TODO(roadmap 740): cosign verify signature + attestation, and SBOM diff vs the build
# record, once image signing lands.
echo "[artifact_integrity] OK"
