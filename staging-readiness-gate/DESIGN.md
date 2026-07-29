# Staging Readiness Gate -- design

**Goal:** when an image digest is promoted dev -> staging, *prove* it is production-ready:
defect-free, regression-free, and resilient. Staging is the gate between dev and prod, so
the gate must be exhaustive enough that "it passed" is a real warrant, not a ritual.

**Date:** 2026-07-24
**Status:** DESIGN -- nothing wired to staging/prod. Dev-only exercise first, staging/prod
authored-and-HELD pending Tom sign-off.

---

## 1. The single most important design point

You already have most of the test legs. What you do **not** have is a *gate*.

| | `nightly-full-regime.yml` (exists) | Staging Readiness Gate (this doc) |
|---|---|---|
| Scope | a **branch/cadence** (whatever main is at 06:00 UTC) | a **specific image digest** |
| Blocking | no -- "does NOT hard-fail the run (exit 0)" | **yes** -- it is the promotion gate |
| Output | a summary report | a **signed evidence record** bound to the digest |
| Trigger | schedule | called by `promote-image.yml` before advancing staging |

Those are different jobs sharing the same legs. Building the gate = **parameterising the
regime by digest + adding a verdict**, not writing a second test suite.

The promotion machinery is already right: `promote-image.yml` resolves ONE immutable digest
and `promote-to-env.yml` advances GitOps to that digest behind a GitHub Environment approval.
The gate slots in as the thing that must be green *before* the staging Environment approval
is even offered.

---

## 2. Honest inventory of what exists

From `nightly-full-regime.yml`'s own header (epic roadmap 734):

**Real, runs today**
- `unit_coverage` -- full RSpec + Jest + coverage (roadmap 735). *Now at 97.2/94.8 Ruby, 96.1/96.2 Jest.*
- `data_integrity` -- `reference_data:integrity_check` rake gate (roadmap 741)
- `security_scan` -- gitleaks + trivy + brakeman (roadmap 740, SAST half)
- `contract_api` -- GraphQL SDL + snapshot drift + key REST endpoints (roadmap 742)

**Real but env-gated**
- `browser_e2e` -- Playwright journeys via `e2e-automation.yml` (roadmap 738)
- `pipeline_e2e_aupr` -- real SFN+Batch viral benchmark, AUPR >= 0.98 (roadmap 737)

**Stubs -- the actual build list**
- `integration_suite` (roadmap 736) -- MySQL8 + OpenSearch + Redis + LocalStack S3
- `load_soak` (roadmap 739) -- k6/Locust + latency SLOs
- `dast_zap` (roadmap 740) -- OWASP ZAP DAST
- `chaos_resilience` (roadmap 743) -- Karpenter evict / OpenSearch loss / DB failover
- `observability_alerting` (roadmap 744) -- synthetic signals prove alerts fire
- `report` alert-on-red routing (roadmap 745)

Other assets to compose, not rebuild: `sw-aupr-gate` / `sw-benchmark-gate`,
`cypherid-web-infra/deploy/chaos`, `seqtoid-web-test-harness`, `czid-infra/platform-harness`,
`auto-rerun-transient.yml`.

---

## 3. What "production-ready" decomposes into

Ten phases. Each answers a question that could otherwise only be answered in prod.

| # | Phase | Question it answers | Tier |
|---|---|---|---|
| 0 | **Artifact integrity** | Is this the exact artifact we tested? Signed, scanned, SBOM, no drift from the built digest? | HARD |
| 1 | **Schema & migration** | Do migrations apply to a **prod-shaped** DB, and can they roll **back**? | HARD |
| 2 | **Boot & config parity** | Does it boot with staging config? Every required env/SSM key present? No missing-initializer silent death? | HARD |
| 3 | **Contract surface** | GraphQL SDL + REST + job payloads unchanged (or intentionally versioned)? | HARD |
| 4 | **Functional e2e** | Do the real user journeys work end to end in a browser? | HARD |
| 5 | **Pipeline correctness** | Does the science still produce correct results? AUPR >= 0.98 on the benchmark. | HARD |
| 6 | **Data integrity** | Reference data (taxon lineage, NT/NR) consistent; no orphan taxids; index parity. | HARD |
| 7 | **Performance & soak** | Latency SLOs at expected concurrency; no leak/degradation over hours. | ADVISORY -> HARD on regression |
| 8 | **Resilience & recovery** | Survives node evict, DB failover, OpenSearch loss, dependency timeout -- **and recovers**. | HARD (subset) |
| 9 | **Security & compliance** | DAST, dependency CVEs, secrets, export-control fail-closed, authz matrix. | HARD |
| 10 | **Observability proof** | Synthetic fault -> alert actually fires and is routed. | ADVISORY |

### The only tiering is REAL vs TRANSIENT

Per Tom: *no regressions, no bugs -- any REAL failure is a whole failure.* So there is **no
advisory tier for defects**. Every phase is blocking. The load-bearing distinction is instead:

- **REAL failure** -> gate fails, cutover blocked, alert raised naming what and why.
  Includes performance/AUPR **regressions** -- a regression is a defect, not a warning.
