#!/usr/bin/env bash
# chamber-seed hook for the STAGING env. Run by the bootstrap stage (before the app-of-apps) so the
# app pods have a complete Chamber config the moment they start.
#
# WHY A CLONE: the seqtoid-web app reads ~36 Chamber keys (secret_key_base, DB_*, ES_ADDRESS, S3
# buckets, API keys, ...). The staging account's LIVE legacy czid-staging left a nearly-complete
# working set at /idseq-staging-web/* -- but that is the legacy idseq-named path (and is LIVE). So we
# CLONE the full set IN-ACCOUNT to the fresh seqtoid path /seqtoid-staging-web/* (the chart's
# secrets.chamber.service = seqtoid-staging-web reads this) WITHOUT touching the legacy path, then
# REPOINT only the infra keys (DB / Redis / S3 / domain) to the resources provision just built.
#
# Difference from sandbox: (1) DOMAIN is derived from RECON_SMOKE_URL (reconstitute exports that, not
# RECON_SMOKE_HOST); (2) the SFN ARN uses the RESOLVED account, not a sandbox fallback; (3) a FRESH
# SECRET_KEY_BASE is generated rather than reusing the LIVE czid-staging one (cleaner isolation).
#
# Idempotent (every put uses --overwrite). Fails closed.
set -euo pipefail

PFX="${RECON_NAME_PREFIX:-seqtoid}"
ENV="${RECON_ENV:-staging}"
REGION="${RECON_REGION:-us-west-2}"
NAME="${PFX}-${ENV}"                 # seqtoid-staging

# deployment_environment scopes the SWIPE pipeline identity (idseq-swipe-<DE>). This account also holds
# Jay's LIVE idseq-swipe-staging-*, so DE MUST be the unique seqtoid value (seqtoid-staging), NEVER the bare
# ENV=staging. Fail CLOSED rather than fall back to ${ENV}: a fallback here silently resolves to Jay's live
# idseq-swipe-staging-* (which EXISTS), so shoryuken would consume/delete his prod pipeline notifications and
# the app would dispatch jobs onto his state machines. reconstitute.sh exports RECON_DEPLOYMENT_ENVIRONMENT;
# if it is empty we are being run wrong, so stop.
DE="${RECON_DEPLOYMENT_ENVIRONMENT:-}"
if [ -z "$DE" ]; then
  echo "REAL FAILURE: RECON_DEPLOYMENT_ENVIRONMENT is empty. Refusing to fall back to ENV=${ENV}:" >&2
  echo "  idseq-swipe-${ENV}-* is Jay's LIVE pipeline in account $(aws sts get-caller-identity --query Account --output text 2>/dev/null). Set RECON_DEPLOYMENT_ENVIRONMENT (e.g. seqtoid-staging)." >&2
  exit 1
fi
if [ "$DE" = "$ENV" ] && [ "$ENV" = "staging" ]; then
  echo "REAL FAILURE: deployment_environment==staging collides with Jay's LIVE idseq-swipe-staging. Use a unique DE (seqtoid-staging)." >&2
  exit 1
fi
SRC="/idseq-${ENV}-web"             # legacy chamber (nearly-complete working set), READ-ONLY
DST="/${PFX}-${ENV}-web"            # fresh seqtoid chamber the chart reads
KMS_ALIAS="alias/${NAME}-app"        # foundation app key, for SecureString re-encryption
# reconstitute exports RECON_SMOKE_URL (e.g. https://staging.seqtoid.org); derive the bare host.
DOMAIN="${RECON_SMOKE_URL#https://}"; DOMAIN="${DOMAIN%%/*}"; DOMAIN="${DOMAIN:-staging.seqtoid.org}"

echo "[chamber-seed] cloning ${SRC}/* -> ${DST}/* then repointing infra keys (region ${REGION})"
command -v aws >/dev/null || { echo "REAL FAILURE: aws CLI not available"; exit 1; }

