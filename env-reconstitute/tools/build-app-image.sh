#!/usr/bin/env bash
# Build the seqtoid-web app image off a branch and push it to an env's PERSISTENT seqtoid-web ECR repo.
#
# WHY THIS EXISTS: the app's per-env config (config/environments/<env>.rb) is BAKED INTO THE IMAGE, so
# an app-code fix -- e.g. the sandbox Rails-7.1 session_store fix (mirror-dev, branch
# fix/sandbox-env-mirror-dev) -- only takes effect after a rebuild. This is that rebuild, targeting the
# support-account seqtoid-web repo the chart pulls. bin/build-docker --pushes directly.
#
# Defaults target sandbox (support account). Override via env:
#   AWS_PROFILE (idseq-support) AWS_ACCOUNT_ID (941377154785) AWS_REGION (us-west-2)
#   ECR_REPO_NAMES (seqtoid-web) PLATFORMS (linux/amd64 -- the cluster nodes are x86; emulated on M1)
# Usage: build-app-image.sh [branch]   (default branch: fix/sandbox-env-mirror-dev)
set -euo pipefail

BRANCH="${1:-fix/sandbox-env-mirror-dev}"
TOOLS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WEB_REPO="${WEB_REPO:-$(cd "${TOOLS_DIR}/../../.." && pwd)/seqtoid-web}"

export AWS_PROFILE="${AWS_PROFILE:-idseq-support}"
export AWS_REGION="${AWS_REGION:-us-west-2}"
export AWS_ACCOUNT_ID="${AWS_ACCOUNT_ID:-941377154785}"
export ECR_REPO_NAMES="${ECR_REPO_NAMES:-seqtoid-web}"
export PLATFORMS="${PLATFORMS:-linux/amd64}"
export CACHE_MODE="${CACHE_MODE:-read}"
REGISTRY="${AWS_ACCOUNT_ID}.dkr.ecr.${AWS_REGION}.amazonaws.com"

[ -d "$WEB_REPO" ] || { echo "seqtoid-web not found at $WEB_REPO (set WEB_REPO)"; exit 1; }
cd "$WEB_REPO"

# Build from the checked-out working tree; it MUST be the target branch + clean (bin/build-docker builds
# context `.` and derives SRC_HASH from the git index, so tree and branch must agree).
CURRENT="$(git rev-parse --abbrev-ref HEAD)"
[ "$CURRENT" = "$BRANCH" ] || { echo "seqtoid-web is on '$CURRENT', not '$BRANCH' -- checkout the branch first."; exit 1; }
[ -z "$(git status --porcelain)" ] || { echo "seqtoid-web working tree is dirty -- commit/stash first."; exit 1; }
COMMIT="$(git rev-parse --short HEAD)"

echo "== building seqtoid-web @ ${BRANCH} (${COMMIT}) -> ${REGISTRY}/${ECR_REPO_NAMES} [${PLATFORMS}] =="
aws ecr get-login-password --profile "$AWS_PROFILE" --region "$AWS_REGION" \
  | docker login --username AWS --password-stdin "$REGISTRY" >/dev/null

# bin/build-docker builds + --pushes  sha-<commit>  and  branch-<cleaned>  for each ECR_REPO_NAMES.
./bin/build-docker "$BRANCH" "$COMMIT"

# The chart's sandbox values pin `tag: latest`, but bin/build-docker only tags `latest` on branch==main.
# Point latest at this build so the deploy pulls it (registry-side, no re-push of layers).
docker buildx imagetools create --tag "${REGISTRY}/${ECR_REPO_NAMES}:latest" "${REGISTRY}/${ECR_REPO_NAMES}:sha-${COMMIT}"
echo "== OK: pushed ${REGISTRY}/${ECR_REPO_NAMES}:{sha-${COMMIT},latest} =="