- **TRANSIENT failure** -> infrastructure noise, not the artifact's fault. Auto-retried
  (section 4). Never silently passed: a phase that only passed on retry is recorded `FLAKY`.

Statistical phases (p95 latency, AUPR margin) still need a **baseline** to define "real": the
threshold answers *"is this a genuine regression or measurement noise?"*, not *"do we care?"*.
We always care. The baseline comes from the last green digest -- stored in the evidence record.

### Self-healing (designed for now, built later)

Tom's goal: certain failures should auto-remediate and retry rather than just failing. The
architecture supports it via a **remediation registry** -- `failure signature -> remediation
action -> re-run phase`. Examples: missing SSM key -> provision from the SSOT and retry;
migration lock held -> clear and retry; node capacity -> scale the pool and retry.

Two guardrails so this never masks defects:
1. A remediation may only fire for signatures on an **explicit allowlist**; anything unmatched
   is a REAL failure.
2. Every remediation is recorded in the evidence record (`remediated: [...]`). A phase that
   needed remediation is green **but visible** -- recurring remediations are a standing defect.

---

## 4. Transient-error recovery

Non-negotiable for a multi-hour suite. The rule: **retry infrastructure, never retry product defects.**

Classification at the step level:
- **Transient (auto-retry, max 3, exponential backoff):** image pull timeout, runner network
  blip, AWS throttling/5xx, k8s pod pending on capacity, ECR/GHCR auth expiry, docker daemon
  flake, OpenSearch cold-start timeout.
- **Deterministic (never retry):** assertion failure, non-2xx from the app itself, migration
  error, AUPR below threshold, contract drift, CVE finding.

Mechanics:
1. Per-phase retry budget with jittered backoff; a phase that passes only on retry is marked
   `FLAKY` in the record (passes the gate, but surfaces).
2. Reuse the existing `auto-rerun-transient.yml` pattern (`run_attempt < 3`, transient-only).
3. **Quarantine list** for known-flaky checks -- explicit, time-boxed, with an owner and expiry
   date. An expired quarantine entry fails the gate. This prevents permanent muting.
4. Idempotent phases: every phase must be safe to re-run from scratch (fresh namespace/schema).

---

## 5. The evidence record

The gate's real output is not a green check -- it is a **promotion evidence record**, a JSON
artifact bound to the digest and attached to the promotion PR:

```json
{
  "digest": "sha256:...",
  "sha_tag": "sha-1a2b3c4d",
  "gate_version": "1.0.0",
  "started_at": "...", "duration_s": 24100,
  "phases": [
    {"id":"migration","tier":"HARD","result":"PASS","attempts":1,"duration_s":420},
    {"id":"pipeline_aupr","tier":"HARD","result":"PASS","metric":{"aupr":0.9863,"threshold":0.98}},
    {"id":"load_soak","tier":"ADVISORY","result":"PASS","metric":{"p95_ms":812,"baseline_p95_ms":790,"delta_pct":2.8}},
    {"id":"chaos","tier":"HARD","result":"FLAKY","attempts":2,"note":"pod pending on capacity"}
  ],
  "verdict": "READY_FOR_STAGING",
  "waivers": [],
  "baseline_digest": "sha256:...(previous staging digest)"
}
```

Why it matters:
- It is the **warrant** for the human approving the staging/prod Environment gate.
- It carries the **baseline** for the next run's regression comparison.
- It makes "we tested it" auditable -- which is what you need when staging is the prod gate.

---

## 6. Runtime shape (overnight budget)

Target < 6h wall clock. Phases parallelise except where ordering is real.

```
  [0 artifact]                                  ~5m   (must be first)
        |
  [1 migration] --- [2 boot/config] --- [3 contract]        ~25m  (parallel)
        |
  deploy digest to an isolated staging-shaped namespace     ~15m
        |
  +----------------+----------------+----------------+
  [4 e2e]        [6 data]        [9 security/DAST]          ~60-90m (parallel)
  +----------------+----------------+----------------+
        |
  [5 pipeline AUPR]  (real SFN+Batch; the long pole)        ~2-4h
        |
  [7 load/soak]  ---- [8 chaos/recovery]                    ~90m (parallel, destructive)
        |
  [10 observability proof]                                  ~15m
        |
  verdict + evidence record
```

Ordering rationale: destructive phases (7,8) run **after** functional ones so a chaos-induced
failure never masquerades as a functional defect. AUPR is the long pole and starts as early as
its dependencies allow.

---

## 7. Where it runs -- the dark-color cutover gate

**The cutover is the gate.** The image is deployed into real staging infra but into the
**inactive (dark) color** of the blue/green pair. It is fully live-shaped -- real cluster, real
DB, real OpenSearch, real SFN/Batch -- but takes no user traffic. The suite runs against the
dark color. **The pingpong/canary cutover only fires if the verdict is green**; a red verdict
leaves the dark color parked and staging still serving the previous known-good version.

```
   stage.seqtoid.org > [ GREEN color: current known-good ]   <- users stay here throughout
                              (untouched)
   new digest > [ BLUE color: candidate, dark ]        <- the whole suite runs here
                              |
                       verdict green? yes> pingpong cutover, BLUE becomes live
                              |
                              no> park, alert, staging never moved
```

