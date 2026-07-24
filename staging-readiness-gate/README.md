# Staging Readiness Gate

Proves an image digest is production-ready before staging cuts over to it.

Design: [`../STAGING-READINESS-GATE-DESIGN.md`](../STAGING-READINESS-GATE-DESIGN.md)

## Nothing here may touch staging

Staging is being prepared for a full refactor. The guard **fails closed**:

```
$ ./run_gate.py --digest sha256:... --target-env staging
REFUSED: target_env='staging' is not permitted.
This gate may only run against: ['dev'].
```

`ALLOWED_ENVS` in `run_gate.py` is the single switch. It is `{"dev"}` and lifting it is a
deliberate, reviewable edit. The gate is **not** wired into `promote-image.yml`, references no
staging/prod secrets or cluster contexts, and lives on an unpushed local branch.

## The idea

The **cutover is the gate**. A candidate deploys into real staging infra on the *dark*
(inactive) blue/green color, takes no user traffic, and the whole suite runs against it.
Pingpong/canary cutover fires only on a green verdict; a red verdict parks the candidate and
staging keeps serving the previous known-good version.

This differs from `nightly-full-regime.yml`, which is cadence-scoped and deliberately
non-blocking. This gate is **artifact-scoped and blocking**.

## Verdict model

Per Tom (2026-07-24): *no regressions, no bugs -- any REAL failure is a whole failure.*

- Every phase is blocking. There is no advisory tier for defects.
- A performance or AUPR **regression is a defect**, not a warning.
- The only tiering is **REAL vs TRANSIENT**:
  - REAL -> gate fails, cutover blocked, alert names what failed and why.
  - TRANSIENT -> infrastructure noise; auto-retried with backoff. A phase that only passed
    on retry is recorded `FLAKY` -- never silently absorbed.
- `config/transient.yaml` is **default deny**: an unrecognised failure is REAL. `never_transient`
  is checked first, so an assertion failure mentioning "timeout" is still a defect.
- A `stub` phase reports `SKIPPED_STUB` and forces `NOT_READY`. **A stub can never count as a pass.**
- A phase whose dependency is not green reports `BLOCKED` and forces `NOT_READY`.

## Usage

```bash
./run_gate.py --list                                   # phases, status, ordering
./run_gate.py --digest sha256:<64hex> --target-env dev --dry-run
./run_gate.py --digest sha256:<64hex> --sha-tag sha-1a2b3c4d --target-env dev
./run_gate.py --digest sha256:<64hex> --target-env dev --only artifact_integrity,boot_config
```

Exit `0` = READY, `1` = NOT_READY, `2` = refused by the env guard.
No install step: falls back to a builtin YAML parser when PyYAML is absent.

Env the phases consume: `GATE_WEB_REPO`, `GATE_E2E_DIR`, `GATE_BOOT_URL`, `GATE_E2E_BASE_URL`,
plus the app's own required keys (`DB_HOST`, `RAILS_ENV`, ...).

## Evidence record

Each run writes `evidence/<ts>-<digest>.json` -- the warrant a human relies on when approving
promotion, and the baseline for the next run's regression comparison:

```json
{
  "digest": "sha256:...", "verdict": "NOT_READY",
  "blocking_failures": ["artifact_integrity"],
  "unimplemented_phases": [], "blocked_phases": [], "flaky_phases": [],
  "phases": [{"id":"artifact_integrity","result":"FAIL",
              "reason":"unrecognised failure (default deny)","output_tail":"..."}]
}
```

## Current state (honest)

13 phases: **7 real, 6 stub**. A full run today returns `NOT_READY` -- correctly, because the
stubs cannot be counted as passes. Reaching a first legitimate `READY` requires the six stubs.

| Phase | Status | Ticket |
|---|---|---|
| artifact_integrity | real (digest shape; signature/SBOM pending) | roadmap 740 |
| boot_config | real | -- |
| contract_api | real (static; live SDL diff pending) | roadmap 742 |
| unit_coverage | real -- enforces the 90/90 floors | roadmap 735 |
| data_integrity | real (presence; execution pending) | roadmap 741 |
| security | real (config; trivy/gitleaks/ZAP pending) | roadmap 740 |
| browser_e2e | real (runs when a base URL is supplied) | roadmap 738 |
| migration | **stub** | roadmap 736 |
| integration_suite | **stub** | roadmap 736 |
| pipeline_aupr | **stub** | roadmap 737 |
| load_soak | **stub**, destructive | roadmap 739 |
| chaos_resilience | **stub**, destructive, shared-fate | roadmap 743 |
| observability | **stub** | roadmap 744 |

## Not yet built

- **Push-button environment reconstitution** (design 7a) -- one command to blow away and
  respin an environment. This is the *prerequisite* for fearless destructive testing: chaos
  drills only stay in the suite if recovery is cheap. Build and prove on dev first.
- **Self-healing** -- `remediations` in `config/transient.yaml` is deliberately empty. The
  registry is allowlist-only so an auto-fix can never mask an unknown defect, and every
  remediation that fires is recorded.
- **Baseline store** for regression comparison of metric phases.
- **Alert routing** on red (roadmap 745).

## Dark-color deploy + cutover (the "cutover is the gate")

The gate can deploy the candidate itself and gate the traffic switch on its verdict:

```bash
# dry-run (prints the exact kubectl commands, mutates nothing):
./run_gate.py --digest sha256:<64hex> --target-env dev --deploy-dark --cutover-on-ready

# for real (dev only), add:  GATE_DEPLOY_EXECUTE=1
```

Flow: deploy the digest as the **dark color** (`rolloutStrategy: pingpong` = Argo Rollouts
canary + ALB weighted target groups) held at **weight 0** -- live-shaped, zero user traffic
-- point every live phase (`boot_config`, `browser_e2e`, `load_soak`, `chaos`...) at it,
run the suite, then:

- **READY + `--cutover-on-ready`** -> `kubectl argo rollouts promote` shifts the weight
  gradually (pingpong, no atomic flip, no 503 gap). The new version goes live.
- **anything else** -> `kubectl argo rollouts abort` parks the dark color; the stable
  color kept 100% of the weight throughout, so no user ever saw the candidate.

Strategy note: the live rollout is **pingpong (canary-based)**, not blueGreen -- blueGreen's
atomic `activeService` selector flip dropped ~30s of 503s per promotion and cannot inject
readiness gates. The dark-color model still holds: dark = the canary color at 0% weight.
The commands (`set image` / `promote` / `abort`) are strategy-agnostic, so this also works
if the chart is flipped back to blueGreen.

Guardrails (`deploy/guard.sh`, all fail-closed): dev-only (staging/prod refused), a plan
unless `GATE_DEPLOY_EXECUTE=1`, and on a real mutation the kubectl context must match the
env's cluster and the AWS account must match the env. Names follow the EKS cutover runbook:
namespace `czid-<env>`, rollout `czid-<env>-seqtoid-web`.
