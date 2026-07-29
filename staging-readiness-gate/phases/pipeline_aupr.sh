#!/usr/bin/env bash
# Phase: pipeline scientific correctness (roadmap 737).
#
# The gate that matters most for a bioinformatics platform: does the pipeline still
# produce CORRECT results? A web regression annoys users; a taxonomic-call regression
# produces wrong science, and can do so silently while every health check stays green.
#
# Composes the existing benchmark machinery (sw-aupr-gate / sw-benchmark-gate) and gates
# on AUPR >= threshold. This runs the REAL pipeline -- SFN + Batch + S3 + ECR -- which is
# also what makes it the only end-to-end proof the AWS wiring works.
#
# A regression is a DEFECT, not a warning: per the verdict model there is no advisory
# tier. Dropping from 0.990 to 0.982 still clears an absolute 0.98 bar but is a real
# regression, so BOTH gates are applied: absolute floor AND regression-vs-baseline.
set -euo pipefail

AUPR_MIN="${GATE_AUPR_MIN:-0.98}"
REGRESSION_TOL="${GATE_AUPR_REGRESSION_TOL:-0.005}"   # absolute AUPR points
BASELINE_FILE="${GATE_AUPR_BASELINE:-${GATE_ROOT:-.}/config/aupr-baseline.txt}"
RUNNER="${GATE_AUPR_RUNNER:-}"

fail() { echo "REAL FAILURE: $*"; exit 1; }

echo "[pipeline_aupr] floor=${AUPR_MIN} regression_tol=${REGRESSION_TOL}"

[ -n "$RUNNER" ] || fail "GATE_AUPR_RUNNER unset -- cannot prove scientific correctness without running the benchmark. This phase must never report green on a skipped benchmark: silent wrong-science is the exact failure mode it exists to catch."
[ -x "$RUNNER" ] || [ -f "$RUNNER" ] || fail "benchmark runner not found: $RUNNER"

# --- run the real pipeline benchmark -------------------------------------------
echo "[pipeline_aupr] running benchmark (real SFN+Batch; this is the long pole)"
OUT=$(bash "$RUNNER" 2>&1) || { echo "$OUT" | tail -40; fail "benchmark run failed to complete"; }
echo "$OUT" | tail -20

# --- extract AUPR ---------------------------------------------------------------
AUPR=$(echo "$OUT" | grep -oiE "aupr[^0-9]{0,10}(0\.[0-9]+|1\.0+)" | grep -oE "(0\.[0-9]+|1\.0+)" | tail -1 || true)
[ -n "$AUPR" ] || fail "could not parse an AUPR value from the benchmark output. An unparseable result is a REAL failure -- it cannot be assumed good."
echo "[pipeline_aupr] measured AUPR=${AUPR}"

# --- gate 1: absolute floor ------------------------------------------------------
awk -v a="$AUPR" -v m="$AUPR_MIN" 'BEGIN{exit !(a+0 < m+0)}' \
  && fail "AUPR ${AUPR} is BELOW the absolute floor ${AUPR_MIN} -- scientific correctness regression."
echo "[pipeline_aupr] absolute floor OK (${AUPR} >= ${AUPR_MIN})"

# --- gate 2: regression against the last green baseline --------------------------
if [ -f "$BASELINE_FILE" ]; then
  BASE=$(grep -oE "^[0-9.]+" "$BASELINE_FILE" | tail -1 || true)
  if [ -n "$BASE" ]; then
    if awk -v a="$AUPR" -v b="$BASE" -v t="$REGRESSION_TOL" 'BEGIN{exit !((b+0)-(a+0) > t+0)}'; then
      fail "AUPR REGRESSION: ${AUPR} vs baseline ${BASE} (drop > ${REGRESSION_TOL}). Still above the floor, but a regression is a defect -- there is no advisory tier."
    fi
    echo "[pipeline_aupr] no regression vs baseline ${BASE}"
  fi
else
  echo "[pipeline_aupr] no baseline yet -- recording ${AUPR} as the first baseline"
fi

# Persist the new baseline only on a clean pass.
mkdir -p "$(dirname "$BASELINE_FILE")"
echo "${AUPR}  # digest=${GATE_DIGEST:-unknown} recorded=$(date -u +%Y-%m-%dT%H:%M:%SZ)" >> "$BASELINE_FILE"

echo "[pipeline_aupr] OK"
