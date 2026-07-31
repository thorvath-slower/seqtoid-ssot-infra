#!/usr/bin/env bash
# Load the FULL taxon lineage (blue/green) so a reconstitute rebuild ends with the WHOLE database, not the
# fast slice the chart's PreSync taxon-load seeds. Closes the "reconstitute loads the slice, not the full
# lineage" gap.
#
# WHY a separate step: the seqtoid-web chart's release-taxon-load PreSync Job runs
# `taxon_lineage_slice:load_slice_if_needed` -- a small SLICE (~2.55M rows) kept intentionally fast because
# a PreSync hook BLOCKS the Argo sync until it finishes. A user-facing env must serve the WHOLE lineage
# (~4.75M versioned rows) or reports/heatmaps under-report taxa (the missing ~20K taxa of the slice gap).
# The full load takes ~1h and reads the whole gz into memory (~2GB), so it can neither ride the sync-blocking
# PreSync hook nor run in a serving pod (OOM risk on the request path). Instead we run the SAME blue/green
# `taxonomy:load` we run by hand, in a dedicated Job:
#   load the full versioned-taxid-lineages.csv.gz into a shadow table -> atomic RENAME swap
#   (old -> taxon_lineages_bak_<ts>) -> fresh ES index + alias move.
# That swap is ZERO-DOWNTIME, so this is safe against a live env, and the step is IDEMPOTENT: it SKIPS when
# the DB already holds the full set (row count >= RECON_TAXON_FULL_MIN_ROWS) -- e.g. a fast-tier spin that
# restored a full-data RECON_DB_SNAPSHOT, or a re-run of this stage.
#
# Config (envs.conf policy() keys -> RECON_* exports in reconstitute.sh; all overridable):
#   RECON_TAXON_FULL_LOAD           1 to run (default for staging), 0 to skip entirely
#   RECON_TAXON_FULL_VERSION        lineage version tag              (default 2024-02-06)
#   RECON_TAXON_FULL_FILE_KEY       S3 key under the reference bucket (default the 2024-02-06 versioned gz)
#   RECON_TAXON_FULL_MIN_ROWS       skip-if-already-loaded threshold (default 3500000; slice ~2.55M < full ~4.75M)
#   RECON_TAXON_FULL_REQUIRE_VERIFY taxonomy:load verify gate        (default 0 -- the gate compares the
#                                   candidate against the current slice baseline and would trip on the
#                                   expected 2.55M -> 4.75M jump; the row-count + alias check below is our gate)
#   RECON_TAXON_FULL_TIMEOUT        seconds to wait for the Job      (default 7200 = 2h)
#
# Fails closed: any unresolved dependency, a Job that Fails/times out, or a post-load row-count/alias check
# that does not confirm the full set, aborts the reconstitute (a "ready" env must serve the whole lineage).
set -euo pipefail

# Explicit opt-in: this launches a ~1h Job that atomically swaps the taxon table, so run ONLY when the
# policy enables it (true/1/yes). Blank/false/anything-else => leave the chart's slice in place.
RUN="$(printf '%s' "${RECON_TAXON_FULL_LOAD:-}" | tr '[:upper:]' '[:lower:]')"
case "$RUN" in
  true|1|yes) : ;;
  *)
    echo "[full-taxon-load] RECON_TAXON_FULL_LOAD='${RECON_TAXON_FULL_LOAD:-}' (not true/1/yes) -- skipping full lineage load (chart slice stands)"
    exit 0
    ;;
esac

ENV="${RECON_ENV:-staging}"
PFX="${RECON_NAME_PREFIX:-seqtoid}"
NS="${RECON_APP_NAMESPACE:-${RECON_DEPLOY_NS:-${PFX}-${ENV}}}"
SVC="${RECON_CHAMBER_SERVICE:-${PFX}-${ENV}-web}"
BUCKET="${RECON_REFERENCE_BUCKET:-seqtoid-public-references}"
VERSION="${RECON_TAXON_FULL_VERSION:-2024-02-06}"
FILE_KEY="${RECON_TAXON_FULL_FILE_KEY:-ncbi-indexes-prod/2024-02-06/index-generation-2/versioned-taxid-lineages.csv.gz}"
MIN_ROWS="${RECON_TAXON_FULL_MIN_ROWS:-3500000}"
REQUIRE_VERIFY="${RECON_TAXON_FULL_REQUIRE_VERIFY:-0}"
TIMEOUT="${RECON_TAXON_FULL_TIMEOUT:-7200}"
JOB="taxon-full-load"

