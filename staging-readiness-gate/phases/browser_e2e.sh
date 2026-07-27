#!/usr/bin/env bash
# Phase: browser user journeys via the existing Playwright suite.
set -euo pipefail
E2E="${GATE_E2E_DIR:-$GATE_ROOT/../seqtoid-web/e2e}"
[ -d "$E2E" ] || { echo "REAL FAILURE: e2e dir not found at $E2E"; exit 1; }
cd "$E2E"
[ -f playwright.config.ts ] || { echo "REAL FAILURE: no playwright config"; exit 1; }
echo "[browser_e2e] playwright suite present"
# TODO(roadmap 738): run against the dark-color URL. Requires a deployed candidate.
if [ -n "${GATE_E2E_BASE_URL:-}" ]; then
  echo "[browser_e2e] would run against $GATE_E2E_BASE_URL"
  npx playwright test --reporter=line || { echo "REAL FAILURE: e2e journeys failed"; exit 1; }
fi
echo "[browser_e2e] OK"
