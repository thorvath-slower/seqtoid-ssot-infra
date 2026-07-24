#!/usr/bin/env bash
# Phase: security and compliance. Mirrors the repo's own security-scan.yml gating posture
# so the gate agrees with what CI already enforces, rather than inventing a new bar:
#   * gitleaks  -- secret scan, HARD-FAIL on any finding.
#   * brakeman  -- Rails static analysis, two stages, both HARD-FAIL:
#       w3 (high confidence) with an empty baseline, and w2 (medium) against the committed
#       config/brakeman.ignore so only NEWLY-introduced medium findings fail.
#   * trivy fs  -- dependency CVE scan. REPORT-ONLY by default (GATE_TRIVY_STRICT=1 to gate),
#       matching CI's current stance while the inherited-CVE baseline is being cleared; the
#       count is always surfaced so it can be ratcheted.
# A required tool that is absent is a REAL failure -- a skipped security scan must never
# be mistaken for a clean one. (DAST against the running dark color is a separate live phase.)
set -euo pipefail

REPO="${GATE_WEB_REPO:-$GATE_ROOT/../seqtoid-web}"
cd "$REPO"
fail() { echo "REAL FAILURE: $*"; exit 1; }
need() { command -v "$1" >/dev/null || fail "required security tool '$1' not found"; }

# --- 1. secrets: gitleaks -------------------------------------------------------
need gitleaks
echo "[security] gitleaks (secret scan, hard-fail)"
GL_CFG=""; [ -f .gitleaks.toml ] && GL_CFG="-c .gitleaks.toml"
# Scan the candidate's SOURCE, excluding vendored/generated trees (node_modules,
# app/assets/dist minified bundles, vendor, coverage) -- secrets there are third-party or
# generated, not the candidate's. Slow on a large source tree, but the phase has a generous
# overnight budget. Override the roots with GATE_SECRET_SCAN_PATHS.
# gitleaks `dir` takes ONE source path (default '.'). --max-target-megabytes skips the huge
# generated/runtime files (minified bundles, coverage dumps, logs) that otherwise dominate
# the scan; the .gitleaks.toml allowlist covers known test fixtures. Intended target is a
# clean checkout / the image's source (no docker/log/coverage cruft).
SCAN_PATH="${GATE_SECRET_SCAN_PATH:-.}"
gitleaks dir "$SCAN_PATH" $GL_CFG --max-target-megabytes 3 --redact --no-banner --exit-code 1 \
  || fail "gitleaks found secret(s) in the candidate source"
echo "[security] gitleaks clean"

# --- 2. Rails static analysis: brakeman ----------------------------------------
# Prefer the bundle's pinned brakeman; fall back to a standalone binary.
BRAKEMAN="brakeman"
if [ -f Gemfile ] && bundle exec brakeman --version >/dev/null 2>&1; then BRAKEMAN="bundle exec brakeman"; fi
command -v brakeman >/dev/null || bundle exec brakeman --version >/dev/null 2>&1 || fail "brakeman not available"
echo "[security] brakeman w3 (high confidence, empty baseline, hard-fail)"
$BRAKEMAN --no-pager -w3 -z -q || fail "brakeman reported high-confidence finding(s)"
if [ -f config/brakeman.ignore ]; then
  echo "[security] brakeman w2 (medium, baseline config/brakeman.ignore, only NEW fail)"
  $BRAKEMAN --no-pager -w2 -i config/brakeman.ignore -z -q || fail "brakeman reported NEW medium-confidence finding(s)"
else
  echo "[security] no config/brakeman.ignore baseline -- running w2 with empty baseline"
  $BRAKEMAN --no-pager -w2 -z -q || fail "brakeman reported medium-confidence finding(s)"
fi
echo "[security] brakeman clean"

# --- 3. dependency CVEs: trivy fs ----------------------------------------------
if command -v trivy >/dev/null; then
  STRICT="${GATE_TRIVY_STRICT:-0}"; EXIT="0"; [ "$STRICT" = "1" ] && EXIT="1"
  echo "[security] trivy fs (HIGH,CRITICAL; strict=${STRICT})"
  set +e
  trivy fs --scanners vuln --severity HIGH,CRITICAL --ignore-unfixed --no-progress \
    --exit-code "$EXIT" . | tee /tmp/gate_trivy.txt
  rc=${PIPESTATUS[0]}
  set -e
  COUNT=$(grep -cE "HIGH|CRITICAL" /tmp/gate_trivy.txt 2>/dev/null || echo 0)
  echo "[security] trivy HIGH/CRITICAL findings (report): ${COUNT}"
  if [ "$STRICT" = "1" ] && [ "$rc" != "0" ]; then fail "trivy found HIGH/CRITICAL CVEs (strict mode)"; fi
else
  echo "[security] trivy absent -- dependency CVE scan skipped (install trivy to enable)"
fi

echo "[security] OK"
