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

### Demo mode (`--demo`)

For a live, watchable spin-up. `--demo` changes only HOW progress is shown, never what runs:
milestone-only output, a live heartbeat over the long `terraform apply` stages (elapsed +
`done/planned` resource count + the resource currently being worked, so a multi-minute apply reads
as forward motion instead of a hang or a wall of raw logs), per-stage timing, and a bold
`LIVE -> <url>` finale once `verify` proves the endpoint serving.

**Pinned to the sandbox account.** A live demo must never disturb prod, so `--demo` is
deny-by-default to any env but `sandbox` (the idseq-support rehearsal account, `941377154785`), and
a `--demo --apply` additionally refuses `RECON_SKIP_ACCOUNT_CHECK=1`. The guarantee chain is:
`--demo` => env `sandbox` => the STS account guard proves we are in `941377154785` before anything is
created. (Demoing another env is possible but must be deliberate: `RECON_DEMO_ENV=<env>`.)

```bash
# the watchable "env gone -> env back -> hit the URL" story: fast tier is the sub-10-min path
RECON_MODE_TIER=fast ./env-reconstitute/reconstitute.sh --env sandbox --apply --demo
# -> ends on:  sandbox is LIVE in <N>m<SS>s  ->  https://sandbox.seqtoid.org/
```

Heartbeat cadence is `RECON_DEMO_HEARTBEAT_SECS` (default 15). Color auto-disables off a TTY or
under `NO_COLOR`. Raw per-stack apply logs stream to `/tmp/recon_tf_apply_<stack>.log` if you want
the full terraform detail on a second pane. A *from-absolute-scratch* full-tier build is ~30-65 min
(EKS + OpenSearch cold-create dominate); use the `fast` tier (persistent foundation/search kept up,
data restored from `RECON_DB_SNAPSHOT`) for a live audience.

## Guard model (per environment)

Strictness scales with blast radius. Every gate fails CLOSED -- a missing or malformed
config value is read as the strictest interpretation, so a typo can only make
reconstitution harder, never easier.

| Env | Posture | Gates required to `--apply` |
|---|---|---|
| **dev** | the playground -- enabled | one typed confirmation (`reconstitute dev`) |
| **sandbox** | isolated rehearsal account -- enabled | one typed confirmation (`reconstitute sandbox`) |
| **staging** | **HELD** while it is being refactored | *none reachable* -- `enabled=false` refuses even a plan |
| **prod** | maximum guards | typed phrase (`REBUILD PRODUCTION`) + reason + verified backup + approval token + explicit understand-flag; and `aws_account` must be filled in first |

The **account guard** runs for every env on any real action: it calls
`aws sts get-caller-identity` and refuses unless the account matches the env's expected
account (dev `491013321714`, sandbox `941377154785`, staging `030998640247`, prod TBD). This
is what stops you reconstituting the wrong environment because your AWS profile was pointed
elsewhere -- no cross-account, ever. (`RECON_SKIP_ACCOUNT_CHECK=1` is allowed only for an
offline plan.)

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
40 dataload    confirm the chart migrate-job + load reference data (an empty DB is not "ready")
50 verify      platform-harness invariants + a live smoke probe ('/' not /health_check)
```

Migrations are **chart-owned**: the seqtoid-web chart's `migrate-job` runs on Argo sync during
`bootstrap`, so `dataload` confirms that job completed and then loads reference data (the part
Argo does not do) via a per-env hook -- it does not re-run migrations itself.

Each stage is idempotent: a halted run is fixed and re-run (optionally `--only "<stage> ..."`).
A reconstitution that ends without a green `verify` is not a reconstitution -- it is a fresh
outage, so `verify` is mandatory.

## Wiring (per-env inputs, resolved from the SSOT)

`bootstrap` / `dataload` / live `verify` each need a per-env input. These are **resolved from
`config/envs.conf`** by `reconstitute.sh` -- the operator does not hand-pass them -- and an
explicit `RECON_*` env var still overrides for a one-off. `make env-reconstitute ENV=<env> --list`
prints what is wired.

| Input | Config key | Env override | Unwired behaviour |
|---|---|---|---|
| app-of-apps root manifest | `<env>.appofapps_manifest` (absolute or workspace-relative) | `RECON_APPOFAPPS_MANIFEST` | `bootstrap` fails closed on `--apply` |
| live smoke URL | `<env>.smoke_url` (probed at `/`) | `RECON_SMOKE_URL` | `verify` fails closed on `--apply` |
| data load (migrate-job confirm + reference data) | `hooks/dataload-<env>.sh` (executable) | `RECON_DATALOAD_CMD` | `dataload` fails closed on `--apply` |

dev's `appofapps_manifest` + `smoke_url` are wired; the dataload hook is authored when we do the
live dev wiring. staging's `smoke_url` is set but its manifest waits on the refactor + roadmap 493.
See `hooks/README.md` for the hook contract and `hooks/dataload.sh.example` for the shape.

## sandbox -- the isolated rehearsal env

`sandbox` (`idseq-support`, account `941377154785`) is a **separate account** used to rehearse the
one-button spin-up, so a destructive reconstitution never runs against live dev while testers are on
it. It has legacy artifacts we must not destroy; that is safe because **teardown/provision act on a
terraform workspace named `sandbox`**, so terraform only ever touches what it manages in that
workspace's state -- pre-existing artifacts are not in that state and are left alone.

First use is **spin-up only** (no teardown), to prove provisioning without any destroy:

```bash
make env-reconstitute ENV=sandbox APPLY=1 ONLY="preflight provision bootstrap dataload verify"
```

Pre-flight before that first `--apply`: bootstrap a terraform state backend in the sandbox account
(S3 + lock), give sandbox a non-overlapping VPC CIDR (dev is `10.132/16`), confirm the consumers
stack name-spaces its global-unique S3 buckets by env/account, and put a seqtoid-web image in sandbox
ECR. Until sandbox's app-of-apps root (`apps/sandbox`) and dataload hook exist, `bootstrap`/`dataload`
fail closed on `--apply` (plan runs end-to-end).

## Honest state / not yet wired

- **SSOT, not a side door.** Applies go through the real terraform stacks under `infra/`
  and (for stacks that cannot apply on arm64 -- the "Rosetta wall") the CI apply path via
  `RECON_APPLY_VIA_CI=1`. This orchestrates the sanctioned mechanisms; it never calls
  `aws` mutate directly.
- prod `aws_account` is intentionally blank; prod cannot be applied until it is filled in.
- Built and to be proven on **dev/sandbox** first, then the identical pipeline serves
  staging/prod once those are unfrozen -- env parity by parameter.
