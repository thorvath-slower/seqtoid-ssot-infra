#!/usr/bin/env bash
# Seed env-staging's workflows bucket with the pipeline WDL artifacts, so the SFN/swipe pipeline has
# stage definitions to run. Closes a reconstitute gap: a freshly-provisioned workflows bucket is EMPTY,
# so the first pipeline run dies in PreprocessInput with NoSuchKey (proven on the first env-staging build).
#
# WHY MIRROR DEV, NOT PUBLISH FROM THE REPO: tools/upload-wdls.sh publishes from the seqtoid-workflows
# repo, but the repo tag LAGS the app's pinned WorkflowVersion (repo ~8.3.11 vs app 8.3.15) and carries
# only short-read-mngs, not the aligner (minimap2/diamond) WDLs the fan-out chunks read. Dev's workflows
# bucket holds the COMPLETE, byte-identical set the deployed image expects, so we mirror it.
#
# CROSS-ACCOUNT (dev 491013321714 -> staging 030998640247): no shared bucket policy is assumed. We two-
# hop through a local temp dir -- read with the dev profile, write with the reconstitute (staging) creds.
# ~146 objects / ~2 MB, so the round-trip is trivial. Idempotent: s3 sync ships only new/changed keys.
set -euo pipefail

REGION="${RECON_REGION:-us-west-2}"
PFX="${RECON_NAME_PREFIX:-seqtoid}"
ENV="${RECON_ENV:-staging}"
SRC_BUCKET="${RECON_WDL_SRC_BUCKET:-seqtoid-workflows-dev-491013321714}"
SRC_PROFILE="${RECON_WDL_SRC_PROFILE:-idseq-dev}"
# Destination = the env's own workflows bucket. Matches the workflows stack + chamber S3_WORKFLOWS_BUCKET
# (${NAME}-workflows = seqtoid-staging-workflows).
DST_BUCKET="${RECON_WORKFLOWS_BUCKET:-${PFX}-${ENV}-workflows}"

echo "[seed-wdls] mirror s3://${SRC_BUCKET} (profile ${SRC_PROFILE}) -> s3://${DST_BUCKET} (region ${REGION})"
command -v aws >/dev/null || { echo "REAL FAILURE: aws CLI not available"; exit 1; }

# Destination bucket must exist (provision built it). Fail closed otherwise -- an empty/missing bucket
# would let a rebuild proceed to a pipeline that cannot possibly run.
aws s3api head-bucket --bucket "$DST_BUCKET" --region "$REGION" >/dev/null 2>&1 \
  || { echo "REAL FAILURE: destination workflows bucket ${DST_BUCKET} not found -- run provision first"; exit 1; }

TMP="$(mktemp -d "${TMPDIR:-/tmp}/recon-wdls-XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

# Hop 1: pull dev's WDLs with the dev profile (read-only on the source account).
aws s3 sync "s3://${SRC_BUCKET}" "$TMP" --profile "$SRC_PROFILE" --region "$REGION" --only-show-errors \
  || { echo "REAL FAILURE: could not read source WDLs from ${SRC_BUCKET} (profile ${SRC_PROFILE})"; exit 1; }
n="$(find "$TMP" -type f | wc -l | tr -d ' ')"
[ "$n" -gt 0 ] || { echo "REAL FAILURE: source bucket ${SRC_BUCKET} yielded 0 WDL objects"; exit 1; }

# Hop 2: push to the env's workflows bucket with the reconstitute (staging) creds.
aws s3 sync "$TMP" "s3://${DST_BUCKET}" --region "$REGION" --only-show-errors \
  || { echo "REAL FAILURE: could not write WDLs to ${DST_BUCKET}"; exit 1; }

echo "[seed-wdls] OK -- ${n} WDL objects mirrored into s3://${DST_BUCKET}"
