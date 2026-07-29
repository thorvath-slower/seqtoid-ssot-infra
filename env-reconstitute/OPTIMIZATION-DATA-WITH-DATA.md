# Reconstitute optimization: the "data-with-data" fast path (~65m -> ~30m)

Proven baseline (sandbox/support 941377154785 full re-spin, 2026-07-26): ~65 min end-to-end. The two
long poles are the taxon-load import (~32 min: 2.55M taxon_lineages rows via chunked row INSERTs) and the
OpenSearch heatmap domain creation (~15 min). This doc is the design for cutting that roughly in half
WITHOUT a seqtoid-web code change, by leaning on idempotency guards the app already has.

## Two mechanisms (per Tom, 2026-07-26)

The single `reconstitute.sh` command supports two operating modes over the SAME stacks:

- **A. Full from-scratch (default).** Spin every layer up from nothing, exercise it, tear it all down.
  This is the sellable-package / clean-room story and the "build it, blow it up by testing, blow it
  away" loop. Unchanged behavior. `RECON_MODE_TIER=full` (default).

- **B. Persistent-tier fast path (opt-in).** Leave the long-pole / rarely-changing layers UP between
  spins, and only tear down + rebuild the ephemeral layers. The single command still WIRES the
  persistent tier (an `apply` updates it in place when its config changed), and there is an explicit
  option to tear the persistent tier down too. `RECON_MODE_TIER=fast` + `RECON_PERSIST_TEARDOWN=1`.

## Tiers

| Tier | Stacks / resources | Why | Fast path (mode B) |
|------|--------------------|-----|--------------------|
| **Persistent** | `foundation` (VPC/EKS/KMS), `search` (OpenSearch heatmap domain, split out of `data`) | EKS cluster ~15-20m + OpenSearch domain ~15m to create; change rarely | kept up; `apply` updates in place; index data survives -> ES rebuild guard skips |
| **Ephemeral** | `data` (Aurora+Redis, restored from a data-seed snapshot), `app`, `addons`, `workflows` | fast to (re)create; carry the per-test state | torn down + rebuilt each spin |

The **data seed** (an Aurora cluster snapshot carrying the loaded rows) is itself a persistent artifact
that the ephemeral `data` stack restores FROM.

## Levers -> mechanisms

