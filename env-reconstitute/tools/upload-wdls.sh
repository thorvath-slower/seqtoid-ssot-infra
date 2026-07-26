#!/usr/bin/env bash
# Upload the pipeline WDL workflows to an env's workflows bucket at the keys the app + swipe read:
#   s3://<workflows-bucket>/<workflow>-v<version>/<file>
# Without this the SFN state machine has no pipeline definition to run (swipe reads the WDLs from
# wdl_workflow_s3_prefix; the app builds the WDL URIs from S3_WORKFLOWS_BUCKET + <workflow>-v<version>).
#
# short-read-mngs is multi-stage: the SFN reads the RAW stage .wdl files (host_filter, non_host_alignment,
# postprocess, experimental) + stage_io_map.json (NOT a zip). Single-WDL workflows (amr, consensus-genome)
# would additionally need the miniwdl .wdl.zip -- add that when we wire those. Idempotent.
#
# Env overrides: AWS_PROFILE(idseq-support) AWS_REGION(us-west-2) NAME_PREFIX(seqtoid) ENVIRONMENT(sandbox)
#   WORKFLOWS_BUCKET(<prefix>-<env>-workflows -- matches the workflows stack + chamber S3_WORKFLOWS_BUCKET)
#   WDL_VERSION(latest <workflow>-v* git tag)   WF_REPO(../../../seqtoid-workflows)
# Usage: upload-wdls.sh [workflow]   (default: short-read-mngs)
set -euo pipefail

WORKFLOW="${1:-short-read-mngs}"
TOOLS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WF_REPO="${WF_REPO:-$(cd "${TOOLS_DIR}/../../.." && pwd)/seqtoid-workflows}"
export AWS_PROFILE="${AWS_PROFILE:-idseq-support}"
export AWS_REGION="${AWS_REGION:-us-west-2}"
NAME_PREFIX="${NAME_PREFIX:-seqtoid}"
ENVIRONMENT="${ENVIRONMENT:-sandbox}"
BUCKET="${WORKFLOWS_BUCKET:-${NAME_PREFIX}-${ENVIRONMENT}-workflows}"

[ -d "$WF_REPO/workflows/$WORKFLOW" ] || { echo "no $WORKFLOW workflow at $WF_REPO/workflows/$WORKFLOW"; exit 1; }
VERSION="${WDL_VERSION:-$(cd "$WF_REPO" && git tag 2>/dev/null | grep -E "^${WORKFLOW}-v" | sed "s/^${WORKFLOW}-v//" | sort -V | tail -1)}"
[ -n "$VERSION" ] || { echo "could not determine ${WORKFLOW} version (set WDL_VERSION)"; exit 1; }
TAG="${WORKFLOW}-v${VERSION}"
SRC="$WF_REPO/workflows/$WORKFLOW"

echo "== uploading ${WORKFLOW} WDLs -> s3://${BUCKET}/${TAG}/ (version ${VERSION}) =="
n=0
shopt -s nullglob
for f in "$SRC"/*.wdl "$SRC"/stage_io_map.json; do
  [ -f "$f" ] || continue
  aws s3 cp "$f" "s3://${BUCKET}/${TAG}/$(basename "$f")" --only-show-errors
  echo "   $(basename "$f")"
  n=$((n + 1))
done
[ "$n" -gt 0 ] || { echo "REAL FAILURE: no .wdl files uploaded from ${SRC}"; exit 1; }
echo "== OK: ${n} files at s3://${BUCKET}/${TAG}/ =="
echo "NEXT: the app must have app_config ${WORKFLOW}-version = ${VERSION} (dispatch-test-sample.sh sets it),"
echo "      and the pipeline image ${WORKFLOW}:v${VERSION} in this account's ECR (already present for sandbox)."
