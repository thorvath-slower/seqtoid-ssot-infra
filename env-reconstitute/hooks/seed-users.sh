#!/usr/bin/env bash
# Seed env-staging's DB with the alpha-tester user rows, so a tester who authenticates through the
# (dev) Auth0 tenant has a matching local User row. Closes a reconstitute gap: db/seeds.rb creates ZERO
# users, so a fresh env-staging DB makes Auth0 succeed and then User.find_by(email:) miss -> the callback
# renders "Your account does not exist on this server". Same rationale as the sandbox seed_users task
# (seqtoid-web lib/tasks/sandbox.rake), but env-staging has its OWN Aurora in another account -- not a
# schema on dev's server -- so we DUMP from a dev web pod and LOAD into an env-staging web pod (cross-
# cluster) rather than a cross-schema INSERT..SELECT.
#
# USER ROWS ONLY -- never samples/projects/any other data. Transport is a file the rails runner writes
# directly (no stdout/log pollution) moved with `kubectl cp`; the local copy is shredded on exit. On
# load we slice each row to the DESTINATION's User.column_names (the source may carry extra/fewer columns,
# and User.as_json also injects a computed `admin` attribute that is NOT a column). Idempotent: skips
# entirely if env-staging already has users, so an Argo re-sync / re-run never duplicates rows.
#
# TEMPORARY (mirrors the dev-Auth0 override in chamber-seed-staging.sh): testers reuse their dev logins
# until env-staging gets its own tenant. Gated on RECON_SEED_USERS_SRC_ENV -- unset => this hook no-ops,
# so it is inert for any env that does not opt in.
set -euo pipefail

REGION="${RECON_REGION:-us-west-2}"
PFX="${RECON_NAME_PREFIX:-seqtoid}"
ENV="${RECON_ENV:-staging}"

SRC_ENV="${RECON_SEED_USERS_SRC_ENV:-}"
if [ -z "$SRC_ENV" ]; then
  echo "[seed-users] RECON_SEED_USERS_SRC_ENV unset -- no user seed configured for ${ENV}; skipping"
  exit 0
fi

# Destination: the env-staging cluster the reconstitute just bootstrapped (its kubeconfig is already
# configured by the dataload stage; reuse that stable path).
DST_KUBECONFIG="${KUBECONFIG:-${TMPDIR:-/tmp}/recon-kubeconfig-${ENV}}"
DST_NS="${RECON_APP_NAMESPACE:-${PFX}-${ENV}}"          # seqtoid-staging
DST_SVC="${RECON_CHAMBER_SERVICE:-${PFX}-${ENV}-web}"   # seqtoid-staging-web (chamber service)

# Source: the dev cluster where the tester accounts live (separate account + profile + kubeconfig so we
# never clobber the caller's other contexts).
SRC_PROFILE="${RECON_USER_SRC_PROFILE:-idseq-dev}"
SRC_CLUSTER="${RECON_USER_SRC_CLUSTER:-czid-dev-eks-v2}"
SRC_NS="${RECON_USER_SRC_NS:-seqtoid-${SRC_ENV}}"       # seqtoid-dev
SRC_SVC="${RECON_USER_SRC_CHAMBER_SERVICE:-idseq-${SRC_ENV}-web}"  # idseq-dev-web
SRC_KUBECONFIG="${TMPDIR:-/tmp}/recon-kubeconfig-usersrc-${ENV}"

command -v kubectl >/dev/null || { echo "REAL FAILURE: kubectl not available"; exit 1; }

# Find the web deployment pod by name pattern (release name differs from name_prefix, so do not rely on
# an exact label): a Running pod whose name contains '-web-' followed by a replicaset/pod hash.
find_web_pod() { # find_web_pod <kubeconfig> <namespace>
  KUBECONFIG="$1" kubectl -n "$2" get pods --no-headers 2>/dev/null \
    | awk '$3=="Running" && $1 ~ /-web-[0-9a-f]+-[0-9a-z]+$/ {print $1; exit}'
}

DST_POD="$(find_web_pod "$DST_KUBECONFIG" "$DST_NS")"
[ -n "$DST_POD" ] || { echo "REAL FAILURE: no Running web pod in ${DST_NS} (dest) -- is bootstrap complete?"; exit 1; }

# Idempotency: only seed an env that has no users yet.
dst_count_raw="$(KUBECONFIG="$DST_KUBECONFIG" kubectl -n "$DST_NS" exec "$DST_POD" -- \
  bash -lc "cd /app; chamber exec ${DST_SVC} -- bundle exec rails runner 'print %(COUNT=#{User.count})'" 2>/dev/null)"