# --- 1. Clone every source param to the fresh path, preserving type + value --------------------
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
put() { # put <KEY> <TYPE> <VALUE>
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
MASTER_USER="$(aws rds describe-db-clusters --db-cluster-identifier "$NAME" --region "$REGION" --query 'DBClusters[0].MasterUsername' --output text)"
REDIS="$(aws elasticache describe-replication-groups --replication-group-id "${NAME}-redis" --region "$REGION" --query 'ReplicationGroups[0].NodeGroups[0].PrimaryEndpoint.Address' --output text)"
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
put S3_DATABASE_BUCKET  String      "${RECON_REFERENCE_BUCKET:-seqtoid-public-references}"
put S3_WORKFLOWS_BUCKET String      "${NAME}-workflows"
# SFN notifications SQS: point shoryuken at the queue the SWIPE module creates + wires the sfn-io-helper
# lambdas to publish to (per-stage + execution events) -- named <app_name>-web-sfn-notifications-queue =
# idseq-swipe-<DE>-web-sfn-notifications-queue, matching workflows/main.tf sqs_queues.web. This SUPERSEDES
# the old app-stack <PFX>-swipe-<ENV>-web queue (which only ever received EXECUTION events via a custom
# EventBridge rule, never per-stage, so mngs runs never auto-finalized). DE scoping keeps it clear of Jay's
# live idseq-swipe-staging-* in this account. The app IRSA is granted consume on it in the workflows stack.
put SFN_NOTIFICATIONS_QUEUE_ARN String "arn:aws:sqs:${REGION}:${ACCOUNT}:idseq-swipe-${DE}-web-sfn-notifications-queue"
# CLI_UPLOAD_ROLE_ARN: the web IRSA assumes this role to mint scoped upload creds for the browser/CLI local
# upload (samples_helper#get_upload_credentials). The cloned legacy value is idseq-upload-<env> (Jay's role,
# which trusts idseq-web-<env>, not our seqtoid-web-<env>) -> sts:AssumeRole AccessDenied -> uploads fail.
# Repoint to THIS env's own upload role (app stack aws_iam_role.upload = name_prefix-upload-<env>).
put CLI_UPLOAD_ROLE_ARN String "arn:aws:iam::${ACCOUNT}:role/${PFX}-upload-${ENV}"
# Host-derived keys the clone dragged in from the legacy staging.seqtoid.org config:
# CZID_CLOUDFRONT_ENDPOINT (+ its CLOUDFRONT_ENDPOINT alias) is the LEGACY CDN asset host
# (assets.staging.seqtoid.org). staging.rb sets `config.asset_host = ENV["CZID_CLOUDFRONT_ENDPOINT"]`, so a
# cloned value makes the app emit asset URLs at the legacy host -> 404 -> BLANK PAGE. This env has no CDN
# of its own; an ABSENT key yields asset_host = nil -> assets served same-origin. DELETE both (mirrors
# seqtoid-web lib/tasks/sandbox.rake, which deletes the same two keys for the sandbox env).
del() { aws ssm delete-parameter --name "${DST}/$1" --region "$REGION" >/dev/null 2>&1 || true; }
del CZID_CLOUDFRONT_ENDPOINT
del CLOUDFRONT_ENDPOINT
# GraphQL federation URL was cloned pointing at the LIVE legacy host (staging.seqtoid.org = Jay's env);
# repoint to THIS env's own host so it never reaches the legacy env.
put GRAPHQL_FEDERATION_SERVICE_URL String "https://${DOMAIN}/graphqlfed"
# AUTH0_CLI_AUDIENCE is the `aud` the server's JsonWebToken.verify_cli requires on the CLI's bearer
# token. The seqtoid CLI authenticates by presenting its Auth0 ID token, whose `aud` is the CLI app's
# client_id (an id_token's aud is ALWAYS the client_id, never an API URL) and which also carries the
# `email` claim the server uses to find the user. So this MUST equal that client_id -- NOT the env host.
# The cloned value and the previous https://${DOMAIN} repoint made verify_cli 401 every CLI command with
# "not authenticated" (CLI b1ad31d / SMP-1486). Web login is separate (AUTH0_LOGIN_AUDIENCE). AUTH0_DOMAIN
# is left as the cloned shared Auth0 tenant, so this is that shared tenant's seqtoid-CLI app client_id.
put AUTH0_CLI_AUDIENCE             String "ZUgpnLfFY64pS1LdW9PR6bMZFwhATuec"  # seqtoid CLI Auth0 client_id
# SWIPE_APP_NAME: the pipeline namespace db:seed uses to build the SFN state-machine ARNs the app
# dispatches to. MUST equal the workflows stack's app_name = idseq-swipe-<deployment_environment>. Jay's
# LIVE idseq-swipe-staging-* is in this account, so staging uses a unique deployment_environment
# (RECON_DEPLOYMENT_ENVIRONMENT, e.g. seqtoid-staging) -> idseq-swipe-seqtoid-staging. Without this the
# app would seed idseq-swipe-staging-* and dispatch onto Jay's live pipeline (cross-env leak). ${DE} is the
# fail-closed value guarded at the top of this hook -- blank RECON_DEPLOYMENT_ENVIRONMENT aborts the seed
# rather than falling back to ENV=staging (which would resolve to Jay's live idseq-swipe-staging).
put SWIPE_APP_NAME     String       "idseq-swipe-${DE}"
# FRESH SECRET_KEY_BASE: do NOT ride the LIVE czid-staging session secret into the new env.
put SECRET_KEY_BASE    SecureString "$(openssl rand -hex 64)"
if [ -n "$ES_ENDPOINT" ] && [ "$ES_ENDPOINT" != "None" ]; then
  put ES_ADDRESS         String       "https://${ES_ENDPOINT}"
  put HEATMAP_ES_ADDRESS String       "https://${ES_ENDPOINT}"
fi

# --- 3. TEMPORARY: point web auth at another env's Auth0 tenant ---------------------------------------
# env-staging has no Auth0 tenant of its own yet, and we want alpha testers to reuse their EXISTING dev
# logins rather than register new accounts. So override the cloned (legacy staging tenant) AUTH0_* keys
# with the SOURCE env's values (dev). The source Auth0 app's callback/logout/web-origin URLs for
# env-staging.seqtoid.org were added once via the Management API and PERSIST across rebuilds (Auth0 state
# is never torn down), so only the chamber values need re-seeding here. This supersedes the env-domain
# AUTH0_CLI_AUDIENCE set above -- while pointed at the dev tenant, all AUTH0_* come from dev for
# consistency. Pairs with hooks/seed-users-staging.sh (the matching local User rows must exist too).
# Gated on RECON_AUTH0_SRC_ENV -- unset => keep the cloned tenant (the future own-tenant state), so this
# block is inert for any env that does not opt in. Cross-account read via the source env's profile.
AUTH0_SRC_ENV="${RECON_AUTH0_SRC_ENV:-}"
if [ -n "$AUTH0_SRC_ENV" ]; then
  AUTH0_SRC_PROFILE="${RECON_AUTH0_SRC_PROFILE:-idseq-${AUTH0_SRC_ENV}}"
  AUTH0_SRC_PATH="/idseq-${AUTH0_SRC_ENV}-web"
  echo "[chamber-seed] overriding AUTH0_* from ${AUTH0_SRC_PATH} (profile ${AUTH0_SRC_PROFILE}) -- testers reuse ${AUTH0_SRC_ENV} logins"
  A0_LIST="$(aws ssm get-parameters-by-path --path "$AUTH0_SRC_PATH" --recursive --region "$REGION" \
    --profile "$AUTH0_SRC_PROFILE" --query 'Parameters[].Name' --output text 2>/dev/null | tr '\t' '\n' | grep AUTH0 || true)"
  [ -n "$A0_LIST" ] || { echo "REAL FAILURE: no AUTH0_* params under ${AUTH0_SRC_PATH} (profile ${AUTH0_SRC_PROFILE})"; exit 1; }
  a0n=0
  while IFS= read -r a0full; do
    [ -n "$a0full" ] || continue
    a0key="${a0full##*/}"
    a0type="$(aws ssm get-parameter --name "$a0full" --region "$REGION" --profile "$AUTH0_SRC_PROFILE" --query 'Parameter.Type' --output text 2>/dev/null)"
    a0val="$(aws ssm get-parameter --name "$a0full" --with-decryption --region "$REGION" --profile "$AUTH0_SRC_PROFILE" --query 'Parameter.Value' --output text 2>/dev/null)"
    put "$a0key" "$a0type" "$a0val"
    a0n=$((a0n + 1))
  done <<EOF
$A0_LIST
EOF
  echo "[chamber-seed] overrode ${a0n} AUTH0_* keys from ${AUTH0_SRC_ENV}"
fi

echo "[chamber-seed] OK -- ${DST}/* seeded (cloned base + fresh infra pointers + fresh SECRET_KEY_BASE)."
echo "[chamber-seed] NOTE: ES/heatmap + graphql keys stay at legacy pointers until those are stood up."
