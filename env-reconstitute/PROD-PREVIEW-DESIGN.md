# prod-preview: a locked-down pre-prod inside the prod account

`prod-preview` is a prod-**shaped**, fully **isolated** environment that lives in the prod account
(283694049553) but never touches customer-facing prod (`seqtoid.org`). It exists to:

- exercise the whole promotion pipeline end-to-end where the real risks live (the prod account), and
- serve as the **last validation stage** before a real prod flip -- a "dark prod" the team can drive at
  `prod.seqtoid.org` and, when everyone is satisfied, promote so `seqtoid.org` tracks it.

It is the natural completion of the dev -> staging -> prod pipeline: dev/sandbox rehearse, staging
gates the artifact, and `prod-preview` is the final rehearsal in the real account before the flip.

## Why in the prod account (and why that is safe)

The point is to catch the failure modes that only appear in prod (its IAM, its quotas, its networking,
its data-shape) WITHOUT a customer ever being exposed. Since it is same-account, isolation is not by
account boundary -- it is by three deliberate walls, each independently sufficient to keep it off real
prod:

1. **Name isolation.** env=`prod-preview` + name_prefix `seqtoid` -> resources are `seqtoid-prod-preview-*`,
   terraform workspace `prod-preview`. NEVER the real prod names (`czid-prod`/`seqtoid-prod`). A **name-collision
   preflight** (preflight/check-name-collisions.sh) must prove no created name matches an existing
   prod resource before any apply. Same idea as the S3 bucket-naming audit, widened to EKS / IAM /
   RDS / ES / ALB names.
2. **Network isolation.** Own VPC `10.150.0.0/16` (confirm non-overlap vs the real prod CIDR once the
   prod account is surveyed). No peering to the prod VPC.
3. **Data isolation.** Its DB / S3 / OpenSearch hold **synthetic or sanitized data ONLY** -- never live
   customer data. This is the hard rule that makes "test pipelines without touching customer prod"
   literally true, and it keeps privacy + export-control posture intact.

The terraform workspace is a fourth backstop: `prod-preview` state is a distinct workspace in the
prod-account state bucket, so it cannot read or write the real prod workspace's state.

## Access: deny-by-default at the edge

`prod.seqtoid.org` is reachable only by an internal whitelist, layered fail-closed:

- **WAF IP allowlist** = UCSF egress CIDRs, on top of the existing export-control geofence WAF. Non-UCSF
  source IPs are blocked at the edge. DRAFTED: `cypherid-web-infra/terraform/envs/prod-preview/web-waf/`
  -- a DENY-BY-DEFAULT regional Web ACL (default action block; AWS Common Rule Set + a UCSF IPv4/IPv6
  allowlist as the only allow path). Empty allowlist = fail-closed (everyone blocked) until the CIDRs
  are filled. Its ARN feeds the ingress `wafv2-acl-arn` annotation.
- **Auth0 internal-UCSF group gate** -- only members of a designated group can complete login. The app
  already uses Auth0, so this is a rule + group, not new machinery.
- Optionally an ALB OIDC / basic-auth as a belt-and-suspenders second gate.

Deny by default: a request that is neither from a UCSF IP nor an authenticated whitelisted user gets
nothing. (Real prod `seqtoid.org` keeps its normal public posture -- only `prod.seqtoid.org` is gated.)

## The flip

`prod.seqtoid.org` is the **dark color** of prod's pingpong rollout -- the exact mechanism already built
for the readiness gate:

- The dark color runs at customer-weight 0 (no `seqtoid.org` traffic) but is fully reachable by the
  whitelist at `prod.seqtoid.org`.
- The staging-readiness-gate runs against it (dark deploy -> phases -> verdict).
- **"Flip when ready" = the pingpong promote** (a weight shift), not a rewire. On promote, `seqtoid.org`
  begins tracking that color; abort parks it. No DNS surgery, no redeploy.

So `prod-preview` is not a throwaway -- it is the pre-prod gate and the promotion's final step, in one.

## Cost

A full parallel prod is expensive. Keep it lean: `single_nat=true`, and scale-to-zero when idle (the
same off-hours pattern proposed for dev). It only needs to be warm when a candidate is being validated.

## Guard posture

Between dev and prod. Because it is in the prod account, any `--apply` demands a typed phrase
(`reconstitute prod-preview`), an explicit understand-flag, and a reason -- but NOT the full REBUILD
PRODUCTION gauntlet (there is no customer data to back up and no real-prod resource is touched). See the
`prod-preview` block in config/envs.conf.

## Read-only survey findings (2026-07-31, profile idseq-prod, account 283694049553)

The prod account is **greenfield for the app** -- it hosts ONLY the seqtoid.org DNS + the static
maintenance page + two support roles. The live production is NOT here. Concretely:

- **Network:** the ONLY VPC is the ControlTower default `172.31.0.0/16`. prod-preview's `10.150.0.0/16`
  (+ secondary `10.151.0.0/16`) do NOT overlap -> CIDRs confirmed. No app subnets/ALBs exist.
- **No app infra:** 0 EKS clusters, 0 RDS clusters, 0 OpenSearch domains, 0 ECR repos, 0 ALBs, 0
  `seqtoid-prod-preview*` / `czid-prod` IAM roles. Name-collision preflight is trivially clear (greenfield).
- **DNS (zone `Z06464922PQDH81TR7C2R` = seqtoid.org, same-account):** the apex `seqtoid.org` + `www` +
  `maintenance.seqtoid.org` all A-ALIAS to the maintenance-page CloudFront `d6ocgph4zigyk.cloudfront.net`
  (origin bucket `maintenance.seqtoid.org`). **`prod.seqtoid.org` does NOT exist -> free for prod-preview
  to claim** (external-dns upsert-only + txtOwnerId manages only that record; the apex stays untouched).
  `envs.conf prod-preview.external_dns_zone_id` is now filled with this zone.
- **No prod chamber:** 0 `/idseq-prod-web` SSM params -> confirms chamber-seed-prod-preview correctly clones
  DEV, not a (nonexistent) prod chamber.

What must be CREATED at bring-up (each an apply to the prod account -- gated, needs explicit go):
1. TF state backend for the prod-preview workspace (fill the KMS ARN in backend.prod-preview.hcl).
2. `REPLACE_PRODPREVIEW_CERT`: a us-west-2 ACM cert for `prod.seqtoid.org` (DNS-validated via Z06464922...);
   none exists (the apex/maintenance certs are CloudFront/us-east-1).
3. `REPLACE_PRODPREVIEW_WAF_ACL_ARN`: the deny-by-default allowlist Web ACL (UCSF egress CIDRs) + geofence;
   the only existing regional WAF is `seqtoid-mailing-list-waf` (unrelated).
4. `REPLACE_PRODPREVIEW_PUBLIC_SUBNETS`: filled after the prod-preview foundation builds the 10.150/16 VPC.
5. The seqtoid-web ECR repo in the prod account (golden-image target) -- 0 repos today.
6. Add the prod-preview account (283694049553) to the `seqtoid-sandbox` bucket policy (sandbox account
   941377154785) for the S3-import feature -- mirrors the staging grant (see [[s3-import-iam-mirror-dev]]).
7. Whitelist: the UCSF egress CIDR set (WAF) + the Auth0 internal-UCSF group; register `prod.seqtoid.org`
   in the dev Auth0 app callbacks.

CONSTRAINT: everything here is DRAFT / plan only. No apply touches the prod account without an explicit
go, and real prod (`seqtoid.org` maintenance page) is never in scope.
