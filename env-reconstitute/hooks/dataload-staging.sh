#!/usr/bin/env bash
# dataload hook for env-staging (seqtoid-staging). Closes reconstitute held-gap (3):
# "no dataload-staging hook (chart taxonLoad did the load)".
#
# The load itself is CHART-OWNED: seqtoid-web runs the schema migration and the taxon-lineage
# reference-data load as PreSync-hook Jobs during the app-of-apps bootstrap sync (release-migrate
# sync-wave 0, release-taxon-load sync-wave 1). So this stage does not LOAD data -- it CONFIRMS
# those PreSync Jobs completed and the schema is current, failing closed otherwise (an env whose
# taxon-load did not finish comes up with empty reports/heatmaps and must NOT read as "ready").
#
# That confirm logic (find the Jobs by suffix, reap stale terminal-Failed Jobs so they cannot hang
# the wait, check schema-current directly via `chamber exec <svc> -- rails runner`) is identical for
# every seqtoid-web env and is already fully keyed on RECON_ENV / RECON_DEPLOY_NS in
# hooks/dataload-sandbox.sh. env-staging deploys the SAME chart into ns seqtoid-staging (RECON_ENV=
# staging -> NS defaults to seqtoid-staging), so we delegate to that shared implementation rather
# than duplicate its 160 lines. Fail-closed and idempotency are inherited unchanged.
#
# To hard-require taxon-load for staging (recommended -- a user-facing env must serve reports),
# 40-dataload / this env should run with RECON_REQUIRE_TAXON_LOAD=1.
set -euo pipefail
DIR="${BASH_SOURCE%/*}"

# 1. CONFIRM schema-current + reference data (the shared, env-generic logic). Not exec'd anymore -- we
#    return here and continue to the env-staging-specific seed steps below.
"${DIR}/dataload-sandbox.sh" "$@"

# 2. Seed the workflows bucket with the pipeline WDLs (a fresh bucket is empty -> first run NoSuchKey).
#    Shared, env-generic hook (driven by RECON_ENV/RECON_*) -- prod-preview reuses it too.
"${DIR}/seed-wdls.sh"

# 3. Seed the alpha-tester user rows so dev-Auth0 logins resolve to a local User (no-op unless
#    RECON_SEED_USERS_SRC_ENV is set). MUST come after the migrate/confirm above (needs the users table).
"${DIR}/seed-users.sh"

# 4. Load the FULL taxon lineage (blue/green) over the chart's fast SLICE, so a rebuilt env serves the whole
#    database (reports/heatmaps do not under-report taxa). Gated by RECON_TAXON_FULL_LOAD (default 1) and
#    idempotent (skips when the DB is already full -- e.g. a fast-tier spin that restored a full RECON_DB_
#    SNAPSHOT). MUST come after the confirm above (the chart slice load + schema must be in place first).
"${DIR}/full-taxon-load.sh"

echo "[dataload-staging] OK -- schema confirmed + WDLs seeded + users seeded + full taxon lineage loaded"
