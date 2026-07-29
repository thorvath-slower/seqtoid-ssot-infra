#!/usr/bin/env bash
# Stage: provision. Rebuild the stacks in FORWARD dependency order (foundation before
# consumers). Sizing/resilience come from the env (single_nat etc.) so dev != prod
# without any code fork -- env parity by parameter, not by copy.
set -euo pipefail
. "${RECON_ROOT}/lib/tiers.sh"
# Demo presentation layer (no-op unless RECON_DEMO=1) -- wraps the long terraform apply with a heartbeat.
. "${RECON_ROOT}/lib/demo.sh"
echo "[provision] env=${RECON_ENV} single_nat=${RECON_SINGLE_NAT} mode=${RECON_MODE} tier=${RECON_MODE_TIER:-full}"

# foundation (network / EKS / KMS / ECR / IAM), then data (Aurora + Redis), then app (the
# seqtoid-web IRSA role + samples bucket + Chamber/SSM config), then addons (platform addons via
# eks-blueprints-addons installed onto the foundation's cluster). app is pure AWS (no helm), so it
# runs before addons; the app WORKLOADS are deployed later by the bootstrap stage (Argo). The
# consumers/seqtoid-web stub stays OUT (a remote-state stub that creates nothing + has unwired vars).
# search (OpenSearch heatmap domain) sits in the PERSISTENT tier next to foundation: it needs only the
# foundation VPC/KMS, so it provisions right after foundation and before data. data no longer owns the
# domain (manage_opensearch=false, below); search does. (The fast/mode-B tier filter that SKIPS
# foundation+search on a re-spin is a separate lever; in the full/mode-A path they are created here.)
STACKS_FORWARD="state-foundation/foundation state-foundation/search state-foundation/data state-foundation/app state-foundation/addons state-foundation/workflows"

for stack in $STACKS_FORWARD; do
  # Fast/mode-B: leave the persistent tier (foundation, search) up. Re-apply it only on demand
  # (RECON_PERSIST_UPDATE=1) to land config changes -- otherwise skip it for speed (it is already live).
  if recon_skip_provision "$stack"; then
    echo "[provision] ${stack}: persistent tier kept up (mode=fast); set RECON_PERSIST_UPDATE=1 to re-apply"
    continue
  fi
  dir="${RECON_INFRA_DIR}/${stack}"
  [ -d "$dir" ] || { echo "[provision] ${stack}: no such stack dir -- skipping"; continue; }
  echo "[provision] ${stack}"
  ( cd "$dir"
    # Array, not a flat string: RECON_BACKEND_HCL is an absolute path that can contain a space
    # (e.g. ".../CSID - Refactor/..."), and an unquoted `$INIT_ARGS` would word-split it.
    INIT_ARGS=(-input=false -reconfigure)
    [ -n "${RECON_BACKEND_HCL:-}" ] && INIT_ARGS+=(-backend-config="${RECON_BACKEND_HCL}")
    if ! terraform init "${INIT_ARGS[@]}" >/tmp/recon_tf_init.log 2>&1; then
      echo "REAL FAILURE: init ${stack} (backend=${RECON_BACKEND_HCL:-stack-default})"
      tail -25 /tmp/recon_tf_init.log | sed 's/^/  | /'
      exit 1
    fi
    terraform workspace select "${RECON_ENV}" 2>/dev/null || terraform workspace new "${RECON_ENV}" 2>/dev/null || true
    # Pass each stack ONLY the vars it declares (terraform errors on an undeclared -var). environment
    # is common; foundation owns single_nat/vpc_cidr/create_github_oidc; foundation+addons take name_prefix.
    ARGS="-input=false -var=environment=${RECON_ENV}"
    case "$stack" in
      state-foundation/foundation)
        ARGS="${ARGS} -var=single_nat_gateway=${RECON_SINGLE_NAT} -var=create_github_oidc_provider=${RECON_CREATE_GITHUB_OIDC:-true}"
        [ -n "${RECON_VPC_CIDR:-}" ]    && ARGS="${ARGS} -var=vpc_cidr=${RECON_VPC_CIDR}"
        [ -n "${RECON_NAME_PREFIX:-}" ] && ARGS="${ARGS} -var=name_prefix=${RECON_NAME_PREFIX}"
        ;;
      state-foundation/data)
        [ -n "${RECON_NAME_PREFIX:-}" ] && ARGS="${ARGS} -var=name_prefix=${RECON_NAME_PREFIX}"
        # The OpenSearch heatmap domain was split out to the `search` stack; data must NOT try to own it
        # (else it would recreate a second domain of the same name). Reconstitute always pairs data+search.
        ARGS="${ARGS} -var=manage_opensearch=false"
        # Optimization lever #1 (data-with-data): restore Aurora FROM a data-carrying snapshot instead of
        # creating an empty cluster + re-running the ~32m taxon-load import. When set, the data stack's
        # db_snapshot_identifier makes RDS restore the cluster with its rows; the taxon-load PreSync hook
        # then finds the rows present and skips gracefully (load_slice_if_needed), so it no longer blocks
        # the web-pod deploy. Blank -> unchanged from-scratch behavior (empty cluster, migrate builds schema).
        [ -n "${RECON_DB_SNAPSHOT:-}" ] && ARGS="${ARGS} -var=db_snapshot_identifier=${RECON_DB_SNAPSHOT}"
        ;;
      state-foundation/search | state-foundation/addons | state-foundation/app)
        [ -n "${RECON_NAME_PREFIX:-}" ] && ARGS="${ARGS} -var=name_prefix=${RECON_NAME_PREFIX}"
        ;;
      state-foundation/workflows)
        [ -n "${RECON_NAME_PREFIX:-}" ] && ARGS="${ARGS} -var=name_prefix=${RECON_NAME_PREFIX}"
        # deployment_environment isolates the swipe app_name + aligner queues from a live legacy
        # idseq-swipe-<env> sharing the account (blank -> the stack falls back to environment).
        [ -n "${RECON_DEPLOYMENT_ENVIRONMENT:-}" ] && ARGS="${ARGS} -var=deployment_environment=${RECON_DEPLOYMENT_ENVIRONMENT}"
        ;;
    esac
    if [ "${RECON_MODE}" = "apply" ]; then
      if [ "${RECON_APPLY_VIA_CI:-0}" = "1" ]; then
        echo "[provision] dispatching apply for ${stack} to CI (Rosetta wall)"
        "${RECON_ROOT}/lib/ci-apply.sh" "${stack}" "${RECON_ENV}" || { echo "REAL FAILURE: CI apply ${stack}"; exit 1; }
      else
        # In demo mode this streams to a per-stack log and prints an elapsed + resource-count heartbeat;
        # otherwise it runs the apply raw (identical to before). $ARGS is intentionally word-split.
        run_with_heartbeat "apply ${stack##*/}" "/tmp/recon_tf_apply_${stack##*/}.log" \
          -- terraform apply -auto-approve $ARGS || { echo "REAL FAILURE: apply ${stack}"; exit 1; }
      fi
    else
      terraform plan $ARGS | tail -6 || { echo "REAL FAILURE: plan ${stack}"; exit 1; }
    fi
  ) || exit 1
done
echo "[provision] OK (${RECON_MODE})"
