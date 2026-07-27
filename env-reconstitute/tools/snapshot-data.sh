#!/usr/bin/env bash
# Capture the loaded Aurora cluster as a reusable "data seed" snapshot for the fast (data-with-data)
# reconstitute path (optimization lever #1). Run this while an env is UP and its reference data is
# loaded (taxon_lineages etc.) -- taking an RDS snapshot is ONLINE and non-disruptive. The resulting
# snapshot id is what you pass back as RECON_DB_SNAPSHOT on the next spin: the data stack restores the
# cluster FROM it (rows already present) instead of creating an empty cluster + re-running the ~32m
# taxon-load import, and the taxon-load PreSync hook then skips gracefully (load_slice_if_needed).
#
# The snapshot carries a full data copy -- SANITIZE before using a prod-derived seed for prod-preview.
#
# Env overrides: AWS_PROFILE(idseq-support) AWS_REGION(us-west-2) NAME_PREFIX(seqtoid) ENVIRONMENT(sandbox)
#   SNAPSHOT_ID(<prefix>-<env>-dataseed)   SNAPSHOT_REPLACE(0: fail if it exists; 1: delete + recreate)
set -euo pipefail

export AWS_PROFILE="${AWS_PROFILE:-idseq-support}"
export AWS_REGION="${AWS_REGION:-us-west-2}"
NAME_PREFIX="${NAME_PREFIX:-seqtoid}"
ENVIRONMENT="${ENVIRONMENT:-sandbox}"
CLUSTER="${CLUSTER:-${NAME_PREFIX}-${ENVIRONMENT}}"           # data stack cluster_identifier = local.name
SNAPSHOT_ID="${SNAPSHOT_ID:-${NAME_PREFIX}-${ENVIRONMENT}-dataseed}"
SNAPSHOT_REPLACE="${SNAPSHOT_REPLACE:-0}"

command -v aws >/dev/null || { echo "aws CLI required"; exit 1; }

# The cluster must exist and be available (snapshotting a creating/deleting cluster fails).
status="$(aws rds describe-db-clusters --db-cluster-identifier "$CLUSTER" --query "DBClusters[0].Status" --output text 2>/dev/null || echo MISSING)"
[ "$status" = "available" ] || { echo "REAL FAILURE: cluster $CLUSTER not available (status=$status)"; exit 1; }
echo "[snapshot-data] cluster=$CLUSTER (available) -> snapshot=$SNAPSHOT_ID"

# A manual cluster snapshot id is unique; to refresh a stable-named seed we must delete the old first.
existing="$(aws rds describe-db-cluster-snapshots --db-cluster-snapshot-identifier "$SNAPSHOT_ID" --query "DBClusterSnapshots[0].Status" --output text 2>/dev/null || echo NONE)"
if [ "$existing" != "NONE" ]; then
  if [ "$SNAPSHOT_REPLACE" = "1" ]; then
    echo "[snapshot-data] existing snapshot $SNAPSHOT_ID (status=$existing) -> deleting to refresh"
    aws rds delete-db-cluster-snapshot --db-cluster-snapshot-identifier "$SNAPSHOT_ID" >/dev/null
    aws rds wait db-cluster-snapshot-deleted --db-cluster-snapshot-identifier "$SNAPSHOT_ID" 2>/dev/null || true
  else
    echo "REAL FAILURE: snapshot $SNAPSHOT_ID already exists (status=$existing). Set SNAPSHOT_REPLACE=1 to refresh."
    exit 1
  fi
fi

echo "[snapshot-data] creating cluster snapshot (online, non-disruptive)..."
aws rds create-db-cluster-snapshot \
  --db-cluster-identifier "$CLUSTER" \
  --db-cluster-snapshot-identifier "$SNAPSHOT_ID" \
  --tags "Key=Purpose,Value=reconstitute-dataseed" "Key=Environment,Value=${ENVIRONMENT}" >/dev/null

echo "[snapshot-data] waiting for snapshot to become available (this can take several minutes)..."
aws rds wait db-cluster-snapshot-available --db-cluster-snapshot-identifier "$SNAPSHOT_ID"

echo "[snapshot-data] OK. Data seed ready:"
echo "    RECON_DB_SNAPSHOT=${SNAPSHOT_ID}"
echo "  Pass it to the fast spin: RECON_DB_SNAPSHOT=${SNAPSHOT_ID} ./reconstitute.sh ${ENVIRONMENT} ..."
