#!/usr/bin/env bash
# Phase: schema migration and REVERSIBILITY (roadmap 736).
#
# A migration that applies cleanly but cannot roll back is a one-way door: if the
# candidate is bad after cutover, you cannot go back without data surgery. Staging is
# the last place to discover that, so this phase asserts BOTH directions.
#
# What it proves:
#   1. every pending migration applies to a schema-loaded DB
#   2. each newly-applied migration can be rolled back and re-applied (down/up)
#   3. the resulting schema matches the committed schema file (no drift)
#   4. no migration is destructive-without-declaration (drop/rename detection)
#
# Irreversible migrations are NOT automatically a failure -- sometimes they are correct
# and deliberate. They fail unless explicitly declared in config/irreversible.txt, which
# forces the decision to be conscious and reviewed rather than discovered in prod.
set -euo pipefail

CONTAINER="${GATE_TEST_CONTAINER:-ci-shell}"
TEN="${GATE_TEST_ENV_NUMBER:-1}"
GATE_ROOT="${GATE_ROOT:-$(cd "$(dirname "$0")/.." && pwd)}"
DECLARED="${GATE_ROOT}/config/irreversible-migrations.txt"

fail() { echo "REAL FAILURE: $*"; exit 1; }
run_in() { docker exec "$CONTAINER" bash -lc "cd /app && $1"; }

echo "[migration] container=$CONTAINER db=idseq_test${TEN}"

docker ps --filter "name=^${CONTAINER}$" --format '{{.Names}}' | grep -q "$CONTAINER" \
  || fail "test container '$CONTAINER' is not running"

