#!/usr/bin/env bash
# chamber-seed hook for prod-preview (seqtoid-prod-preview). Run by the bootstrap stage (30-bootstrap.sh looks
# it up as hooks/chamber-seed-${RECON_ENV}.sh) BEFORE the app-of-apps, so the app pods have a complete Chamber
# config the moment they start.
#
# GREENFIELD SOURCE: unlike staging (which clones the legacy SAME-account /idseq-staging-web), prod-preview has
# NO legacy source in the prod account. Per the dev-mirror design it CLONES DEV's Chamber CROSS-ACCOUNT --
# /idseq-dev-web in the dev account, read via the idseq-dev profile -- into the fresh prod-preview path
# /seqtoid-prod-preview-web (written with the prod-account reconstitute creds), then repoints the infra keys
# (DB / Redis / OpenSearch / S3 / domain / SFN queue) to the resources provision just built.
#
# Cloning dev DIRECTLY means dev's AUTH0_* arrive in the BASE clone -- so, unlike chamber-seed-staging.sh,
# there is NO separate Auth0-override step here (staging needed one because it first cloned a legacy tenant).
# The dev Auth0 app must include ${DOMAIN} (prod.seqtoid.org) in its allowed callback/logout/web-origin URLs
# (a one-time Management-API step that persists across rebuilds) + the internal-UCSF whitelist group -- see
# PROD-PREVIEW-DESIGN.md (access: deny-by-default edge). That is Auth0-tenant state, not a Chamber key.
#
# Idempotent (every put uses --overwrite). Fails closed.
set -euo pipefail

PFX="${RECON_NAME_PREFIX:-seqtoid}"
ENV="${RECON_ENV:-prod-preview}"
REGION="${RECON_REGION:-us-west-2}"
NAME="${PFX}-${ENV}"                 # seqtoid-prod-preview

# deployment_environment scopes the SWIPE pipeline identity (idseq-swipe-<DE>). The prod account holds the LIVE
# legacy production pipeline, so DE MUST be the unique seqtoid-prod-preview, NEVER a bare reserved name. Fail
# CLOSED on empty (reconstitute.sh exports it from envs.conf) or a bare name that could resolve to real prod.
DE="${RECON_DEPLOYMENT_ENVIRONMENT:-}"
if [ -z "$DE" ]; then
  echo "REAL FAILURE: RECON_DEPLOYMENT_ENVIRONMENT is empty -- refusing to guess a pipeline identity in the prod account. Set it (e.g. seqtoid-prod-preview)." >&2
  exit 1
fi
case "$DE" in
  prod|prod-preview|production)
    echo "REAL FAILURE: deployment_environment='${DE}' is a reserved bare name that risks colliding with real prod in this account. Use a unique DE (seqtoid-prod-preview)." >&2
    exit 1 ;;
esac

# SOURCE = dev's Chamber, CROSS-ACCOUNT (read-only via the dev profile). DEST = the fresh prod-preview path.
SRC_ENV="${RECON_CHAMBER_SRC_ENV:-dev}"
SRC_PROFILE="${RECON_CHAMBER_SRC_PROFILE:-idseq-${SRC_ENV}}"   # idseq-dev
SRC="/idseq-${SRC_ENV}-web"                                    # /idseq-dev-web (dev's chamber path)
DST="/${PFX}-${ENV}-web"                                       # /seqtoid-prod-preview-web (chart reads this)
KMS_ALIAS="alias/${NAME}-app"                                  # foundation app key, for SecureString re-encryption
# reconstitute exports RECON_SMOKE_URL (https://prod.seqtoid.org); derive the bare host.
DOMAIN="${RECON_SMOKE_URL#https://}"; DOMAIN="${DOMAIN%%/*}"; DOMAIN="${DOMAIN:-prod.seqtoid.org}"

echo "[chamber-seed] cloning ${SRC}/* (profile ${SRC_PROFILE}, cross-account ${SRC_ENV}) -> ${DST}/* then repointing infra keys (region ${REGION})"
command -v aws >/dev/null || { echo "REAL FAILURE: aws CLI not available"; exit 1; }

# --- 1. Clone every source param to the fresh path (cross-account READ, in-account WRITE) -------------
SRC_LIST="$(aws ssm get-parameters-by-path --path "$SRC" --recursive --region "$REGION" --profile "$SRC_PROFILE" \
  --query 'Parameters[].Name' --output text 2>/dev/null | tr '\t' '\n')"
[ -n "$SRC_LIST" ] || { echo "REAL FAILURE: no params under ${SRC} (profile ${SRC_PROFILE}) -- is the dev profile configured + authorized?"; exit 1; }
echo "[chamber-seed] cloning $(printf '%s\n' "$SRC_LIST" | grep -c .) params from ${SRC_ENV}"

while IFS= read -r full; do
  [ -n "$full" ] || continue
  key="${full#$SRC/}"
  ptype="$(aws ssm get-parameter --name "$full" --region "$REGION" --profile "$SRC_PROFILE" --query 'Parameter.Type' --output text 2>/dev/null)"
  pval="$(aws ssm get-parameter --name "$full" --with-decryption --region "$REGION" --profile "$SRC_PROFILE" --query 'Parameter.Value' --output text 2>/dev/null)"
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

