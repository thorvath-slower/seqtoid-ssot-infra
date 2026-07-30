#!/usr/bin/env bash
# chamber-seed hook for the SANDBOX env. Run by the bootstrap stage (before the app-of-apps) so the
# app pods have a complete Chamber config the moment they start.
#
# WHY A CLONE: the seqtoid-web app reads ~33 Chamber keys (secret_key_base, DB_*, ES_ADDRESS, S3
# buckets, API keys, ...). The support account's DEAD legacy env left a COMPLETE working set at
# /idseq-sandbox-web/* -- but that is the legacy idseq-named path, and reusing it in place both
# collides with terraform and reuses legacy naming. So we CLONE the full set to the fresh seqtoid path
# /seqtoid-sandbox-web/* (the chart's secrets.chamber.service = seqtoid-sandbox-web reads this), then
# REPOINT only the infra keys (DB / Redis / S3 / domain) to the resources provision just built. The
# secrets (secret_key_base) + external API keys ride along from the clone; the stale legacy pointers
# (ES / SFN / graphql -> not built yet) stay until those are stood up (a known follow-up).
#
# Idempotent (every put uses --overwrite). Fails closed.
set -euo pipefail

PFX="${RECON_NAME_PREFIX:-seqtoid}"
ENV="${RECON_ENV:-sandbox}"
REGION="${RECON_REGION:-us-west-2}"
NAME="${PFX}-${ENV}"                 # seqtoid-sandbox
SRC="/idseq-${ENV}-web"              # legacy chamber (complete working set)
DST="/${PFX}-${ENV}-web"             # fresh seqtoid chamber the chart reads
KMS_ALIAS="alias/${NAME}-app"        # foundation app key, for SecureString re-encryption
DOMAIN="${RECON_SMOKE_HOST:-sandbox.seqtoid.org}"

echo "[chamber-seed] cloning ${SRC}/* -> ${DST}/* then repointing infra keys (region ${REGION})"
command -v aws >/dev/null || { echo "REAL FAILURE: aws CLI not available"; exit 1; }

# --- 1. Clone every source param to the fresh path, preserving type + value --------------------
# Portable to macOS bash 3.2 (no mapfile). Here-doc-fed while runs in the MAIN shell (not a pipe), so
# set -e still aborts the script if any put fails.
SRC_LIST="$(aws ssm get-parameters-by-path --path "$SRC" --recursive --region "$REGION" \
  --query 'Parameters[].Name' --output text 2>/dev/null | tr '\t' '\n')"
[ -n "$SRC_LIST" ] || { echo "REAL FAILURE: no params under ${SRC} to clone (legacy chamber missing?)"; exit 1; }
echo "[chamber-seed] cloning $(printf '%s\n' "$SRC_LIST" | grep -c .) params"

while IFS= read -r full; do
  [ -n "$full" ] || continue
  key="${full#$SRC/}"
  ptype="$(aws ssm get-parameter --name "$full" --region "$REGION" --query 'Parameter.Type' --output text 2>/dev/null)"
  pval="$(aws ssm get-parameter --name "$full" --with-decryption --region "$REGION" --query 'Parameter.Value' --output text 2>/dev/null)"
  if [ "$ptype" = "SecureString" ]; then
    aws ssm put-parameter --name "${DST}/${key}" --type SecureString --key-id "$KMS_ALIAS" \
      --value "$pval" --overwrite --region "$REGION" >/dev/null
  else
    aws ssm put-parameter --name "${DST}/${key}" --type "$ptype" \
      --value "$pval" --overwrite --region "$REGION" >/dev/null
  fi
done <<EOF
$SRC_LIST
EOF

# --- 2. Repoint the infra keys to the freshly-built resources ----------------------------------
put() { # put <KEY> <TYPE> <VALUE>  (String unless SecureString)
  local key="$1" type="$2" val="$3"
  [ -n "$val" ] || { echo "REAL FAILURE: empty value computed for ${key}"; exit 1; }
  if [ "$type" = "SecureString" ]; then
    aws ssm put-parameter --name "${DST}/${key}" --type SecureString --key-id "$KMS_ALIAS" --value "$val" --overwrite --region "$REGION" >/dev/null
  else
    aws ssm put-parameter --name "${DST}/${key}" --type String --value "$val" --overwrite --region "$REGION" >/dev/null
  fi
}

ACCOUNT="$(aws sts get-caller-identity --query Account --output text)"
WRITER="$(aws rds describe-db-clusters --db-cluster-identifier "$NAME" --region "$REGION" --query 'DBClusters[0].Endpoint' --output text)"
READER="$(aws rds describe-db-clusters --db-cluster-identifier "$NAME" --region "$REGION" --query 'DBClusters[0].ReaderEndpoint' --output text)"
SECRET_ARN="$(aws rds describe-db-clusters --db-cluster-identifier "$NAME" --region "$REGION" --query 'DBClusters[0].MasterUserSecret.SecretArn' --output text)"
DB_PW="$(aws secretsmanager get-secret-value --secret-id "$SECRET_ARN" --region "$REGION" --query 'SecretString' --output text | python3 -c 'import sys,json; print(json.load(sys.stdin)["password"])')"
# Read the ACTUAL master username from the cluster (a snapshot-restored cluster keeps the snapshot's
# master user, which may differ from the fresh default) so DB_USERNAME always matches.
MASTER_USER="$(aws rds describe-db-clusters --db-cluster-identifier "$NAME" --region "$REGION" --query 'DBClusters[0].MasterUsername' --output text)"
REDIS="$(aws elasticache describe-replication-groups --replication-group-id "${NAME}-redis" --region "$REGION" --query 'ReplicationGroups[0].NodeGroups[0].PrimaryEndpoint.Address' --output text)"
# OpenSearch heatmap domain (if the data stack created it) -- repoint ES_ADDRESS off the stale legacy.
ES_ENDPOINT="$(aws opensearch describe-domain --domain-name "${NAME}-heatmap-es" --region "$REGION" --query 'DomainStatus.Endpoints.vpc' --output text 2>/dev/null)"

