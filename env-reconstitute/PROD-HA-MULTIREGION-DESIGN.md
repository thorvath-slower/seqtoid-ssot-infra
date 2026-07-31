# prod-preview + prod: multi-region active-active for 99.999%

`prod-preview` is configured as a **full mirror of dev** (dev users seeded, dev taxon + OpenSearch data
stood up, every pipeline wired -- exactly like env-staging) that is **reconstitute-able on demand**. The
ONLY difference from the other envs is availability: it is engineered for **99.999% uptime** -- demand-driven
autoscaling across the whole stack and enough baked-in failover that it never has to go down, not even for
patching. Real `prod` is the SAME configuration with four knobs flipped (see "prod = a minor tweak").

> **Doctrine:** everything here is AUTHORED AND HELD. No apply touches the prod account (283694049553)
> without an explicit go + prod creds. prod-preview is same-account-isolated from legacy prod and the
> `seqtoid.org` maintenance page by name + network + data + TF-workspace walls (see PROD-PREVIEW-DESIGN.md).

## Why the target forces multi-region

99.999% is ~5 min of downtime/year. A single region cannot honestly hit it: one Aurora writer failover
(~20-40s) or one AZ/edge event exceeds the annual budget. Realistic single-region ceiling is ~99.95-99.99%.
**True five nines requires multi-region active-active.** Decision (Tom): commit to multi-region now.

### The write-path caveat (read this)

The app hard-requires **MySQL 8** (ROW_NUMBER etc.). Aurora MySQL has **no true multi-master** (RDS
multi-writer is deprecated; Aurora DSQL is Postgres-only). So "active-active" here means:

- **Active-active** for the read / compute / edge tiers (both regions serve live traffic), and
- **Single-writer + write-forwarding** for the DB: the secondary region forwards writes to the primary
  writer over the Aurora Global Database backbone (RPO ~1s), with **health-checked promotion** of the
  secondary to writer on a primary-region loss (RTO ~1 min).

If symmetric multi-master writes are ever a hard requirement, that is a datastore change (not a config
tweak) and is out of scope for this design.

## Regions

- **Primary:** `us-west-2` (where dev/staging/all current data live -- shortest replication + data-gravity).
- **Secondary:** `us-east-2` (geographically separated; lower blast-radius than us-east-1). Confirm on survey.

Both regions are ALWAYS warm and serving. Latency-based Route53 (health-checked) or AWS Global Accelerator
(anycast, sub-minute failover) fronts `seqtoid.org` -> the two regional ALBs. A region that fails its health
check is withdrawn instantly; the survivor carries 100%.

## The stack, per tier -- how it scales AND how it survives

| Tier | Autoscaling (respond to demand, no hard-set values) | Resilience / failover |
|------|------|------|
| **Compute (EKS)** | Karpenter provisions/deprovisions nodes by real pending-pod demand; HPA/KEDA scale pods on CPU + SQS queue-depth. Up to demand, back down as it weans. | EKS cluster per region; multi-AZ non-burstable prod node pools; PodDisruptionBudgets so drains never drop below quorum. |
| **Database** | **Aurora Serverless v2** -- ACUs autoscale min->max with load (the "no hard values" answer). | **Aurora Global Database** (us-west-2 writer + us-east-2 reader w/ write-forwarding); multi-AZ in each region; **RDS Proxy** so failover is transparent to the app; automated + health-checked regional promotion. |
| **Search (OpenSearch)** | Storage auto-scales; UltraWarm optional for cold indices. | Per-region domain, multi-AZ zone-aware, 3 dedicated master nodes (quorum). Cross-cluster replication (CCR) leader->follower, OR each region re-indexes from its own Aurora reader (we own taxon-load -- deterministic). *Note: instance-count changes are blue/green, not second-by-second elastic -- the one non-instant-elastic layer.* |
| **Cache (Redis)** | Reader auto-scaling on the replication group. | ElastiCache Multi-AZ automatic failover per region; **Global Datastore** for cross-region, OR per-region (cache is regenerable). |
| **Edge / Ingress** | ALB scales itself; WAF/geofence at the edge. | Multi-AZ, cross-zone ALB per region; **ping-pong blue/green** (Argo Rollouts) for zero-downtime deploys; Global Accelerator / Route53 health checks for cross-region failover. |
| **Object store (S3)** | n/a (elastic by nature). | **Cross-Region Replication** of reference (taxon/NT/NR) + sample buckets; Multi-Region Access Point for a single logical endpoint. |
| **Pipeline (SFN + Batch)** | Batch compute envs SPOT+on-demand, min 0 -> scale to demand across AZs (fan-out already built). | Regional by nature: a run is **region-sticky** (whole run stays in the region it started, keyed by sample) and **idempotently re-driven** in the survivor on a region loss (inputs live in replicated S3). |

## Zero-downtime patching / maintenance (the "never down, even for patching" part)

