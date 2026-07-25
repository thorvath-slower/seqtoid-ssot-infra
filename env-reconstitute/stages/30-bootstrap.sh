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

# Point kubectl at the FRESH cluster the foundation just created -- nothing has yet. Use an isolated
# kubeconfig (a stable per-env path) so we do not clobber the caller's other contexts, and so the
# dataload stage reuses the same one. update-kubeconfig is idempotent.
export KUBECONFIG="${RECON_KUBECONFIG:-${TMPDIR:-/tmp}/recon-kubeconfig-${RECON_ENV}}"
CLUSTER="${RECON_NAME_PREFIX:-czid}-${RECON_ENV}"
echo "[bootstrap] configuring kubeconfig for ${CLUSTER} (KUBECONFIG=${KUBECONFIG})"
aws eks update-kubeconfig --name "$CLUSTER" --region "${RECON_REGION:-us-west-2}" >/dev/null \
  || { echo "REAL FAILURE: could not update kubeconfig for ${CLUSTER} -- is the foundation up (run provision first)?"; exit 1; }

# Seed the app's Chamber (SSM) config BEFORE the app-of-apps, so pods have a complete config the
# moment they start. Per-env hook (e.g. sandbox clones the legacy base chamber to the fresh seqtoid
# path + repoints infra keys to what provision just built). Optional -- skipped if no hook for the env.
SEED_HOOK="${RECON_ROOT}/hooks/chamber-seed-${RECON_ENV}.sh"
if [ -x "$SEED_HOOK" ]; then
  echo "[bootstrap] seeding Chamber config via hooks/chamber-seed-${RECON_ENV}.sh"
  "$SEED_HOOK" || { echo "REAL FAILURE: chamber-seed hook failed for ${RECON_ENV}"; exit 1; }
fi

# Pre-create the app namespace + ServiceAccount (with the IRSA role annotation) BEFORE the app-of-apps.
# The chart's migrate PreSync HOOK runs as this SA, but the chart declares the SA as a Sync-PHASE
# resource -- so on a brand-new namespace the hook deadlocks (PreSync waits for the SA; the SA is only
# created in the Sync phase, which never starts until PreSync finishes). Seeding it here breaks the
# deadlock; Argo adopts it on Sync (ServerSideApply). Skipped when app_service_account is unset.
if [ -n "${RECON_APP_SERVICE_ACCOUNT:-}" ]; then
  APP_NS="${RECON_APP_NAMESPACE:-seqtoid-${RECON_ENV}}"
  APP_ACCOUNT="$(aws sts get-caller-identity --query Account --output text)"
  APP_ROLE_ARN="arn:aws:iam::${APP_ACCOUNT}:role/${RECON_NAME_PREFIX}-web-${RECON_ENV}"
  echo "[bootstrap] pre-creating SA ${APP_NS}/${RECON_APP_SERVICE_ACCOUNT} (IRSA ${APP_ROLE_ARN})"
  kubectl create namespace "$APP_NS" --dry-run=client -o yaml | kubectl apply -f - >/dev/null \
    || { echo "REAL FAILURE: creating namespace ${APP_NS}"; exit 1; }
  kubectl -n "$APP_NS" create serviceaccount "$RECON_APP_SERVICE_ACCOUNT" --dry-run=client -o yaml | kubectl apply -f - >/dev/null \
    || { echo "REAL FAILURE: creating serviceaccount ${RECON_APP_SERVICE_ACCOUNT}"; exit 1; }
  kubectl -n "$APP_NS" annotate serviceaccount "$RECON_APP_SERVICE_ACCOUNT" \
    "eks.amazonaws.com/role-arn=${APP_ROLE_ARN}" --overwrite >/dev/null \
    || { echo "REAL FAILURE: annotating serviceaccount ${RECON_APP_SERVICE_ACCOUNT}"; exit 1; }
fi

# The app-of-apps root declares an AppProject (sandbox -> project: seqtoid). Argo REJECTS the root
# Application if that project does not exist yet, so apply the project FIRST. Resolved like APPOFAPPS.
APPPROJECT="${RECON_APPPROJECT_MANIFEST:-}"
if [ -n "$APPPROJECT" ]; then
  case "$APPPROJECT" in /*) ;; *) APPPROJECT="${RECON_WORKSPACE:-$(pwd)}/${APPPROJECT}" ;; esac
  [ -f "$APPPROJECT" ] || { echo "REAL FAILURE: AppProject manifest not found at ${APPPROJECT} (resolved from '${RECON_APPPROJECT_MANIFEST}')."; exit 1; }
  echo "[bootstrap] applying AppProject: ${APPPROJECT}"
  kubectl apply -f "$APPPROJECT" || { echo "REAL FAILURE: applying AppProject"; exit 1; }
fi

echo "[bootstrap] applying app-of-apps root: ${APPOFAPPS}"
# The root Application's name is ENV-SPECIFIC (dev=root, sandbox=seqtoid-root-sandbox), so capture it
# from the applied object rather than hardcoding `root` for the readiness wait.
ROOT_APP="$(kubectl apply -f "$APPOFAPPS" -o jsonpath='{.metadata.name}')" \
  || { echo "REAL FAILURE: applying app-of-apps"; exit 1; }
echo "[bootstrap] waiting for Application/${ROOT_APP} to become Synced"
kubectl -n argocd wait --for=jsonpath='{.status.sync.status}'=Synced "application/${ROOT_APP}" --timeout=600s \
  || { echo "REAL FAILURE: app-of-apps (${ROOT_APP}) did not sync"; exit 1; }
echo "[bootstrap] OK"
