#!/usr/bin/env bash
# Stage: cluster bootstrap. The foundation gives us an empty EKS cluster; this brings it
# to life -- the Argo app-of-apps that syncs every workload. Idempotent (Argo reconciles).
set -euo pipefail
echo "[bootstrap] env=${RECON_ENV} mode=${RECON_MODE}"

# Resolve the app-of-apps root manifest. reconstitute.sh has already populated
# RECON_APPOFAPPS_MANIFEST from config/envs.conf (<env>.appofapps_manifest), overridable by the
# env var. The path may be absolute or workspace-relative (resolved against RECON_WORKSPACE, the
# common parent of the sibling repos -- the manifest lives in cypherid-web-infra, a sibling repo).
APPOFAPPS="${RECON_APPOFAPPS_MANIFEST:-}"
if [ -n "$APPOFAPPS" ]; then
  case "$APPOFAPPS" in
    /*) ;;                                        # absolute -- use as-is
    *) APPOFAPPS="${RECON_WORKSPACE:-$(pwd)}/${APPOFAPPS}" ;;
  esac
fi

if [ "${RECON_MODE}" != "apply" ]; then
  if [ -z "${RECON_APPOFAPPS_MANIFEST:-}" ]; then
    echo "[bootstrap] plan: no app-of-apps root wired for '${RECON_ENV}' yet -- would apply the"
    echo "[bootstrap]       Argo root over deploy/argocd/apps/${RECON_ENV} once it is stood up"
    echo "[bootstrap]       (dev is wired; staging/prod tracked in roadmap 493; support: create apps/support)."
  else
    echo "[bootstrap] plan: would apply ${APPOFAPPS}"
    [ -f "$APPOFAPPS" ] && echo "[bootstrap]       (manifest present)" || echo "[bootstrap]       WARNING: manifest not found at that path"
    echo "[bootstrap]       then wait for the root Application to become Synced."
  fi
  echo "[bootstrap] OK (plan)"; exit 0
fi

[ -n "$APPOFAPPS" ] || { echo "REAL FAILURE: no app-of-apps root wired for '${RECON_ENV}' -- cannot bootstrap the cluster. Set ${RECON_ENV}.appofapps_manifest in config/envs.conf (or RECON_APPOFAPPS_MANIFEST). The gitops root for this env is not yet stood up."; exit 1; }
[ -f "$APPOFAPPS" ] || { echo "REAL FAILURE: app-of-apps manifest not found at ${APPOFAPPS} (resolved from '${RECON_APPOFAPPS_MANIFEST}'). Check the path / RECON_WORKSPACE."; exit 1; }

echo "[bootstrap] applying app-of-apps root: ${APPOFAPPS}"
kubectl apply -f "$APPOFAPPS" || { echo "REAL FAILURE: applying app-of-apps"; exit 1; }
echo "[bootstrap] waiting for the root Application to become Healthy/Synced"
kubectl -n argocd wait --for=jsonpath='{.status.sync.status}'=Synced application/root --timeout=600s \
  || { echo "REAL FAILURE: app-of-apps did not sync"; exit 1; }
echo "[bootstrap] OK"