echo "[chamber-seed] repointing DB=${WRITER} redis=${REDIS} bucket=${NAME}-samples domain=${DOMAIN}"
put RDS_ADDRESS        String       "$WRITER"
put RDS_READER_ADDRESS String       "$READER"
put DB_NAME            String       "${RECON_DB_NAME:-idseq}"
put DB_USERNAME        String       "$MASTER_USER"
put DB_PASSWORD        SecureString  "$DB_PW"
put db_password        SecureString  "$DB_PW"      # legacy lowercase key some code paths read
put REDISCLOUD_URL     String       "redis://${REDIS}:6379"
put SAMPLES_BUCKET_NAME String      "${NAME}-samples"
put AWS_ACCOUNT_ID     String       "$ACCOUNT"
put AWS_REGION         String       "$REGION"
put SERVER_DOMAIN      String       "$DOMAIN"
put BASEURL            String       "https://${DOMAIN}"
# Reference + workflows buckets: repoint off the stale legacy pointers to the same-account buckets the
# IRSA can read. seqtoid-public-references holds the full reference tree incl. ncbi-indexes-prod/<ver>/
# + the taxon slice, so taxon-load + the pipeline read it same-account (no cross-account, no rebuild).
put S3_DATABASE_BUCKET  String      "${RECON_REFERENCE_BUCKET:-seqtoid-public-references}"
put S3_WORKFLOWS_BUCKET String      "${NAME}-workflows"
# SFN notifications SQS: the cloned legacy value points at idseq-swipe-dev-web-sfn-notifications-queue,
# which this env's IRSA role can't read -> shoryuken CrashLoopBackOff on boot (validate_queues). Repoint to
# THIS env's own queue (${PFX}-swipe-<env>-web-sfn-notifications-queue; created by the app stack, which also
# grants the IRSA role sqs on it). name_prefix scopes the name per env so it never collides with a live
# legacy idseq-swipe-<env> queue. Name-based ARN so it is stable across re-spins.
put SFN_NOTIFICATIONS_QUEUE_ARN String "arn:aws:sqs:${REGION}:${ACCOUNT}:${PFX}-swipe-${ENV}-web-sfn-notifications-queue"
# CLI_UPLOAD_ROLE_ARN: the web IRSA assumes this to mint scoped upload creds for the browser/CLI local
# upload. The cloned legacy value (idseq-upload-<env>) trusts the legacy web role, not this env's IRSA ->
# sts:AssumeRole AccessDenied -> uploads fail. Repoint to this env's own upload role (app stack).
put CLI_UPLOAD_ROLE_ARN String "arn:aws:iam::${ACCOUNT}:role/${PFX}-upload-${ENV}"
# Legacy CDN asset host: CZID_CLOUDFRONT_ENDPOINT (+ its CLOUDFRONT_ENDPOINT alias) makes sandbox.rb's
# `config.asset_host = ENV["CZID_CLOUDFRONT_ENDPOINT"]` emit asset URLs at the legacy CDN -> 404 -> BLANK
# PAGE. This env has no CDN of its own; an ABSENT key -> asset_host = nil -> same-origin assets. DELETE
# both (mirrors seqtoid-web lib/tasks/sandbox.rake, which deletes the same two keys for this env).
del() { aws ssm delete-parameter --name "${DST}/$1" --region "$REGION" >/dev/null 2>&1 || true; }
del CZID_CLOUDFRONT_ENDPOINT
del CLOUDFRONT_ENDPOINT
# GraphQL federation URL was cloned pointing at the legacy host; repoint to THIS env's own host.
put GRAPHQL_FEDERATION_SERVICE_URL String "https://${DOMAIN}/graphqlfed"
# AUTH0_CLI_AUDIENCE is the `aud` the server's JsonWebToken.verify_cli requires on the CLI's bearer
# token. The seqtoid CLI presents its Auth0 ID token, whose `aud` is the CLI app's client_id (an
# id_token's aud is ALWAYS the client_id, never an API URL) and which carries the `email` claim the
# server uses to find the user. So this MUST equal that client_id -- NOT the env host. The previous
# https://${DOMAIN} value made verify_cli 401 every CLI command with "not authenticated" (CLI b1ad31d /
# SMP-1486). Web login is separate (AUTH0_LOGIN_AUDIENCE); AUTH0_DOMAIN is the shared Auth0 tenant.
put AUTH0_CLI_AUDIENCE             String "ZUgpnLfFY64pS1LdW9PR6bMZFwhATuec"  # seqtoid CLI Auth0 client_id
# OpenSearch: repoint ES/heatmap off the stale legacy pointers when the domain exists.
if [ -n "$ES_ENDPOINT" ] && [ "$ES_ENDPOINT" != "None" ]; then
  put ES_ADDRESS         String       "https://${ES_ENDPOINT}"
  put HEATMAP_ES_ADDRESS String       "https://${ES_ENDPOINT}"
fi

echo "[chamber-seed] OK -- ${DST}/* seeded (cloned base + fresh infra pointers)."
echo "[chamber-seed] NOTE: ES_ADDRESS/HEATMAP_ES_ADDRESS + workflows keys still point at legacy"
echo "[chamber-seed]       (not built in this env yet) -- heatmap/pipeline features until then."
