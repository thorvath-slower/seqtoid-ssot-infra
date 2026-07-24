#!/usr/bin/env bash
# Phase: cross-component integration (roadmap 736).
#
# The defect class unit tests structurally cannot catch: the app is correct, each
# dependency is correct, but the WIRING between them is wrong. Real examples from this
# platform that only a cross-component check would have caught:
#   - OpensearchCircuit NameError in an initializer -> container never booted, and the
#     migrate hook failed silently (roadmap 274/roadmap 607/roadmap 608)
#   - a non-root appuser with no writable HOME -> the aws CLI died at runtime (roadmap 675)
#   - vendored AWS SDK ES5/6 skew -> S3 uploads silently no-oped (roadmap 47)
#
# Every check asserts a REAL round trip through a live dependency. Nothing is mocked:
# a mocked integration test proves nothing about wiring.
set -euo pipefail

CONTAINER="${GATE_TEST_CONTAINER:-ci-shell}"
TEN="${GATE_TEST_ENV_NUMBER:-1}"

fail() { echo "REAL FAILURE: $*"; exit 1; }
run_in() { docker exec "$CONTAINER" bash -lc "cd /app && $1"; }

echo "[integration_suite] container=$CONTAINER db=idseq_test${TEN}"

# --- 0. the harness itself must be live, or this phase proves nothing -----------
docker ps --filter "name=^${CONTAINER}$" --format '{{.Names}}' | grep -q "$CONTAINER" \
  || fail "test container '$CONTAINER' is not running; integration checks cannot run"

# --- 1. MySQL round trip -------------------------------------------------------
echo "[integration_suite] MySQL: connect + version + read-back"
run_in "RAILS_ENV=test TEST_ENV_NUMBER=${TEN} bin/rails runner '
  ActiveRecord::Base.connection.execute(\"SELECT 1\")
  v = ActiveRecord::Base.connection.select_value(\"SELECT VERSION()\")
  abort(\"mysql 8 required, got #{v}\") unless v.to_s.start_with?(\"8.\")
  puts \"mysql ok #{v}\"
'" || fail "MySQL round trip failed (app requires MySQL 8 for ROW_NUMBER)"

# --- 2. Redis round trip -------------------------------------------------------
echo "[integration_suite] Redis: set/get round trip"
run_in "RAILS_ENV=test bin/rails runner '
  require \"redis\"
  r = Redis.new(url: ENV.fetch(\"REDIS_URL\"))
  k = \"gate:integration:#{Process.pid}\"
  r.set(k, \"ok\", ex: 60)
  abort(\"redis read-back mismatch\") unless r.get(k) == \"ok\"
  r.del(k); puts \"redis ok\"
'" || fail "Redis round trip failed"

# --- 3. Initializer / eager-load integrity -------------------------------------
# Catches the OpensearchCircuit-class defect: a constant that blows up only when the
# full app tree is eager-loaded, which lazy dev boots never surface.
echo "[integration_suite] eager-load the whole app (initializer integrity)"
run_in "RAILS_ENV=test bin/rails runner '
  Rails.application.eager_load!
  puts \"eager load ok\"
'" || fail "eager load failed -- an initializer or constant is broken (see roadmap 274/roadmap 607/roadmap 608)"

# --- 4. Model <-> schema agreement ---------------------------------------------
echo "[integration_suite] schema agreement (no pending migrations)"
run_in "RAILS_ENV=test TEST_ENV_NUMBER=${TEN} bin/rails runner '
  begin
    ActiveRecord::Migration.check_all_pending!
  rescue => e
    abort(\"pending migrations: #{e.message}\")
  end
  puts \"schema ok\"
'" || fail "schema does not match migrations"

# --- 5. Shell-out dependencies exist -------------------------------------------
# The app shells out to the aws CLI; a missing binary or unwritable HOME is a runtime
# defect no unit test sees (roadmap 675, the awscli requirements pin).
echo "[integration_suite] shell-out deps (aws CLI + writable HOME)"
# NOTE: GATE_TEST_CONTAINER must be running the CANDIDATE IMAGE. Pointing this phase at
# a bare toolchain container will correctly fail here -- the candidate image pins awscli
# in requirements.txt (the awscli requirements pin), a bare ruby image does not.
run_in "command -v aws >/dev/null || { echo 'aws CLI absent'; exit 1; }
        test -w \"\$HOME\" || { echo \"HOME=\$HOME not writable\"; exit 1; }
        echo 'shell-out deps ok'" \
  || fail "aws CLI missing or HOME not writable in '$CONTAINER'. Either the candidate image
regressed (see roadmap 675 appuser-HOME and the awscli requirements pin awscli pin), or GATE_TEST_CONTAINER is
pointed at a toolchain container rather than the candidate image."

# --- 6. OpenSearch (asserted only when wired) ----------------------------------
if [ -n "${GATE_OPENSEARCH_URL:-}" ]; then
  echo "[integration_suite] OpenSearch: cluster health"
  code=$(curl -s -o /tmp/os_health.json -w "%{http_code}" "${GATE_OPENSEARCH_URL}/_cluster/health" || echo 000)
  [ "$code" = "200" ] || fail "OpenSearch health returned $code"
  grep -qE '"status"[[:space:]]*:[[:space:]]*"(green|yellow)"' /tmp/os_health.json \
    || fail "OpenSearch cluster is red: $(cat /tmp/os_health.json)"
  echo "[integration_suite] opensearch ok"
else
  echo "[integration_suite] OpenSearch not wired (GATE_OPENSEARCH_URL unset) -- skipping"
fi

# --- 7. S3 round trip (asserted only when wired) -------------------------------
if [ -n "${GATE_S3_BUCKET:-}" ]; then
  echo "[integration_suite] S3: put/get/delete round trip"
  key="gate-integration/$(date +%s).txt"
  run_in "echo gate-ok > /tmp/gate_s3.txt &&
          aws s3 cp /tmp/gate_s3.txt s3://${GATE_S3_BUCKET}/${key} >/dev/null &&
          aws s3 cp s3://${GATE_S3_BUCKET}/${key} /tmp/gate_s3_back.txt >/dev/null &&
          grep -q gate-ok /tmp/gate_s3_back.txt &&
          aws s3 rm s3://${GATE_S3_BUCKET}/${key} >/dev/null &&
          echo 's3 ok'" \
    || fail "S3 round trip failed -- uploads can fail SILENTLY, see roadmap 47"
else
  echo "[integration_suite] S3 not wired (GATE_S3_BUCKET unset) -- skipping"
fi

echo "[integration_suite] OK"
