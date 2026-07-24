#!/usr/bin/env bash
# Stage: cluster bootstrap. The foundation gives us an empty EKS cluster; this brings it
# to life -- the Argo app-of-apps that syncs every workload. Idempotent (Argo reconciles).
set -euo pipefail
echo "[bootstrap] env=${RECON_ENV} mode=${RECON_MODE}"

if [ "${RECON_MODE}" != "apply" ]; then
  echo "[bootstrap] plan: would point kubectl at the ${RECON_ENV} cluster and apply the"
  echo "[bootstrap]       Argo app-of-apps root, then wait for the root Application to sync."
  echo "[bootstrap] OK (plan)"; exit 0
fi

APPOFAPPS="${RECON_APPOFAPPS_MANIFEST:-}"
[ -n "$APPOFAPPS" ] || { echo "REAL FAILURE: RECON_APPOFAPPS_MANIFEST unset -- cannot bootstrap the cluster without the app-of-apps root. (Not yet wired: the gitops root path for ${RECON_ENV}.)"; exit 1; }

kubectl apply -f "$APPOFAPPS" || { echo "REAL FAILURE: applying app-of-apps"; exit 1; }
echo "[bootstrap] waiting for the root Application to become Healthy/Synced"
kubectl -n argocd wait --for=jsonpath='{.status.sync.status}'=Synced application/root --timeout=600s \
  || { echo "REAL FAILURE: app-of-apps did not sync"; exit 1; }
echo "[bootstrap] OK"