# --- 2. Repoint the infra keys to the freshly-built prod-preview resources ----------------------------
put() { # put <KEY> <TYPE> <VALUE>
  local key="$1" type="$2" val="$3"
  [ -n "$val" ] || { echo "REAL FAILURE: empty value computed for ${key}"; exit 1; }
  if [ "$type" = "SecureString" ]; then
    aws ssm put-parameter --name "${DST}/${key}" --type SecureString --key-id "$KMS_ALIAS" --value "$val" --overwrite --region "$REGION" >/dev/null
  else
    aws ssm put-parameter --name "${DST}/${key}" --type String --value "$val" --overwrite --region "$REGION" >/dev/null
  fi
}
del() { aws ssm delete-parameter --name "${DST}/$1" --region "$REGION" >/dev/null 2>&1 || true; }

ACCOUNT="$(aws sts get-caller-identity --query Account --output text)"
CLUSTER_WRITER="$(aws rds describe-db-clusters --db-cluster-identifier "$NAME" --region "$REGION" --query 'DBClusters[0].Endpoint' --output text)"
READER="$(aws rds describe-db-clusters --db-cluster-identifier "$NAME" --region "$REGION" --query 'DBClusters[0].ReaderEndpoint' --output text)"
# Prefer the RDS Proxy endpoint (ha_profile builds <NAME>-proxy) so the app gets transparent writer failover;
# fall back to the cluster writer endpoint when no proxy exists (lean / non-HA).
PROXY_EP="$(aws rds describe-db-proxies --db-proxy-name "${NAME}-proxy" --region "$REGION" --query 'DBProxies[0].Endpoint' --output text 2>/dev/null)"
[ "$PROXY_EP" = "None" ] && PROXY_EP=""
WRITER="${PROXY_EP:-$CLUSTER_WRITER}"
[ -n "$PROXY_EP" ] && echo "[chamber-seed] RDS_ADDRESS -> RDS Proxy ${PROXY_EP} (transparent failover)"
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
# SFN notifications SQS: the queue the SWIPE module creates + wires the sfn-io-helper lambdas to publish to,
# named <app_name>-web-sfn-notifications-queue = idseq-swipe-${DE}-web-sfn-notifications-queue (DE-scoped so it
# never collides with the real-prod pipeline in this account). Matches workflows/main.tf sqs_queues.web.
put SFN_NOTIFICATIONS_QUEUE_ARN String "arn:aws:sqs:${REGION}:${ACCOUNT}:idseq-swipe-${DE}-web-sfn-notifications-queue"
# CLI_UPLOAD_ROLE_ARN: the web IRSA assumes THIS env's own upload role (app stack ${PFX}-upload-${ENV}); the
# cloned dev value trusts dev's web role, not seqtoid-web-prod-preview -> AssumeRole AccessDenied on uploads.
put CLI_UPLOAD_ROLE_ARN String "arn:aws:iam::${ACCOUNT}:role/${PFX}-upload-${ENV}"
# Host-derived keys the clone dragged from dev: CZID_CLOUDFRONT_ENDPOINT (+ CLOUDFRONT_ENDPOINT alias) is dev's
# CDN asset host -> a cloned value makes the app emit asset URLs at dev's host (404 -> blank page). prod-preview
# has no CDN of its own yet; an ABSENT key yields asset_host=nil -> assets served same-origin. DELETE both.
del CZID_CLOUDFRONT_ENDPOINT
del CLOUDFRONT_ENDPOINT
# GraphQL federation URL cloned from dev points at dev's host; repoint to THIS env's own host.
put GRAPHQL_FEDERATION_SERVICE_URL String "https://${DOMAIN}/graphqlfed"
# SWIPE_APP_NAME: the pipeline namespace db:seed builds the SFN state-machine ARNs from. MUST equal the
# workflows stack app_name = idseq-swipe-<deployment_environment>. ${DE} is the guarded value above.
put SWIPE_APP_NAME     String       "idseq-swipe-${DE}"
# FRESH SECRET_KEY_BASE: never ride another env's session secret into prod-preview.
put SECRET_KEY_BASE    SecureString "$(openssl rand -hex 64)"
if [ -n "$ES_ENDPOINT" ] && [ "$ES_ENDPOINT" != "None" ]; then
  put ES_ADDRESS         String       "https://${ES_ENDPOINT}"
  put HEATMAP_ES_ADDRESS String       "https://${ES_ENDPOINT}"
fi

# NOTE: AUTH0_* were cloned from dev directly (dev IS the tenant prod-preview reuses) -- no override step.
# Register ${DOMAIN} in the dev Auth0 app's callback/logout/web-origin URLs + gate on the internal-UCSF group
# (one-time, persists across rebuilds) per PROD-PREVIEW-DESIGN.md; pairs with hooks/seed-users.sh.
echo "[chamber-seed] OK -- ${DST}/* seeded (cloned dev base incl. AUTH0_* + fresh infra pointers + fresh SECRET_KEY_BASE)."
echo "[chamber-seed] NOTE: dev Auth0 app must allow ${DOMAIN} callbacks (Management API, one-time) for logins to complete."
