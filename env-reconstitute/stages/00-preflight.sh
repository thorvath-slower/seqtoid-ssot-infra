#!/usr/bin/env bash
# Stage: preflight. Prove we CAN reconstitute before we start tearing anything down.
# A half-torn-down env because a tool was missing is the worst outcome.
set -euo pipefail
echo "[preflight] env=${RECON_ENV} mode=${RECON_MODE}"

need() { command -v "$1" >/dev/null || { echo "REAL FAILURE: required tool '$1' not found"; exit 1; }; }
need terraform
need kubectl
need aws
need helm

echo "[preflight] terraform $(terraform version | head -1 | awk '{print $2}')"
echo "[preflight] infra dir: ${RECON_INFRA_DIR}"
[ -d "${RECON_INFRA_DIR}/state-foundation/foundation" ] \
  || { echo "REAL FAILURE: foundation stack not found under ${RECON_INFRA_DIR}"; exit 1; }

# Never assume local apply works for every stack: the arm64 'Rosetta wall' means some
# heavy stacks (eks/template-provider) cannot apply on this host and must go via CI.
if [ "${RECON_MODE}" = "apply" ] && [ "${RECON_APPLY_VIA_CI:-0}" != "1" ]; then
  echo "[preflight] NOTE: local apply requested. Heavy stacks may need the CI apply path"
  echo "[preflight]       (set RECON_APPLY_VIA_CI=1 to dispatch those). Continuing."
fi
echo "[preflight] OK"