# --- 1. pending migrations apply ------------------------------------------------
echo "[migration] applying pending migrations"
PENDING=$(run_in "RAILS_ENV=test TEST_ENV_NUMBER=${TEN} bin/rails runner '
  ctx = ActiveRecord::Base.connection.migration_context
  puts ctx.needs_migration? ? ctx.migrations.map(&:version).last(50).join(\",\") : \"\"
' 2>/dev/null | tail -1" || true)

run_in "RAILS_ENV=test TEST_ENV_NUMBER=${TEN} bin/rails db:migrate" >/dev/null \
  || fail "db:migrate failed -- migrations do not apply cleanly"
echo "[migration] migrations applied"

# --- 2. reversibility: roll the most recent migration down and back up ----------
# Only meaningful when this candidate actually introduces a migration.
LATEST=$(run_in "RAILS_ENV=test TEST_ENV_NUMBER=${TEN} bin/rails runner '
  puts ActiveRecord::Base.connection.migration_context.current_version
' 2>/dev/null | tail -1" || echo "")
echo "[migration] current schema version: ${LATEST:-unknown}"

NEW_MIGRATIONS=$(cd "${GATE_WEB_REPO:-/nonexistent}" 2>/dev/null && \
  git diff --name-only --diff-filter=A "${GATE_BASE_REF:-main}"...HEAD -- db/migrate 2>/dev/null | wc -l | tr -d ' ' || echo 0)
echo "[migration] migrations added by this candidate: ${NEW_MIGRATIONS}"

if [ "${NEW_MIGRATIONS}" -gt 0 ]; then
  echo "[migration] testing reversibility (rollback ${NEW_MIGRATIONS} step(s) then re-apply)"
  if ! run_in "RAILS_ENV=test TEST_ENV_NUMBER=${TEN} bin/rails db:rollback STEP=${NEW_MIGRATIONS}" >/dev/null 2>&1; then
    if [ -f "$DECLARED" ] && grep -q "^${LATEST}" "$DECLARED"; then
      echo "[migration] rollback refused, but ${LATEST} is DECLARED irreversible -- accepted"
    else
      fail "migration ${LATEST} cannot be rolled back and is not declared irreversible.
Declare it in config/irreversible-migrations.txt (with a reason) if that is intentional --
an undeclared one-way migration means a bad cutover cannot be reversed."
    fi
  else
    run_in "RAILS_ENV=test TEST_ENV_NUMBER=${TEN} bin/rails db:migrate" >/dev/null \
      || fail "re-applying migrations after rollback failed -- migration is not idempotent"
    echo "[migration] reversibility OK (down + up clean)"
  fi
else
  echo "[migration] no new migrations in this candidate -- reversibility check not applicable"
fi

# --- 3. schema drift -------------------------------------------------------------
# A migration that doesn't update schema.rb (or a hand-edited schema) is a real defect.
# But this check is ONLY meaningful when the DB was freshly loaded from the COMMITTED
# schema in this same environment -- then `db:migrate` should be a no-op and re-dumping
# schema.rb should reproduce the committed file. Run against a stale or differently-seeded
# DB (like an ad-hoc dev container), the re-dump reflects the DB's history and the runner's
# Rails/MySQL dump quirks (Schema[7.0] vs [7.2], utf8 vs utf8mb3, datetime precision,
# env-var interpolations in column defaults) -- none of which is candidate drift.
#
# So it is GATED on GATE_SCHEMA_BASELINE_CLEAN=1, which the caller sets only when it has
# just done `db:schema:load` from the committed schema (real CI does; the deploy PreSync
# migrate Job does). Absent that guarantee we SKIP -- a skip is honest; a false failure
# trains people to ignore the gate.
SCHEMA_FILE=$(ls "${GATE_WEB_REPO:-/nonexistent}"/db/schema.rb "${GATE_WEB_REPO:-/nonexistent}"/db/structure.sql 2>/dev/null | head -1 || true)
if [ "${GATE_SCHEMA_BASELINE_CLEAN:-0}" != "1" ]; then
  echo "[migration] schema-drift check SKIPPED (GATE_SCHEMA_BASELINE_CLEAN!=1: DB not proven schema-loaded in this env)."
elif [ -z "$SCHEMA_FILE" ]; then
  echo "[migration] no schema.rb/structure.sql found -- skipping drift check"
else
  echo "[migration] checking committed schema for drift (normalized)"
  norm() { sed -E -e 's/ActiveRecord::Schema\[[0-9.]+\]/ActiveRecord::Schema[VER]/' -e 's/utf8mb3/utf8/g' -e 's/#\{[^}]*\}//g'; }
  REL="${SCHEMA_FILE#"$GATE_WEB_REPO"/}"
  committed="$(git -C "$GATE_WEB_REPO" show "HEAD:${REL}" 2>/dev/null || true)"
  if [ -z "$committed" ]; then
    echo "[migration] committed schema not resolvable from git -- skipping drift check"
  else
    DIFF=$(diff <(printf '%s\n' "$committed" | norm) <(norm < "$SCHEMA_FILE") || true)
    # always restore the working tree first -- the re-dump must never be left behind
    git -C "$GATE_WEB_REPO" checkout -- "$REL" 2>/dev/null || true
    if [ -n "$DIFF" ]; then
      echo "$DIFF" | head -40
      fail "schema drift: db:migrate produced a schema.rb that differs structurally from the committed one (dump-environment noise already normalized out)."
    fi
    echo "[migration] no schema drift"
  fi
fi
# belt-and-suspenders: never leave schema.rb dirty regardless of path above
[ -n "$SCHEMA_FILE" ] && git -C "$GATE_WEB_REPO" checkout -- "${SCHEMA_FILE#"$GATE_WEB_REPO"/}" 2>/dev/null || true

# --- 4. undeclared destructive DDL ------------------------------------------------
# drop_table / remove_column / rename_column are data-destroying. They are allowed, but
# must be declared, so a reviewer consciously accepts the data loss.
if [ "${NEW_MIGRATIONS}" -gt 0 ] && [ -n "${GATE_WEB_REPO:-}" ]; then
  echo "[migration] scanning new migrations for destructive DDL"
  DESTRUCTIVE=$(cd "$GATE_WEB_REPO" && \
    git diff --diff-filter=A "${GATE_BASE_REF:-main}"...HEAD -- db/migrate 2>/dev/null | \
    grep -nE "^\+.*(drop_table|remove_column|rename_column|rename_table|change_column\b)" || true)
  if [ -n "$DESTRUCTIVE" ]; then
    if [ -f "$DECLARED" ] && grep -q "^destructive-ok" "$DECLARED"; then
      echo "[migration] destructive DDL present but declared -- accepted"
    else
      echo "$DESTRUCTIVE"
      fail "new migration contains destructive DDL that is not declared.
Add a 'destructive-ok <version> <reason>' line to config/irreversible-migrations.txt to
accept the data loss consciously."
    fi
  fi
  echo "[migration] no undeclared destructive DDL"
fi

echo "[migration] OK"
