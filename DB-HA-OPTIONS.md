# Database HA options for 99.999% prod — decision record

**Status: HELD for the full prod deployment.** prod-preview and the initial prod build proceed on **Aurora
MySQL Global Database** (four-nines-plus, zero app change, honors the 2026-06-25 customer sign-off on MySQL 8).
The distributed-SQL question below is revisited only if a hard, contractual 99.999% write SLA is confirmed —
and then via a compatibility spike, not a blind migration.

## The question

True 99.999% (~5 min downtime/year) for the WRITE path requires a genuinely active-active multi-region
datastore. Aurora MySQL (and Aurora PostgreSQL) are single-writer + failover, so they cannot reach it for
writes. This doc compares the realistic paths, their cost, and how close each gets. Sourced from current AWS
/ Cockroach / Yugabyte docs + pricing (2025-2026); workload assumed prod-shaped moderate (low-single-digit
TB, hundreds of QPS peak, 2-3 regions).

## The one-line tradeoff

Run-cost differences are small; the **migration cost is everything**. Staying on MySQL is four nines for
~$2-3k/mo and zero code change. The fifth nine forces a **multi-month re-platform off MySQL** onto distributed
SQL (reversing the MySQL-8 sign-off) — the engineering time dwarfs any monthly-bill delta.

## Comparison

| Option | Realistic availability | Run cost (2-3 region, prod-shaped) | App migration | Ops burden |
|---|---|---|---|---|
| **Aurora MySQL Global DB** | **~99.99% writes** (reads ~5 nines). RTO **minutes**, operator-triggered, lossy (seconds RPO). One unplanned regional failover/yr can exceed the 5-min budget. | **~$2-3k/mo** warm prod; **~$220-400/mo** Serverless v2 pre-prod | **Zero** — stays MySQL 8, `mysql2` + ActiveRecord unchanged | Trivial (managed) |
| **Aurora DSQL** | **True ~99.999%** (AWS "up to" SLA). Active-active multi-writer, **RPO ~0, no failover write-pause** | **~$3.5k/mo** central (band $1.5-8k); serverless, scales to zero, free tier | **Large** — MySQL->PG dialect **plus** DSQL subset: **no FKs, no triggers, no stored procs, no extensions**, txn caps (3k rows / 10 MiB / 5 min / 1 DDL), **OCC retry logic app-wide**. `ROW_NUMBER` heatmap query **survives**. Rails support early (official Ruby connector Mar 2026). Topology = 2 active + 1 witness | None (serverless) |
| **CockroachDB** (managed Advanced) | **Contractual 99.999%** (>=3 regions). Multi-active, **RPO = 0, RTO < ~9s** | **~$12-18k/mo** managed (RF5 replicated storage dominates); **~$4-6.5k/mo** self-host + license | **Large but cleaner** — MySQL->PG, but **FKs / views / sequences / window functions all supported**; mature `activerecord-cockroachdb-adapter` (Rails 7.1-8.1). Needs UUID PKs (no AUTO_INCREMENT) + transaction-retry loops | High if self-hosted (you operate a Raft consensus DB) |
| **YugabyteDB** (alt) | ~5 nines, RPO = 0, RTO seconds | ~$13k/mo managed; **~$4-6k self-host, Apache-2.0 $0 license (any revenue)** | Same MySQL->PG lift; highest PG compat (reuses PG execution layer) | High if self-hosted |

*Flagged-uncertain cost lines (all workload-dependent, ranges given): Aurora per-I/O, DSQL DPU compute,
Cockroach RF5 replicated storage. Validate against real query mix before committing.*

## Key findings

- **Postgres alone does not help.** Aurora PostgreSQL Global DB has the *same* single-writer failover gap as
  Aurora MySQL. The earlier V1/V3 Postgres app-variants were Aurora-Postgres ports — a partial head-start on
  the *dialect* port toward DSQL/Cockroach, **not** a five-nines solution by themselves.
- **The fifth nine is an engineering cost, not a dollar cost.** $2k -> $3.5k -> $12k/mo is noise next to a
  multi-month re-platform (UUID PK rework, pervasive transaction-retry plumbing, FK/trigger removal for DSQL),
  plus reversing a customer-signed-off decision and adopting a newer DB ecosystem.
- **Four nines may satisfy the real SLA.** 99.99% ~= 52 min/yr. True 99.999% (~5 min/yr) is fintech/telecom
  territory. Confirm whether the requirement is contractual or aspirational before paying for it.
- **`ROW_NUMBER()` (the heatmap dependency that hard-requires MySQL 8 today) survives on all three** PG-family
  targets — it is not a blocker for any option.

## Recommendation

1. **Ship Aurora MySQL Global DB for prod-preview / initial prod.** Four-nines-plus with regional-disaster
   survival, **zero app change**, ~$2-3k/mo, honors the MySQL-8 decision. This is what the prod-preview build
   (PROD-HA-MULTIREGION-DESIGN.md) assumes.
2. **Gate the fifth nine on a signed SLA, then a spike.** If true 99.999% active-active is a hard requirement,
   run a **2-3 week compatibility spike** of the actual schema against **DSQL** (cheapest to run, AWS-native;
   no-FK is the risk) and **CockroachDB** (pricier / more ops, but FK-complete + mature Rails adapter). The
   spike — not a guess — decides whether the migration is weeks or quarters, and which engine. Any move
   reverses the 2026-06-25 sign-off and needs fresh customer approval.

If forced to a default: **Aurora MySQL Global DB now**; greenlight the distributed-SQL spike only against a
signed SLA that says 99.99% is insufficient.

## Sources

Aurora Global DB failover/RPO/RTO + write-forwarding, Aurora SLA + pricing; Aurora DSQL FAQ/SLA, quotas,
Postgres-compatibility migration guide, Ruby connector, pricing; CockroachDB multiregion survival goals,
data-resilience, cloud SLA + pricing, licensing FAQ, activerecord-cockroachdb-adapter; YugabyteDB pricing +
docs. (Full URLs in the research thread that produced this doc.)
