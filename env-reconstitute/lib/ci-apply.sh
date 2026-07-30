#!/usr/bin/env bash
# Dispatch one stack's terraform plan/apply/destroy to the tf-apply CI channel and BLOCK until the
# reviewer-gated run finishes. The reconstitute calls this (RECON_APPLY_VIA_CI=1 + the stack being in
# RECON_CI_STACKS) for stacks that cannot run on an arm64 dev machine: the workflows stack transitively
# pins hashicorp/template, which has no darwin_arm64 build (the "Rosetta wall"). Every other stack runs
# locally; only the listed exception routes through GitHub's linux/amd64 runners -- on the SAME reviewer-
# gated channel (.github/workflows/tf-apply.yml) a human would use.
#
# Usage: ci-apply.sh <stack> <env> <mode>        mode = plan | apply | destroy
#
# The dispatched run PAUSES in the tf-apply-<env> GitHub Environment until a required reviewer approves
# it -- so a one-command reconstitute INTENTIONALLY blocks here until the operator approves in GitHub. We
# print the run URL, poll to a terminal state, and fail closed on any non-success conclusion.
set -euo pipefail

stack="${1:?stack required}"
env="${2:?env required}"
mode="${3:-apply}"

REPO="${RECON_CI_REPO:-IT-Academic-Research-Services/seqtoid-ssot-infra}"
REF="${RECON_CI_REF:-main}"
WF="tf-apply.yml"
POLL_SECS="${RECON_CI_POLL_SECS:-30}"
POLL_MAX="${RECON_CI_POLL_MAX:-240}"   # 240 * 30s = ~2h ceiling (a workflows apply can be long)

command -v gh >/dev/null || { echo "REAL FAILURE: gh CLI required for RECON_APPLY_VIA_CI (routing ${stack} to CI)"; exit 1; }
gh auth status >/dev/null 2>&1 || { echo "REAL FAILURE: gh is not authenticated -- cannot dispatch the CI channel"; exit 1; }

# Remember the newest existing run so we can distinguish OURS after dispatch (run ids are monotonic, and
# the reconstitute dispatches one stack at a time, so "newest id != prev" is unambiguously our new run).
prev="$(gh run list --repo "$REPO" --workflow "$WF" --limit 1 --json databaseId --jq '.[0].databaseId' 2>/dev/null || echo "")"

echo "[ci-apply] dispatching ${WF} (env=${env} stack=${stack} mode=${mode}) on ${REPO}@${REF}"
gh workflow run "$WF" --repo "$REPO" --ref "$REF" \
  -f environment="$env" -f stack="$stack" -f mode="$mode" \
  || { echo "REAL FAILURE: could not dispatch ${WF} for ${stack}"; exit 1; }

# The dispatch is async; poll until a run newer than $prev appears.
run_id=""
for _ in $(seq 1 20); do
  sleep 3
  cur="$(gh run list --repo "$REPO" --workflow "$WF" --limit 1 --json databaseId --jq '.[0].databaseId' 2>/dev/null || echo "")"
  [ -n "$cur" ] && [ "$cur" != "$prev" ] && { run_id="$cur"; break; }
done
[ -n "$run_id" ] || { echo "REAL FAILURE: dispatched ${WF} but could not locate the new run id"; exit 1; }

url="https://github.com/${REPO}/actions/runs/${run_id}"
echo "[ci-apply] run ${run_id}: ${url}"
echo "[ci-apply] >>> REVIEWER-GATED: approve this run in the tf-apply-${env} environment to let it proceed <<<"

# Poll to terminal. status walks waiting (pending approval) -> queued -> in_progress -> completed.
last=""
for _ in $(seq 1 "$POLL_MAX"); do
  status="$(gh run view "$run_id" --repo "$REPO" --json status --jq '.status' 2>/dev/null || echo "")"
  [ -n "$status" ] && [ "$status" != "$last" ] && { echo "[ci-apply] run ${run_id}: ${status}"; last="$status"; }
  if [ "$status" = "completed" ]; then
    conclusion="$(gh run view "$run_id" --repo "$REPO" --json conclusion --jq '.conclusion' 2>/dev/null || echo "")"
    [ "$conclusion" = "success" ] && { echo "[ci-apply] run ${run_id} SUCCEEDED (${mode} ${stack})"; exit 0; }
    echo "REAL FAILURE: CI run ${run_id} concluded '${conclusion}' (${mode} ${stack}) -- see ${url}"; exit 1
  fi
  sleep "$POLL_SECS"
done
echo "REAL FAILURE: CI run ${run_id} did not reach a terminal state within the poll window -- see ${url}"; exit 1