Why this beats an ephemeral clone: it is the *actual* target infra, so it also proves the
deploy itself -- chart rendering, migrations against the real schema, SSM/secret wiring, ingress,
IRSA. An ephemeral clone proves the image; the dark color proves the **release**.

### Destructive testing vs shared infrastructure

Pod-scoped chaos (kill/evict/throttle the dark color's pods) is contained. But some drills are
inherently shared-fate -- DB failover, OpenSearch loss, node-pool disruption -- and would hit the
live green color too. Two-part answer:

1. **Sequence it.** Shared-fate drills run in a dedicated destructive window, after the
   contained phases, when staging is understood to be under test.
2. **Make rebuild cheap** (section 7a). Destructive testing is only safe when the environment is
   disposable.

### 7a. Push-button environment reconstitution -- the prerequisite

Tom's requirement: *one command to blow away and spin up a fresh staging, ready to go*, with
dev / staging / prod all push-button deployable, architected in staging based on dev.

This is a **prerequisite for fearless destructive testing**, not a separate nice-to-have. If a
chaos drill corrupts staging and recovery is a manual multi-hour scramble, the drills will stop
being run. Target:

```
make env-reconstitute ENV=dev     # tear down + rebuild + seed + verify, one command, idempotent
```

Stages: teardown -> terraform apply (SSOT modules) -> cluster bootstrap (Argo app-of-apps) ->
schema load + reference data -> smoke verify -> report ready. Built and proven on **dev** first,
then mirrored to staging per env-parity doctrine -- never applied to staging while it is being
refactored.

---

## 8. Build plan

Sequenced so each step is independently useful and reviewable.

**Phase 1 -- make the gate real (no new tests)**
1. Extract the regime's legs into `reusable-readiness-phase.yml` taking `digest` + `phase`.
2. New `staging-readiness-gate.yml`: digest input, phase fan-out, tiered verdict, evidence record.
3. Wire `promote-image.yml` to require a green gate for the staging tier (behind a feature flag,
   default off, so nothing changes until you flip it).

**Phase 2 -- close the stub legs (highest defect-catching value first)**
4. `integration_suite` (roadmap 736) -- cross-component; catches the wiring bugs unit tests structurally cannot.
5. `chaos_resilience` (roadmap 743) -- reuse `deploy/chaos`; start with the 3 experiments that already work
   (E1/E3/E8), keep the CM-2.7.2-blocked ones out until the upgrade.
6. `load_soak` (roadmap 739) -- k6, SLOs baselined from current staging.
7. `dast_zap` (roadmap 740) -- ZAP against the ephemeral namespace.
8. `observability_alerting` (roadmap 744) -- synthetic fault -> assert alert fired.

**Phase 3 -- harden the verdict**
9. Baseline store + regression gating for advisory metrics.
10. Quarantine list with expiry.
11. Waiver mechanism (named human, reason, expiry) recorded in the evidence artifact.

---

## 9. Decisions (settled by Tom, 2026-07-24)

1. **Env parity.** dev / staging / prod mirror each other *functionally*; they differ only in
   resilience (prod: 3 nodes across AZs; staging: 2x2). A web image built on dev must drop
   straight into staging infra and serve `stage.seqtoid.org`, running every pipeline dev runs.
   => The gate tests the **same artifact in the same shape**, so a dev-passing image failing the
   staging gate is a real signal, not an environment artifact.
2. **Verdict = any real failure is a whole failure.** No regressions, no bugs. A failure gates
   promotion, blocks the cutover, and raises an alert naming what failed and why. There is no
   advisory tier for genuine defects (see section 3 -- the only tiering left is *real vs transient*).
3. **Staging takes destructive testing.** It is the final gate to prod: chaos, load to
   saturation, failure injection are all in scope.
4. **Scope.** `seqtoid-web` is the user-facing surface; the other repos exist to deliver it.
   Frontend, infra, and workflows/pipelines all have to be rock solid => the gate spans all
   three, not just the web image.
5. **Kitchen sink.** Throw everything at it.

### HARD CONSTRAINT -- nothing may touch staging

Staging is being prepared for a full refactor. **Nothing built here may reach staging.**
Enforcement, not convention:
- Every entrypoint takes an explicit `target_env` and a guard **fails closed** unless it is `dev`.
- No staging/prod secrets, vars, cluster contexts or GitOps paths are referenced anywhere.
- The gate is **not wired into `promote-image.yml`** at all yet.
- All work stays on a local branch, unpushed, per dev-only-staging-prod-gated.

---

## 10. What this does NOT prove

Being honest about the ceiling, so the gate is not oversold:
- It cannot prove absence of defects -- only absence of the defect classes it tests for.
- Prod-only variables remain: real user concurrency patterns, real data skew, real third-party
  behaviour (Auth0, LocationIQ, NCBI), multi-week resource leaks.
- A green gate means "no known regression and every tested invariant holds", which is the
  strongest claim a pre-prod gate can honestly make.