Availability (five nines) and never-taking-downtime-for-maintenance are separate problems; the second is
mechanism, and it is fully in reach:

- **App:** Argo Rollouts ping-pong blue/green -- new color up, health-gated, weight-shift promote, instant
  abort/rollback. Already built + hardened (the dev 503 ping-pong fix).
- **DB engine upgrades:** Aurora **blue/green deployments** -- a synchronized green cluster on the new
  version, switchover in ~1 min. Minor patches ride multi-AZ failover.
- **Nodes / OS / K8s:** Karpenter drift + surge with PDBs; managed rolling. No full-cluster maintenance window.
- **OpenSearch config changes:** AWS runs these as internal blue/green -- effectively zero-downtime.
- **Cross-region drain:** for anything genuinely disruptive, drain a region (health-check it out), patch it
  dark, re-add it -- the other region serves 100% throughout.

## Reconstitute: how a multi-region env is (re)built

The current reconstitute is single-region (6 stacks: foundation/search/data/app/addons/workflows, keyed on
`RECON_REGION`). Multi-region adds two things:

1. **Per-region runs.** The existing 6-stack pipeline runs once per region in the pair (`RECON_REGION`
   iterated), each producing a full regional env. Region-specific CIDRs from a `region_pair` policy so the
   two VPCs never overlap (and never overlap legacy prod).
2. **A new `global` stack** (runs once, region-agnostic): the Aurora Global Database that ties the two
   regional clusters into one writer+reader topology; S3 CRR rules + Multi-Region Access Point; Route53
   health-checked / Global Accelerator front for `seqtoid.org`; OpenSearch CCR (if chosen over re-index).
   The regional `data` stacks join the global cluster as members rather than each creating a standalone one.

`reconstitute.sh <env>` orchestrates: global stack -> per-region (foundation..workflows) -> per-region
dataload (dev users, full taxon, WDLs -- the hooks we already have, parameterized per region) -> global
cutover (health checks green, weights set) -> verify. One command, whole multi-region env, reproducible.

## prod = a minor tweak

`prod-preview` and real `prod` share ONE configuration. `prod` differs only in:

1. **account / domain** -- (still 283694049553 unless a dedicated prod account) + apex `seqtoid.org` vs the
   dark `prod.seqtoid.org`.
2. **edge** -- prod-preview keeps the deny-by-default WAF whitelist (UCSF CIDRs + Auth0 internal group);
   prod drops the whitelist for the normal public posture (geofence WAF stays).
3. **guards** -- prod carries the full `REBUILD PRODUCTION` gauntlet (typed phrase, verified backup,
   approval token, understand-flag); prod-preview is the middle posture.
4. **data** -- prod-preview is dev-seeded / synthetic; prod holds real customer data (greenfield at launch).

Resiliency, autoscaling, region pair, and every stack are IDENTICAL. Launching prod = flip those four knobs.

## Phased build (each phase authored + held; applies are separately gated)

- **P1 -- dev-mirror + single-region HA base (per region).** prod-preview reconstitutes like staging (dev
  users, full taxon + OpenSearch, pipelines, `deployment_environment=seqtoid-prod-preview` isolation) with
  the HA/autoscaling profile: Aurora Serverless v2 multi-AZ + RDS Proxy, Karpenter/HPA, multi-AZ OpenSearch
  + masters, ElastiCache auto-failover, ping-pong. This is the foundation both regions and real prod reuse.
- **P2 -- the global tier.** Aurora Global Database (write-forwarding), S3 CRR + MRAP, Route53/Global
  Accelerator health-checked front, OpenSearch CCR (or per-region re-index), cross-region ECR for the golden
  image. Pipeline region-stickiness + idempotent re-drive.
- **P3 -- golden-image promotion staging -> prod-preview -> prod.** Wire `gitops-promote.yml`'s prod leg
  (Argo Rollouts pause + manual promote); gate on benchmarks (AUPR >= 0.98 on real SFN+Batch), the Node-
  parity oracle, and the readiness gate before the digest is promoted to both regions.
- **P4 -- survey + apply (needs prod creds + go).** Read-only prod-account survey (confirm CIDRs for the
  region pair + collision preflight; locate exactly how the `seqtoid.org` maintenance page is served so it
  is provably untouched), then apply prod-preview dark, run the readiness gate, then flip.

## Open sub-decisions (fold into P1/P2)

- Secondary region: `us-east-2` (recommended) vs `us-east-1`.
- Cross-region search: OpenSearch CCR vs per-region re-index from the regional Aurora reader (recommended --
  we own taxon-load and it avoids a CCR dependency).
- Global front: AWS Global Accelerator (faster, anycast) vs Route53 latency + health checks (cheaper).
- Cost lever: prod-preview scale-to-near-zero when idle (Serverless v2 low ACU floor + Karpenter to zero)
  vs always-warm. Real prod is always-warm regardless.
