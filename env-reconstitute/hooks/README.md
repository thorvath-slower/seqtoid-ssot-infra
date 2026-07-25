# env-reconstitute hooks

Per-env extension points for the actions that are richer than a single config value, or that
must assert something the harness cannot assume. A hook is picked up ONLY if it exists and is
executable (`chmod +x`); otherwise the owning stage fails closed on `--apply` (plan still runs).

Each hook is invoked as a subprocess and inherits the stage context:
`RECON_ENV`, `RECON_MODE` (`plan`|`apply`), `RECON_INFRA_DIR`, `RECON_ROOT`, `RECON_WORKSPACE`,
`RECON_SINGLE_NAT`. A hook MUST fail closed itself (`exit` non-zero) if it cannot prove its step.

## Recognized hooks

- `dataload-<env>.sh` -- run by the **dataload** stage. Migrations are chart-owned (the
  seqtoid-web migrate-job runs on Argo sync during bootstrap), so this hook should:
  1. Confirm the migrate-job for `<env>` completed (e.g. `kubectl -n <ns> wait --for=condition=complete job/<migrate-job>`).
  2. Load reference data (taxon lineage / NT / NR pointers) the app needs.
  Overridable for one-offs by `RECON_DATALOAD_CMD`.

- `verify-backup-<env>.sh` -- run by the **backup** guard (only for envs whose policy sets
  `require_backup_verified=true`, i.e. staging/prod). Must prove a recent recoverable backup
  exists (RDS snapshot, state backup, ...). Overridable by `RECON_BACKUP_VERIFIED=1`.

## Status

- `dataload-sandbox.sh` -- **DRAFTED** (executable). Confirms the chart PreSync Jobs
  (`<release>-migrate` + `<release>-taxon-load`) completed; it does not load data itself, because
  the chart owns both loads. Read-only. Runs on a real `ENV=sandbox --apply` against a stood-up
  cluster; until then plan reports it as wired.
- `dataload-dev.sh` -- not yet authored (comes with the live dev wiring). dev dataload fails closed
  on `--apply` until then.
- `verify-backup-<env>.sh` -- none yet (only staging/prod require it; both are HELD).

See `dataload.sh.example` for the shape of a load-style hook.
