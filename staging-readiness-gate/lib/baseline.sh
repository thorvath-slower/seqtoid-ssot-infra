#!/usr/bin/env bash
# Durable baseline store for regression-gated metrics (AUPR, p95, ...).
#
# A regression is a defect (per the verdict model), so metric phases must compare against
# the LAST GREEN value, not just an absolute floor. This is that memory. It is append-only
# and keyed by metric + env, so history is auditable and a bad value can never silently
# overwrite a good baseline: only a phase that PASSED should call baseline_record.
#
# Storage: baseline/<env>/<metric>.jsonl -- one JSON line per accepted measurement:
#   {"value":0.9863,"digest":"sha256:...","recorded":"2026-07-24T22:00:00Z"}
# The current baseline is the last line. Plain text so it diffs and survives with the repo.
set -euo pipefail
RECON_ROOT="${GATE_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
BASELINE_DIR="${GATE_BASELINE_DIR:-${RECON_ROOT}/baseline}"

_bfile() { echo "${BASELINE_DIR}/${1}/${2}.jsonl"; }   # env, metric

# baseline_current <env> <metric>  -> prints the last accepted value, or empty
baseline_current() {
  local f; f="$(_bfile "$1" "$2")"
  [ -f "$f" ] || { echo ""; return 0; }
  tail -1 "$f" | sed -E 's/.*"value"[[:space:]]*:[[:space:]]*([0-9.]+).*/\1/'
}

# baseline_record <env> <metric> <value> <digest>  -- append a new accepted baseline.
# Call ONLY after the phase passed, so the store tracks known-good history.
baseline_record() {
  local env="$1" metric="$2" value="$3" digest="${4:-unknown}"
  local f; f="$(_bfile "$env" "$metric")"
  mkdir -p "$(dirname "$f")"
  printf '{"value":%s,"digest":"%s","recorded":"%s"}\n' \
    "$value" "$digest" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >> "$f"
}

# baseline_check_regression <env> <metric> <value> <direction> <tolerance>
#   direction: higher_is_better | lower_is_better
#   returns 0 if OK (no regression), 1 if a regression beyond tolerance.
# First-ever measurement (no baseline yet) is accepted and becomes the baseline.
baseline_check_regression() {
  local env="$1" metric="$2" value="$3" dir="$4" tol="$5"
  local base; base="$(baseline_current "$env" "$metric")"
  [ -n "$base" ] || { echo "  [baseline] no prior ${metric} baseline for ${env} -- accepting ${value} as first"; return 0; }
  case "$dir" in
    higher_is_better)  # regression if value dropped more than tol below baseline
      awk -v v="$value" -v b="$base" -v t="$tol" 'BEGIN{exit !((b-v) > t)}' \
        && { echo "  [baseline] REGRESSION ${metric}: ${value} vs baseline ${base} (drop > ${tol})"; return 1; } ;;
    lower_is_better)   # regression if value rose more than tol% above baseline
      awk -v v="$value" -v b="$base" -v t="$tol" 'BEGIN{exit !(v > b*(1+t/100))}' \
        && { echo "  [baseline] REGRESSION ${metric}: ${value} vs baseline ${base} (>+${tol}%)"; return 1; } ;;
    *) echo "  [baseline] unknown direction '${dir}'"; return 1 ;;
  esac
  echo "  [baseline] ${metric} ${value} within tolerance of baseline ${base}"
  return 0
}
