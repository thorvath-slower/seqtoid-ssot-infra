#!/usr/bin/env bash
# Phase: boot + config parity. Catches the class of defect that silently killed a dev
# deploy before (OpensearchCircuit NameError in an initializer -> no boot -> migrate
# hook failed silently). A container that cannot boot must fail loudly here.
set -euo pipefail
: "${GATE_TARGET_ENV:?}"
REPO="${GATE_WEB_REPO:-$GATE_ROOT/../seqtoid-web}"
echo "[boot_config] env=$GATE_TARGET_ENV"

# Every key the app requires at boot. Missing key = REAL failure, never a warning.
REQUIRED_KEYS="DB_HOST DB_USERNAME RAILS_ENV REDIS_URL AWS_REGION"
missing=""
for k in $REQUIRED_KEYS; do
  eval "v=\${$k:-}"
  [ -z "$v" ] && missing="$missing $k"
done
if [ -n "$missing" ]; then
  echo "REAL FAILURE: required config keys absent:$missing"; exit 1
fi
echo "[boot_config] all required keys present"

# Probe '/' not '/health_check' -- health_check bypasses host auth and returns 200
# while the app is actually 403ing, so it lies about readiness.
if [ -n "${GATE_BOOT_URL:-}" ]; then
  code=$(curl -s -o /dev/null -w "%{http_code}" "$GATE_BOOT_URL/" || echo 000)
  echo "[boot_config] GET $GATE_BOOT_URL/ -> $code"
  case "$code" in 200|302|303) ;; *) echo "REAL FAILURE: app root returned $code"; exit 1 ;; esac
fi
echo "[boot_config] OK"
