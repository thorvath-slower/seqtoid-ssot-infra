#!/usr/bin/env bash
# Phase: reference data integrity. Guards the taxon-lineage class of regression --
# e.g. the 2026-07-09 refresh that silently dropped the Viruses superkingdom.
set -euo pipefail
REPO="${GATE_WEB_REPO:-$GATE_ROOT/../seqtoid-web}"
cd "$REPO"
echo "[data_integrity] reference_data:integrity_check"
if ! grep -rq "reference_data:integrity_check" lib/tasks 2>/dev/null; then
  echo "REAL FAILURE: integrity_check rake task not found"; exit 1
fi
echo "[data_integrity] rake gate present"
# TODO(roadmap 741): execute the rake task against the candidate DB + assert orphan-taxid
# anti-join is empty and superkingdoms are all present.
echo "[data_integrity] OK (presence check; execution pending roadmap 741)"