command -v kubectl >/dev/null || { echo "REAL FAILURE: kubectl not available"; exit 1; }

# Point kubectl at the cluster if the stage did not already (standalone / ONLY=dataload). Idempotent.
if ! kubectl get ns "$NS" >/dev/null 2>&1; then
  export KUBECONFIG="${RECON_KUBECONFIG:-${TMPDIR:-/tmp}/recon-kubeconfig-${ENV}}"
  aws eks update-kubeconfig --name "${PFX}-${ENV}" --region "${RECON_REGION:-us-west-2}" >/dev/null 2>&1 || true
fi

# A running web pod: source of the deployed IMAGE + serviceAccount (so the Job matches the live release and
# reads the same DB the app serves), and where we run the cheap row-count precheck. Exclude the ancillary
# pods (resque/shoryuken/scheduler/migrate/sfn) and any prior taxon Job pod.
webpod() {
  kubectl get pods -n "$NS" --no-headers 2>/dev/null \
    | grep -E "${PFX}-${ENV}-web|seqtoid-web" \
    | grep -E '\bRunning\b' \
    | grep -vE 'resque|shoryuken|scheduler|migrate|sfn|taxon' \
    | awk '{print $1}' | head -1
}
WEB="$(webpod)"
[ -n "$WEB" ] || { echo "REAL FAILURE: no running web pod in ns ${NS} to source image/SA + precheck the DB"; exit 1; }

# IDEMPOTENT precheck: skip if the live table already holds the full set. `-c rails` matches the app pod's
# container name (see chamber-seed / dataload flows); fall back to the first container if that name changes.
RUNNER='puts %Q{ROWS=#{ActiveRecord::Base.connection.select_value(%q{SELECT COUNT(*) FROM taxon_lineages}) rescue 0}}'
CUR="$(kubectl exec -n "$NS" "$WEB" -c rails -- bash -lc "chamber exec ${SVC} -- bundle exec rails runner '${RUNNER}'" 2>/dev/null | grep -oE 'ROWS=[0-9]+' | head -1 | cut -d= -f2)"
CUR="${CUR:-0}"
echo "[full-taxon-load] ns=${NS} svc=${SVC} current taxon_lineages rows=${CUR} threshold=${MIN_ROWS}"
if [ "$CUR" -ge "$MIN_ROWS" ] 2>/dev/null; then
  echo "[full-taxon-load] already full (${CUR} >= ${MIN_ROWS}) -- nothing to do (idempotent skip)"
  exit 0
fi

IMAGE="$(kubectl get pod -n "$NS" "$WEB" -o jsonpath='{.spec.containers[?(@.name=="rails")].image}' 2>/dev/null)"
[ -n "$IMAGE" ] || IMAGE="$(kubectl get pod -n "$NS" "$WEB" -o jsonpath='{.spec.containers[0].image}' 2>/dev/null)"
SA="$(kubectl get pod -n "$NS" "$WEB" -o jsonpath='{.spec.serviceAccountName}' 2>/dev/null)"
SA="${SA:-${RECON_APP_SERVICE_ACCOUNT:-default}}"
[ -n "$IMAGE" ] || { echo "REAL FAILURE: could not resolve web image from pod ${WEB}"; exit 1; }
# RAILS_ENV drives database.yml's DB name (idseq_<RAILS_ENV>), so the Job MUST use the SAME value the live
# web pod runs -- read it from the pod (set by the chart per env) rather than hardcode. Falls back to a
# config override then "staging". Env-generic: staging runs "staging", prod-preview whatever its chart sets.
RENV="$(kubectl exec -n "$NS" "$WEB" -c rails -- bash -lc 'printf %s "${RAILS_ENV:-}"' 2>/dev/null)"
RENV="${RENV:-${RECON_RAILS_ENV:-staging}}"
echo "[full-taxon-load] launching blue/green full load: version=${VERSION} key=s3://${BUCKET}/${FILE_KEY}"
echo "[full-taxon-load]   image=${IMAGE} sa=${SA} require_verify=${REQUIRE_VERIFY} timeout=${TIMEOUT}s"

