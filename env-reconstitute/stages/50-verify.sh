#!/usr/bin/env bash
# Stage: verify. 'ready to go' must be PROVEN, not assumed. Reuse the platform-harness
# offline invariants plus a live smoke probe. A reconstitution that ends without a green
# verify is not a reconstitution -- it is a fresh outage.
set -euo pipefail
echo "[verify] env=${RECON_ENV} mode=${RECON_MODE}"

HARNESS="${RECON_ROOT}/../platform-harness/run.sh"
if [ -x "$HARNESS" ]; then
  echo "[verify] running platform-harness offline invariants"
  "$HARNESS" || { echo "REAL FAILURE: platform-harness invariants failed"; exit 1; }
else
  echo "[verify] platform-harness not found at $HARNESS -- skipping offline layer"
fi

if [ "${RECON_MODE}" = "apply" ]; then
  [ -n "${RECON_SMOKE_URL:-}" ] || { echo "REAL FAILURE: RECON_SMOKE_URL unset -- cannot prove ${RECON_ENV} is serving. Probe '/' (NOT /health_check, which bypasses host auth and lies)."; exit 1; }
  code=$(curl -s -o /dev/null -w "%{http_code}" "${RECON_SMOKE_URL}/" || echo 000)
  echo "[verify] GET ${RECON_SMOKE_URL}/ -> ${code}"
  case "$code" in 200|302|303) ;; *) echo "REAL FAILURE: ${RECON_ENV} not serving (HTTP ${code})"; exit 1;; esac
else
  if [ -n "${RECON_SMOKE_URL:-}" ]; then
    echo "[verify] plan: would run platform-harness + GET ${RECON_SMOKE_URL}/ (expect 200/302/303)"
  else
    echo "[verify] plan: platform-harness would run; NO smoke_url wired for '${RECON_ENV}' yet --"
    echo "[verify]       set ${RECON_ENV}.smoke_url in config/envs.conf before --apply (fails closed without it)"
  fi
fi
echo "[verify] OK"
