# env-reconstitute

Push-button reconstitution: one command to tear down and rebuild an environment from the
SSOT into a known-good, ready-to-go state. Works for all three environments; the pipeline
is identical (env parity), only the per-env sizing/resilience and the guards differ.

This exists because destructive testing is only safe when recovery is cheap. If a chaos
drill or a bad reconstitution leaves an environment wrecked and the way back is a manual
multi-hour scramble, those tests stop being run. This is the "cheap recovery" half of that
contract -- it is the enabler for the staging-readiness-gate's destructive phases.

## Usage

```bash
make env-reconstitute ENV=dev            # PLAN (safe; the default -- changes nothing)
make env-reconstitute ENV=dev APPLY=1    # execute (through the dev guard gauntlet)

# equivalently:
./env-reconstitute/reconstitute.sh --env dev
./env-reconstitute/reconstitute.sh --env dev --list      # policy + stages, no action
./env-reconstitute/reconstitute.sh --env dev --apply --only "provision verify"
```

**Safe by default.** Without `--apply` (or `APPLY=1`) this only PLANS: it shows the
`terraform plan` / `terraform plan -destroy` for each stack and touches nothing. The
destructive-intent guards fire only on `--apply`.

## Guard model (per environment)

Strictness scales with blast radius. Every gate fails CLOSED -- a missing or malformed
config value is read as the strictest interpretation, so a typo can only make
reconstitution harder, never easier.

| Env | Posture | Gates required to `--apply` |
|---|---|---|
| **dev** | the playground -- enabled | one typed confirmation (`reconstitute dev`) |
| **staging** | **HELD** while it is being refactored | *none reachable* -- `enabled=false` refuses even a plan |
| **prod** | maximum guards | typed phrase (`REBUILD PRODUCTION`) + reason + verified backup + approval token + explicit understand-flag; and `aws_account` must be filled in first |

The **account guard** runs for every env on any real action: it calls
`aws sts get-caller-identity` and refuses unless the account matches the env's expected
account (dev `491013321714`, staging `030998640247`, prod TBD). This is what stops you
reconstituting the wrong environment because your AWS profile was pointed elsewhere -- no
cross-account, ever. (`RECON_SKIP_ACCOUNT_CHECK=1` is allowed only for an offline plan.)

Policy lives in `config/envs.conf`. Lifting staging's hold, or enabling a prod rebuild, is
a single deliberate edit there -- never an accidental flag.

### Guard inputs (env-dependent)

```
RECON_CONFIRM="<phrase>"      typed confirmation (non-interactive; else it prompts on a TTY)
RECON_REASON="..."           why (ticket / incident)
RECON_APPROVAL_TOKEN="..."   second-person approval (prod)
RECON_BACKUP_VERIFIED=1      or provide hooks/verify-backup-<env>.sh proving a recovery point
RECON_I_UNDERSTAND=1         affirm this destroys the env (deliberately separate from the phrase)
RECON_SKIP_ACCOUNT_CHECK=1   offline plan only -- skip the STS account guard
```

## Stages (idempotent, run in order)

```
00 preflight   prove tools/auth/stacks exist BEFORE tearing anything down
10 teardown    terraform destroy, consumers before foundation (reverse dep order)
20 provision   terraform apply, foundation before consumers (forward dep order);
               sizing from the env (single_nat etc.) so dev != prod with no code fork
30 bootstrap   Argo app-of-apps -> the cluster syncs every workload
40 dataload    schema migrations + reference data (an empty DB is not "ready")
50 verify      platform-harness invariants + a live smoke probe ('/' not /health_check)
```

Each stage is idempotent: a halted run is fixed and re-run (optionally `--only "<stage> ..."`).
A reconstitution that ends without a green `verify` is not a reconstitution -- it is a fresh
outage, so `verify` is mandatory.

## Honest state / not yet wired

- **SSOT, not a side door.** Applies go through the real terraform stacks under `infra/`
  and (for stacks that cannot apply on arm64 -- the "Rosetta wall") the CI apply path via
  `RECON_APPLY_VIA_CI=1`. This orchestrates the sanctioned mechanisms; it never calls
  `aws` mutate directly.
- The `bootstrap`, `dataload`, and live `verify` steps require their wiring
  (`RECON_APPOFAPPS_MANIFEST`, `RECON_MIGRATE_CMD`, `RECON_SMOKE_URL`) and fail closed
  until provided -- they will not declare an env "ready" on a skipped step.
- prod `aws_account` is intentionally blank; prod cannot be applied until it is filled in.
- Built and to be proven on **dev** first, then the identical pipeline serves staging/prod
  once those are unfrozen -- env parity by parameter.
