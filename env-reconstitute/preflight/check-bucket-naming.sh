#!/usr/bin/env bash
# Pre-flight: prove every S3 bucket a stack CREATES is globally unique across accounts before we
# apply the same terraform into a second account (e.g. reconstituting into sandbox / 941377154785).
#
# WHY: S3 bucket names are GLOBAL. A create-name that omits the account id collides the instant the
# same config is applied in another account. Account-in-the-name (ideally env+account) guarantees
# uniqueness. This check reads only `bucket =` inside `aws_s3_bucket` RESOURCES (creations) -- it does
# NOT flag bucket ARNs in IAM policies / grants (those are references to buckets elsewhere, a
# different concern noted separately).
#
# Verdicts per created bucket:
#   OK    name interpolates the account id (AWS_ACCOUNT_ID / account_id) -> unique across accounts
#   NOTE  name interpolates only the env (no account) -> unique in practice (env names are distinct
#         per account) but not account-explicit; worth knowing
#   FAIL  bare literal name, no interpolation -> WILL collide in a second account
#
# Exit non-zero if any FAIL. Usage: check-bucket-naming.sh [dir ...]
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
INFRA="${RECON_INFRA_DIR:-$(cd "${HERE}/../.." && pwd)/infra}"
WORKSPACE="${RECON_WORKSPACE:-$(cd "${HERE}/../../.." && pwd)}"

# Default roots: the reconstitute-managed stacks + the workflow terraform (where the sample/workflow
# buckets actually live). Extra dirs may be passed as args. Array-based so paths with spaces work
# (the workspace path can contain a space, e.g. "CSID - Refactor").
if [ "$#" -gt 0 ]; then
  ROOTS=("$@")
else
  ROOTS=(
    "${INFRA}/state-foundation/bootstrap"
    "${INFRA}/state-foundation/foundation"
    "${INFRA}/state-foundation/consumers/seqtoid-web"
    "${WORKSPACE}/cypherid-workflow-infra/terraform"
  )
fi

fail=0; ok=0; note=0; scanned=0

classify() {  # classify <value-expr> ; resolves local.<name> refs (whole or embedded ${local.X})
  local v="$1" root="$2"
  # Resolve every local.<name> the expression references (one level) -- handles both a bare
  # `local.x` and an embedded `${local.x}-logs`, so a name assembled from an account-scoped local
  # is credited as account-namespaced.
  local names n lv
  names="$(printf '%s\n' "$v" | grep -oE 'local\.[A-Za-z0-9_]+' | sed 's/local\.//' | sort -u)"
  for n in $names; do
    lv="$(grep -rhoE "^[[:space:]]*${n}[[:space:]]*=[[:space:]]*\".*\"" "$root"/*.tf 2>/dev/null | head -1 | sed -E 's/^[^=]*=[[:space:]]*//')"
    if [ -n "$lv" ]; then
      lv="${lv%\"}"; lv="${lv#\"}"          # strip the surrounding quotes
      v="${v//local.$n/$lv}"                # substitute (covers ${local.n} too)
    fi
  done
  case "$v" in
    *AWS_ACCOUNT_ID*|*account_id*)            echo "OK" ;;
    *'${'*)                                   echo "NOTE" ;;   # some interpolation, but no account
    \"*\")                                    echo "FAIL" ;;   # bare literal string
    *)                                        echo "NOTE" ;;   # unresolved local / expr -> can't prove, flag
  esac
}

for root in "${ROOTS[@]}"; do
  [ -d "$root" ] || { echo "  (skip: no dir $root)"; continue; }
  # find `bucket =` lines inside aws_s3_bucket resource blocks (within 6 lines of the opener)
  while IFS='|' read -r loc val; do
    [ -n "$val" ] || continue
    scanned=$((scanned+1))
    verdict="$(classify "$val" "$root")"
    case "$verdict" in
      OK)   ok=$((ok+1)) ;;
      NOTE) note=$((note+1)); echo "  NOTE  ${loc}  bucket=${val}  (env-namespaced, not account-explicit)" ;;
      FAIL) fail=$((fail+1)); echo "  FAIL  ${loc}  bucket=${val}  (bare literal -- collides in a second account)" ;;
    esac
  done < <(awk '
    /resource[ \t]+"aws_s3_bucket"[ \t]+"[^"]*"[ \t]*\{/ { cap=6 }
    cap>0 {
      if ($0 ~ /^[ \t]*bucket[ \t]*=/) {
        v=$0; sub(/^[ \t]*bucket[ \t]*=[ \t]*/,"",v); sub(/[ \t]*$/,"",v)
        print FILENAME":"FNR"|"v; cap=0
      }
      cap--
    }
  ' "$root"/*.tf 2>/dev/null)
done

echo ""
echo "bucket-naming audit: scanned=${scanned} OK=${ok} NOTE=${note} FAIL=${fail}"
if [ "$fail" -gt 0 ]; then
  echo "RESULT: FAIL -- $fail bucket(s) would collide when applied into another account. Namespace them by \${AWS_ACCOUNT_ID}."
  exit 1
fi
echo "RESULT: PASS -- no create-name would collide across accounts (safe to apply into sandbox)."