1. **Snapshot-restore Aurora (#1).** `data/` already has `db_snapshot_identifier` -> `db_restore`.
   `snapshot-data.sh` captures the loaded cluster (online, non-disruptive); `RECON_DB_SNAPSHOT` feeds it
   back on the next spin. Restored rows are present, so `taxon_lineage_slice:load_slice_if_needed`
   **skips the import gracefully** (`loaded >= min_rows` -> "skipping import", exit 0) -- saving the ~32m
   import AND unblocking the web-pod deploy (the taxon-load PreSync hook no longer runs the load). Applies
   to BOTH mechanisms (A can also restore-from-seed to skip the import). No app change.
   - Wiring: DONE -- `20-provision.sh` passes `-var=db_snapshot_identifier=$RECON_DB_SNAPSHOT` to `data`.
   - Tool: DONE -- `tools/snapshot-data.sh` (run before teardown while data is loaded).

2. **Aurora native `LOAD DATA FROM S3` (#2, deferred).** Replace the chunked row INSERTs in
   `taxon_lineage_slice:import_data_from_s3` with Aurora's S3 bulk load -> ~10-50x faster import. This is
   a seqtoid-web change; it speeds the from-scratch import for envs that DON'T restore from a seed.
   Independent of #1/#3. Not in this pass.

3. **Persistent OpenSearch (#3).** Split the heatmap domain out of `data/` into a new persistent `search/`
   stack that the fast path (mode B) does not tear down. The domain (and its 2.55M-doc index) survives
   between spins, so the ES rebuild guard (`in_sync = index exists && es_count == db_count`) **skips the
   rebuild** -- saving the ~15m domain creation AND the re-index. VPC-attached, so it lives in the
   persistent tier alongside `foundation` (the VPC stays up in mode B). No app change: `chamber-seed`
   already resolves `ES_ADDRESS` by domain name.

4. **Taxon-load as post-sync (#4, deferred).** Make the load a background job rather than a PreSync hook
   so the app comes up in minutes and taxon data fills in async. Largely mooted by #1 (restored rows make
   the PreSync a fast no-op) for the data-with-data path; keep for the from-scratch path. Not in this pass.

`#1 + #3` together ~halve it (~65 -> ~30m), no app change.

## Flags (single command)

- `RECON_DB_SNAPSHOT=<id>` -- restore `data` from this Aurora snapshot (skip the import). [WIRED]
- `RECON_MODE_TIER=full|fast` -- `full` (default, mechanism A) teardown+rebuild everything; `fast`
  (mechanism B) keep the persistent tier up, only cycle the ephemeral tier. [DONE -- lib/tiers.sh]
- `RECON_PERSIST_UPDATE=1` -- (fast only) provision ALSO re-applies the persistent tier to land config
  changes; otherwise it is skipped for speed. [DONE]
- `RECON_PERSIST_TEARDOWN=1` -- (fast only) teardown ALSO destroys the persistent tier (true full
  cleanup). [DONE]

## Implementation status

- [x] #1 provision wiring (`20-provision.sh` data-stack `db_snapshot_identifier`)
- [x] #1 snapshot tool (`tools/snapshot-data.sh`)
- [x] #1 data seed captured: `RECON_DB_SNAPSHOT=seqtoid-sandbox-dataseed` (2,550,746 taxon_lineages)
- [x] #3 split OpenSearch `data/` -> new `search/` stack. Cross-state migration (`state rm` in data +
      `import` in search) = 0-destroy; live domain never recreated (validated: search plan = tags only;
      data plan = output-only, "without changing any real infrastructure"). Heatmap index intact
      (taxon_lineages_alias, 2,550,746 docs, in sync). data keeps the domain only when
      `manage_opensearch=true` (default -> other envs unchanged); reconstitute passes `false`.
- [x] `search/` added to provision (after foundation) + teardown (before foundation) stack lists; data
      gets `-var=manage_opensearch=false` in both stages.
- [x] tier FILTER: `lib/tiers.sh` (recon_skip_provision / recon_skip_teardown) + `RECON_MODE_TIER=full|fast`
      wired into `20-provision.sh` (skip persistent unless `RECON_PERSIST_UPDATE=1`) + `10-teardown.sh`
      (keep persistent unless `RECON_PERSIST_TEARDOWN=1`); `00-preflight.sh` skips the live name-collision
      guard in fast mode (persistent + recycled ephemeral are expected); `reconstitute.sh` validates +
      surfaces the tier. Logic unit-tested across all flag combos.
- [ ] validate: a timed mode-B spin from the seed + persistent search (target ~30m). (Run:
      `RECON_MODE_TIER=fast RECON_DB_SNAPSHOT=seqtoid-sandbox-dataseed ./reconstitute.sh sandbox --apply ...`)

## Operational note

Since data no longer owns OpenSearch, a bare `terraform apply` in `data/` (default `manage_opensearch=true`)
would try to CREATE a second same-named domain and fail. Always apply data via the reconstitute (which
passes `manage_opensearch=false`) or pass it manually. This is sandbox-only: the `data/` backend
(`tfstate-941377154785-test`) has only the `sandbox` workspace.

## Ordering / safety

- Capture the data seed BEFORE any teardown (env must be up + loaded): `tools/snapshot-data.sh`.
- The OpenSearch split is a terraform STATE move (`terraform state mv` domain from `data` to `search`),
  NOT a destroy+recreate -- validate the plan shows 0 destroy on the domain before applying.
- Dev is never touched; this is sandbox-first, then the same wiring mirrors to the other envs.