dst_count="$(printf '%s' "$dst_count_raw" | tr -d '\n' | sed -n 's/.*COUNT=\([0-9]\{1,\}\).*/\1/p')"
[ -n "$dst_count" ] || { echo "REAL FAILURE: could not read User.count from ${DST_NS}/${DST_POD}"; exit 1; }
if [ "$dst_count" -gt 0 ]; then
  echo "[seed-users] ${DST_NS} already has ${dst_count} user(s) -- skipping (idempotent)"
  exit 0
fi

echo "[seed-users] dest empty -- seeding users from ${SRC_ENV} (cluster ${SRC_CLUSTER}, ns ${SRC_NS})"

# Configure a dedicated kubeconfig for the dev source cluster with the dev profile.
aws eks update-kubeconfig --name "$SRC_CLUSTER" --region "$REGION" --profile "$SRC_PROFILE" \
  --kubeconfig "$SRC_KUBECONFIG" >/dev/null 2>&1 \
  || { echo "REAL FAILURE: could not configure kubeconfig for source cluster ${SRC_CLUSTER} (profile ${SRC_PROFILE})"; exit 1; }
SRC_POD="$(find_web_pod "$SRC_KUBECONFIG" "$SRC_NS")"
[ -n "$SRC_POD" ] || { echo "REAL FAILURE: no Running web pod in ${SRC_NS} on ${SRC_CLUSTER} (source)"; exit 1; }

TMP="$(mktemp -d "${TMPDIR:-/tmp}/recon-users-XXXXXX")"
trap 'rm -rf "$TMP"' EXIT
POD_JSON="/tmp/recon_seed_users.json"
LOCAL_JSON="${TMP}/users.json"

# 1. Dump USER ROWS ONLY (real columns) to a file INSIDE the dev pod -- File.write keeps the payload
#    clean of any Rails logger output a stdout redirect would capture.
KUBECONFIG="$SRC_KUBECONFIG" kubectl -n "$SRC_NS" exec "$SRC_POD" -- \
  bash -lc "cd /app; chamber exec ${SRC_SVC} -- bundle exec rails runner 'File.write(%(${POD_JSON}), User.all.as_json(only: User.column_names).to_json)'" \
  || { echo "REAL FAILURE: dumping users in ${SRC_NS}/${SRC_POD}"; exit 1; }

# 2. Move the file out of the source pod and into the dest pod.
KUBECONFIG="$SRC_KUBECONFIG" kubectl -n "$SRC_NS" cp "${SRC_POD}:${POD_JSON}" "$LOCAL_JSON" \
  || { echo "REAL FAILURE: kubectl cp OUT of source pod"; exit 1; }
[ -s "$LOCAL_JSON" ] || { echo "REAL FAILURE: dumped user file is empty"; exit 1; }
KUBECONFIG="$DST_KUBECONFIG" kubectl -n "$DST_NS" cp "$LOCAL_JSON" "${DST_POD}:${POD_JSON}" \
  || { echo "REAL FAILURE: kubectl cp INTO dest pod"; exit 1; }

# 3. Load in the dest pod: slice each row to the DEST's columns, insert_all. Re-assert emptiness inside
#    the transaction-free insert so a race cannot double-seed.
LOADER='rows=JSON.parse(File.read(%(/tmp/recon_seed_users.json)));cols=User.column_names;abort(%(dest not empty)) if User.count>0;User.insert_all(rows.map{|h| h.slice(*cols)}) if rows.any?;print %(INSERTED=#{User.count})'
load_raw="$(KUBECONFIG="$DST_KUBECONFIG" kubectl -n "$DST_NS" exec "$DST_POD" -- \
  bash -lc "cd /app; chamber exec ${DST_SVC} -- bundle exec rails runner \"${LOADER}\"" 2>/dev/null)" \
  || { echo "REAL FAILURE: loading users into ${DST_NS}/${DST_POD}"; exit 1; }
inserted="$(printf '%s' "$load_raw" | tr -d '\n' | sed -n 's/.*INSERTED=\([0-9]\{1,\}\).*/\1/p')"
[ -n "$inserted" ] && [ "$inserted" -gt 0 ] || { echo "REAL FAILURE: user load did not report inserted rows (got: ${load_raw})"; exit 1; }

# Shred the source-side pod copy (PII); local copy is removed by the trap.
KUBECONFIG="$SRC_KUBECONFIG" kubectl -n "$SRC_NS" exec "$SRC_POD" -- rm -f "$POD_JSON" >/dev/null 2>&1 || true
KUBECONFIG="$DST_KUBECONFIG" kubectl -n "$DST_NS" exec "$DST_POD" -- rm -f "$POD_JSON" >/dev/null 2>&1 || true

echo "[seed-users] OK -- ${DST_NS} now has ${inserted} user(s) (copied from ${SRC_ENV}); transient dumps shredded"
