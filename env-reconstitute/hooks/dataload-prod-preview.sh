#!/usr/bin/env bash
# dataload hook for prod-preview (seqtoid-prod-preview). prod-preview is a FULL MIRROR OF DEV -- dev users,
# full taxon + OpenSearch data, all pipelines -- exactly the env-staging recipe. The seed hooks it needs are
# already env-generic (keyed on RECON_ENV / RECON_* with ${PFX}-${ENV} defaults), so this delegates to the
# SAME shared hooks rather than duplicating them. That is what makes "prod = a minor tweak": staging,
# prod-preview, and (later) prod run identical dataload logic; only config (envs.conf) differs.
#
# The prod-preview-specific differences live in config + the chamber-seed + HA layers, NOT here:
#   - envs.conf prod-preview.* (deployment_environment=seqtoid-prod-preview, auth0_src_env=dev,
#     seed_users_src_env=dev, taxon_full_*, external_dns dark host) drives these shared hooks.
#   - hooks/chamber-seed-prod-preview.sh (bootstrap stage) seeds the greenfield Chamber config.
set -euo pipefail
DIR="${BASH_SOURCE%/*}"

# 1. CONFIRM the chart migrate-job + taxon-load PreSync Jobs completed and the schema is current (shared,
#    env-generic -- keyed on RECON_ENV=prod-preview -> ns seqtoid-prod-preview). Fails closed otherwise.
"${DIR}/dataload-sandbox.sh" "$@"

# 2. Seed the workflows bucket with the pipeline WDLs (fresh bucket is empty -> first run NoSuchKey).
"${DIR}/seed-wdls.sh"

# 3. Seed the dev user rows so dev-Auth0 logins resolve to a local User (gated on RECON_SEED_USERS_SRC_ENV=
#    dev). MUST come after the migrate/confirm above (needs the users table).
"${DIR}/seed-users.sh"

# 4. Load the FULL taxon lineage (blue/green) over the chart's fast SLICE, so prod-preview serves the whole
#    database (reports/heatmaps do not under-report taxa). Gated by RECON_TAXON_FULL_LOAD, idempotent.
"${DIR}/full-taxon-load.sh"

echo "[dataload-prod-preview] OK -- schema confirmed + WDLs seeded + users seeded + full taxon lineage loaded"
