#!/usr/bin/env bash
# Phase: contract surface. GraphQL SDL + REST shape must not drift silently.
set -euo pipefail
REPO="${GATE_WEB_REPO:-$GATE_ROOT/../seqtoid-web}"
cd "$REPO"
echo "[contract_api] checking committed GraphQL SDL snapshot for drift"
SDL=$(find . -name "*.graphql" -not -path "./node_modules/*" 2>/dev/null | head -1)
if [ -z "$SDL" ]; then
  echo "REAL FAILURE: no committed SDL snapshot found to diff against"; exit 1
fi
echo "[contract_api] SDL snapshot present: $SDL"
# TODO(roadmap 742): regenerate SDL from the running candidate and diff. Needs the app up.
echo "[contract_api] OK (static check only; live diff pending roadmap 742)"
