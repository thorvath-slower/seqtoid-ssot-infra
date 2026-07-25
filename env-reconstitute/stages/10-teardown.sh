#!/usr/bin/env bash
# Stage: teardown. Destroy the env's stacks in REVERSE dependency order (consumers before
# foundation) so nothing is orphaned. Plan-only unless --apply.
set -euo pipefail
echo "[teardown] env=${RECON_ENV} mode=${RECON_MODE}"

# Consumers depend on the foundation, so they come down first.
# Foundation only (mirrors provision). consumers/seqtoid-web is a stub that creates nothing; re-add
# it here (before foundation) once it manages real infra.
STACKS_REVERSE="state-foundation/foundation"

for stack in $STACKS_REVERSE; do
  dir="${RECON_INFRA_DIR}/${stack}"
  [ -d "$dir" ] || { echo "[teardown] ${stack}: no such stack dir -- skipping"; continue; }
  echo "[teardown] ${stack}"
  ( cd "$dir"
    # Array, not a flat string: the backend path may contain a space; unquoted word-splitting breaks init.
    INIT_ARGS=(-input=false -reconfigure)
    [ -n "${RECON_BACKEND_HCL:-}" ] && INIT_ARGS+=(-backend-config="${RECON_BACKEND_HCL}")
    if ! terraform init "${INIT_ARGS[@]}" >/tmp/recon_tf_init.log 2>&1; then
      echo "REAL FAILURE: init ${stack} (backend=${RECON_BACKEND_HCL:-stack-default})"
      tail -25 /tmp/recon_tf_init.log | sed 's/^/  | /'
      exit 1
    fi
    terraform workspace select "${RECON_ENV}" 2>/dev/null || terraform workspace new "${RECON_ENV}" 2>/dev/null || true
    if [ "${RECON_MODE}" = "apply" ]; then
      terraform destroy -input=false -auto-approve -var="environment=${RECON_ENV}" \
        || { echo "REAL FAILURE: destroy ${stack}"; exit 1; }
    else
      terraform plan -destroy -input=false -var="environment=${RECON_ENV}" \
        | tail -5 || { echo "REAL FAILURE: destroy-plan ${stack}"; exit 1; }
    fi
  ) || exit 1
done
echo "[teardown] OK (${RECON_MODE})"
