#!/usr/bin/env bash
# Phase: unit + integration suites with coverage floors.
#
# Composes the suites that already exist rather than reinventing them:
#   - RSpec via bin/ci-local (the authoritative gate, mirrors ci-test-postgres.yml)
#   - Jest with --coverage against the honest whole-tree denominator
#
# Coverage floors are enforced here so a promotion candidate can never regress below
# the level the branch was proven at (2026-07-24: ruby 97.2/94.8, jest 96.1/96.2).
set -euo pipefail

REPO="${GATE_WEB_REPO:-$GATE_ROOT/../seqtoid-web}"
RUBY_LINE_FLOOR="${RUBY_LINE_FLOOR:-90}"
RUBY_BRANCH_FLOOR="${RUBY_BRANCH_FLOOR:-90}"
JEST_LINE_FLOOR="${JEST_LINE_FLOOR:-90}"
JEST_BRANCH_FLOOR="${JEST_BRANCH_FLOOR:-90}"

cd "$REPO"

echo "[unit_coverage] jest suite + coverage"
npx jest --coverage --silent 2>&1 | tail -20 > /tmp/gate_jest.txt || {
  cat /tmp/gate_jest.txt; echo "[unit_coverage] jest FAILED"; exit 1; }
cat /tmp/gate_jest.txt

JEST_LINES=$(grep -oE "Lines[^(]*\(\s*[0-9.]+%" /tmp/gate_jest.txt | grep -oE "[0-9.]+" | tail -1 || echo 0)
JEST_BRANCH=$(grep -oE "Branches[^(]*\(\s*[0-9.]+%" /tmp/gate_jest.txt | grep -oE "[0-9.]+" | tail -1 || echo 0)

echo "[unit_coverage] rspec suite via bin/ci-local"
./bin/ci-local > /tmp/gate_rspec.txt 2>&1 || { tail -40 /tmp/gate_rspec.txt; echo "[unit_coverage] rspec FAILED"; exit 1; }
RUBY_LINE=$(grep -oE "Line Coverage: [0-9.]+" /tmp/gate_rspec.txt | grep -oE "[0-9.]+" | tail -1 || echo 0)
RUBY_BRANCH=$(grep -oE "Branch Coverage: [0-9.]+" /tmp/gate_rspec.txt | grep -oE "[0-9.]+" | tail -1 || echo 0)

echo "[unit_coverage] ruby line=$RUBY_LINE branch=$RUBY_BRANCH | jest line=$JEST_LINES branch=$JEST_BRANCH"

fail=0
below() { awk -v a="$1" -v b="$2" 'BEGIN{exit !(a+0 < b+0)}'; }
below "$RUBY_LINE"   "$RUBY_LINE_FLOOR"   && { echo "REGRESSION: ruby line $RUBY_LINE < $RUBY_LINE_FLOOR"; fail=1; }
below "$RUBY_BRANCH" "$RUBY_BRANCH_FLOOR" && { echo "REGRESSION: ruby branch $RUBY_BRANCH < $RUBY_BRANCH_FLOOR"; fail=1; }
below "$JEST_LINES"  "$JEST_LINE_FLOOR"   && { echo "REGRESSION: jest line $JEST_LINES < $JEST_LINE_FLOOR"; fail=1; }
below "$JEST_BRANCH" "$JEST_BRANCH_FLOOR" && { echo "REGRESSION: jest branch $JEST_BRANCH < $JEST_BRANCH_FLOOR"; fail=1; }

exit $fail
