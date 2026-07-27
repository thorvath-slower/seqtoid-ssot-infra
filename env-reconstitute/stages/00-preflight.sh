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

# Bucket-name collision guard. Reconstituting into a fresh account is the one time an S3 create-name
# that omits the account id becomes a hard failure (bucket-name taken), and it fails DURING provision
# -- after teardown -- which is the worst place. Catch it here, before we touch anything. Static
# terraform audit; runs in both plan and apply. Fails closed only on a real collision (bare literal).
CHECK="${RECON_ROOT}/preflight/check-bucket-naming.sh"
if [ -x "$CHECK" ]; then
  echo "[preflight] auditing S3 bucket naming for cross-account uniqueness"
  if "$CHECK" >/tmp/recon_bucketcheck.log 2>&1; then
    grep -E "^bucket-naming audit|RESULT" /tmp/recon_bucketcheck.log | sed 's/^/[preflight]   /' || true
  else
    echo "REAL FAILURE: bucket-naming audit found a cross-account collision risk:"
    grep -E "FAIL|RESULT" /tmp/recon_bucketcheck.log | sed 's/^/  /'
    exit 1
  fi
else
  echo "[preflight] bucket-naming check absent -- skipping (expected preflight/check-bucket-naming.sh)"
fi

# LIVE name-collision guard. Proves no resource NAME this env's build would CREATE already exists in
# the target account -- essential when building fresh into a NON-empty account (sandbox: dead legacy +
# support page; prod-preview: the prod account). Queries AWS read-only; self-skips with no creds
# (offline plan), fails closed on a real clash. Same catch-before-teardown placement as above.
NCHECK="${RECON_ROOT}/preflight/check-name-collisions.sh"
if [ "${RECON_MODE_TIER:-full}" = "fast" ]; then
  # Fast/mode-B intentionally builds into a NON-empty env: the persistent tier (EKS cluster, OpenSearch
  # domain) is kept up BY DESIGN, and the ephemeral resources from the prior spin still exist here (they
  # are torn down + recycled next), all namespaced to this env. The live-collision guard is a
  # from-scratch (mode-A) check, so it does not apply -- skip it. (The static cross-account bucket-naming
  # audit above still runs; it is about bare-literal names, valid in any mode.)
  echo "[preflight] mode=fast -- skipping live name-collision guard (persistent tier + recycled ephemeral are expected)"
elif [ -x "$NCHECK" ]; then
  echo "[preflight] auditing live name collisions for '${RECON_ENV}'"
  if "$NCHECK" "${RECON_ENV}" >/tmp/recon_namecheck.log 2>&1; then
    grep -E "^name-collision: RESULT|SKIPPED" /tmp/recon_namecheck.log | sed 's/^/[preflight]   /' || true
  else
    echo "REAL FAILURE: a resource name '${RECON_ENV}' would create already exists in the target account:"
    grep -E "TAKEN|OVERLAP|RESULT|FAILURE" /tmp/recon_namecheck.log | sed 's/^/  /'
    exit 1
  fi
else
  echo "[preflight] name-collision check absent -- skipping (expected preflight/check-name-collisions.sh)"
fi
echo "[preflight] OK"
