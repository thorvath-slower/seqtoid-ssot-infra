#!/usr/bin/env bash
# Stage: verify. 'ready to go' must be PROVEN, not assumed. Reuse the platform-harness
# offline invariants plus a live smoke probe. A reconstitution that ends without a green
# verify is not a reconstitution -- it is a fresh outage.
set -euo pipefail
. "${RECON_ROOT}/lib/demo.sh"
echo "[verify] env=${RECON_ENV} mode=${RECON_MODE}"

HARNESS="${RECON_ROOT}/../platform-harness/run.sh"
# The platform-harness is a CI-style code-cleanliness sweep (checkov, gitleaks, tf-fmt, chart + cross-repo
# parity) -- valuable for a real reconstitute, but it is MINUTES of scanning that has nothing to do with
# whether the DEPLOYED env is healthy, and it gates the live-endpoint probe below. Skip it in --demo (or
# with RECON_SKIP_HARNESS=1) so verify goes straight to the endpoint proof; full/real runs still run it.
if demo_on || [ "${RECON_SKIP_HARNESS:-0}" = "1" ]; then
  echo "[verify] skipping platform-harness offline sweep (demo/skip mode) -- verifying the live endpoint only"
elif [ -x "$HARNESS" ]; then
  echo "[verify] running platform-harness offline invariants"
  "$HARNESS" || { echo "REAL FAILURE: platform-harness invariants failed"; exit 1; }
else
  echo "[verify] platform-harness not found at $HARNESS -- skipping offline layer"
fi

if [ "${RECON_MODE}" = "apply" ]; then
  [ -n "${RECON_SMOKE_URL:-}" ] || { echo "REAL FAILURE: RECON_SMOKE_URL unset -- cannot prove ${RECON_ENV} is serving. Probe '/' (NOT /health_check, which bypasses host auth and lies)."; exit 1; }
  demo_milestone "probing the live endpoint: GET ${RECON_SMOKE_URL}/"
  # Retry a WARMING endpoint: right after a rebuild the ALB targets / DNS can take a minute to settle, so a
  # single probe may catch a transient 5xx. Poll up to RECON_SMOKE_RETRIES (default 12) x 10s until healthy.
  code=000
  for _i in $(seq 1 "${RECON_SMOKE_RETRIES:-12}"); do
    code=$(curl -s -o /dev/null -w "%{http_code}" "${RECON_SMOKE_URL}/" || echo 000)
    case "$code" in 200|302|303) break ;; esac
    demo_on && printf '     %s. endpoint warming (HTTP %s) -- retrying%s\n' "${_D_DIM}" "$code" "${_D_0}"
    sleep 10
  done
  echo "[verify] GET ${RECON_SMOKE_URL}/ -> ${code}"
  case "$code" in 200|302|303) demo_ok "endpoint serving (HTTP ${code})" ;; *) echo "REAL FAILURE: ${RECON_ENV} not serving (HTTP ${code})"; exit 1;; esac
else
  if [ -n "${RECON_SMOKE_URL:-}" ]; then
    echo "[verify] plan: would run platform-harness + GET ${RECON_SMOKE_URL}/ (expect 200/302/303)"
  else
    echo "[verify] plan: platform-harness would run; NO smoke_url wired for '${RECON_ENV}' yet --"
    echo "[verify]       set ${RECON_ENV}.smoke_url in config/envs.conf before --apply (fails closed without it)"
  fi
fi
echo "[verify] OK"
