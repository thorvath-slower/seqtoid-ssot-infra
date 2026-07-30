#!/usr/bin/env bash
# Overlay our idseq_utils source fix onto an UPSTREAM workflow image and push it to an env's ECR.
#
# Why this exists: short-read-mngs v8.3.x images (and their WDLs) are consumed as UPSTREAM CZI binary
# artifacts -- our fork's source lineage stops at short-read-mngs-v8.3.11, so there is no fork source to
# rebuild "v8.3.15" from scratch. The only fork-owned change we need in that image is the idseq_utils
# aligner-bucket fix (read WDL_WORKFLOW_BUCKET instead of the hardcoded upstream bucket; seqtoid-workflows
# PR #54). This script bakes ONLY that one committed file onto the proven upstream image as a single overlay
# layer -- deterministic and reproducible from committed source, so a reconstituted env does not need the
# one-off hand-patch. Remove this once our fork absorbs a short-read-mngs release that carries the fix natively.
#
# Prereq: the base <workflow>:<version> image must already be present in the env ECR (mirrored from upstream).
# Env overrides: AWS_PROFILE(idseq-support) AWS_REGION(us-west-2) ACCOUNT(<caller account>) WF_REPO(../../../seqtoid-workflows)
# Usage: patch-workflow-image.sh <workflow> <version>   e.g. patch-workflow-image.sh short-read-mngs v8.3.15
set -euo pipefail

WORKFLOW="${1:?usage: patch-workflow-image.sh <workflow> <version>}"
VERSION="${2:?usage: patch-workflow-image.sh <workflow> <version>}"
TOOLS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WF_REPO="${WF_REPO:-$(cd "${TOOLS_DIR}/../../.." && pwd)/seqtoid-workflows}"
export AWS_PROFILE="${AWS_PROFILE:-idseq-support}"
export AWS_REGION="${AWS_REGION:-us-west-2}"

SRC="$WF_REPO/lib/idseq_utils/idseq_utils/batch_run_helpers.py"
[ -f "$SRC" ] || { echo "REAL FAILURE: committed source not found at $SRC"; exit 1; }
# The fix must be present in the committed source, else the overlay is a no-op that hides the regression.
grep -q 'WDL_WORKFLOW_BUCKET' "$SRC" || { echo "REAL FAILURE: $SRC lacks the WDL_WORKFLOW_BUCKET fix (need seqtoid-workflows PR #54)"; exit 1; }

ACCOUNT="${ACCOUNT:-$(aws sts get-caller-identity --query Account --output text)}"
REG="${ACCOUNT}.dkr.ecr.${AWS_REGION}.amazonaws.com"
IMG="${REG}/${WORKFLOW}:${VERSION}"

echo "== overlaying WDL_WORKFLOW_BUCKET fix onto ${IMG} =="
BUILD_CTX="$(mktemp -d)"
trap 'rm -rf "$BUILD_CTX"' EXIT
cp "$SRC" "$BUILD_CTX/batch_run_helpers.py"
cat > "$BUILD_CTX/Dockerfile" <<EOF
FROM ${IMG}
COPY batch_run_helpers.py /usr/local/lib/python3.6/dist-packages/idseq_utils/batch_run_helpers.py
EOF

aws ecr get-login-password --region "$AWS_REGION" | docker login --username AWS --password-stdin "$REG" >/dev/null
docker buildx build --platform linux/amd64 -t "$IMG" "$BUILD_CTX" --push
echo "== OK: pushed patched ${IMG} =="
echo "NOTE: the RunAlignment task runs this image (docker_image_id); new Batch instances pull the new digest."