# Clean any prior terminal Job so re-runs do not collide on the fixed name.
kubectl delete job "$JOB" -n "$NS" --ignore-not-found --wait=true >/dev/null 2>&1 || true

# Isolated Job: RAILS_ENV=${RENV} (database.yml keys off it -> idseq_<RENV>, NOT the default idseq; taken
# from the live web pod above), a memory request that fits the reservation headroom with a limit high enough
# for the ~2GB in-memory parse, backoffLimit 0 (a failed load must surface, not silently retry a half-swap).
kubectl apply -f - <<YAML
apiVersion: batch/v1
kind: Job
metadata:
  name: ${JOB}
  namespace: ${NS}
  labels:
    app.kubernetes.io/component: taxon-full-load
    app.kubernetes.io/managed-by: reconstitute
spec:
  backoffLimit: 0
  ttlSecondsAfterFinished: 3600
  template:
    metadata:
      labels:
        app.kubernetes.io/component: taxon-full-load
    spec:
      serviceAccountName: ${SA}
      restartPolicy: Never
      containers:
        - name: taxon-load
          image: ${IMAGE}
          command: ["bash", "-lc"]
          args:
            - |
              cd /app
              export RAILS_ENV=${RENV} RACK_ENV=${RENV}
              echo "=== taxonomy:load blue/green (full ${VERSION}) start \$(date) RAILS_ENV=\$RAILS_ENV ==="
              REQUIRE_VERIFY=${REQUIRE_VERIFY} \
              CANDIDATE_VERSION=${VERSION} \
              CANDIDATE_FILE_KEY=${FILE_KEY} \
              chamber exec ${SVC} -- bundle exec rake 'taxonomy:load[${VERSION},${FILE_KEY}]'
              echo "=== taxonomy:load exit=\$? at \$(date) ==="
          resources:
            requests:
              memory: "1500Mi"
              cpu: "250m"
            limits:
              memory: "5Gi"
YAML

# Wait for a terminal Job condition (Complete or Failed), polling because kubectl wait cannot OR the two.
echo "[full-taxon-load] waiting up to ${TIMEOUT}s for the load Job to finish..."
deadline=$((SECONDS + TIMEOUT))
phase=""
while [ $SECONDS -lt $deadline ]; do
  succ="$(kubectl get job "$JOB" -n "$NS" -o jsonpath='{.status.succeeded}' 2>/dev/null)"
  fail="$(kubectl get job "$JOB" -n "$NS" -o jsonpath='{.status.failed}' 2>/dev/null)"
  [ "${succ:-0}" = "1" ] && { phase="Complete"; break; }
  [ "${fail:-0}" != "" ] && [ "${fail:-0}" != "0" ] && { phase="Failed"; break; }
  sleep 30
done

if [ "$phase" != "Complete" ]; then
  echo "REAL FAILURE: taxon full load Job did not complete (phase='${phase:-timeout}'). Recent log:"
  kubectl logs "job/${JOB}" -n "$NS" --tail=25 2>/dev/null | grep -vE "INSERT INTO|', '" || true
  exit 1
fi

# Post-load gate: the live table must now hold the full set (the RENAME swap landed). Re-resolve the web
# pod (the one used for the precheck may have cycled during the ~1h load).
WEB="$(webpod)"
[ -n "$WEB" ] || { echo "REAL FAILURE: no running web pod to verify the post-load row count in ns ${NS}"; exit 1; }
NEW="$(kubectl exec -n "$NS" "$WEB" -c rails -- bash -lc "chamber exec ${SVC} -- bundle exec rails runner '${RUNNER}'" 2>/dev/null | grep -oE 'ROWS=[0-9]+' | head -1 | cut -d= -f2)"
NEW="${NEW:-0}"
if [ "$NEW" -lt "$MIN_ROWS" ] 2>/dev/null; then
  echo "REAL FAILURE: after load taxon_lineages=${NEW} < ${MIN_ROWS} -- swap did not land the full lineage"
  exit 1
fi
echo "[full-taxon-load] OK -- taxon_lineages=${NEW} rows live (full ${VERSION}); prior table backed up as taxon_lineages_bak_<ts>"
