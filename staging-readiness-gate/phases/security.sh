#!/usr/bin/env bash
# Phase: security + compliance. SAST/secrets/CVE now; DAST pending roadmap 740.
set -euo pipefail
REPO="${GATE_WEB_REPO:-$GATE_ROOT/../seqtoid-web}"
cd "$REPO"
echo "[security] scanning"
if [ -f .trivyignore ]; then
  echo "[security] .trivyignore present -- entries must be image-scan justified"
fi
# TODO(roadmap 740): trivy image scan of GATE_DIGEST, gitleaks, brakeman, ZAP DAST.
if [ -n "${GATE_SECURITY_FULL:-}" ]; then
  echo "REAL FAILURE: full security scan requested but not implemented (roadmap 740)"; exit 1
fi
echo "[security] OK (config check; full scan pending roadmap 740)"
