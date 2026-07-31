# prod-preview bring-up runbook (first apply into the prod account 283694049553)

The gated sequence to stand up prod-preview. **Every step that mutates the prod account needs Tom's explicit
go** -- this is the first apply there. Real prod (the `seqtoid.org` maintenance page: CloudFront
`d6ocgph4zigyk` / bucket `maintenance.seqtoid.org`) is NEVER in scope; nothing here touches the apex.

## Ready (no action needed)
- Config: the full `prod-preview.*` block (account, VPC 10.150/16, DE=seqtoid-prod-preview, size/ha_profile,
  scale-down, Karpenter, taxon-full, external-dns zone Z06464922..., auth0/seed_users=dev).
- Reconstitute hooks: chamber-seed-prod-preview (clone dev), dataload-prod-preview (shared dev-mirror hooks).
- HA stacks (all gated on ha_profile/enable_karpenter, merged): Aurora Serverless v2 + multi-AZ + RDS Proxy,
  OpenSearch multi-AZ + masters, Karpenter (controller #46 + NodePool/EC2NodeClass #231), compute scale-down.
- TF backend: `backend.prod-preview.hcl` reuses `tfstate-283694049553` (exists, S3-native lock) + workspace
  `prod-preview`. No bootstrap needed.
- Survey: account is greenfield for the app; name-collision preflight trivially clear (see PROD-PREVIEW-DESIGN.md).

## Phase 0 -- prerequisites (small prod-account applies + one deploy PR; each gated)
0.1 **tf-apply GitHub Environment** for the workflows stack's CI apply channel (the workflows stack hits the
    arm64 Rosetta wall, so it applies via CI). The OIDC role `seqtoid-prod-preview-gha-tf-apply` is NOT a
    separate bootstrap -- the foundation stack (tf_apply_role.tf) creates it per-env, trusting the GitHub
    Environment `tf-apply-<env>`, so Phase 1's foundation apply provisions it automatically. The only
    pre-req here is creating the reviewer-gated `tf-apply-prod-preview` GitHub Environment in the repo
    settings (tf-apply.yml already lists `prod-preview` as an option). Needed only before the WORKFLOWS
    stack applies (Phase 1's other stacks apply locally on arm64).
0.2 **ECR repo + golden image**: create `283694049553.dkr.ecr.us-west-2.amazonaws.com/seqtoid-web` (0 repos
    today) and push the tested image (mirror from staging/dev, same as the earlier staging image mirror).
0.3 **ACM cert** for `prod.seqtoid.org` in us-west-2, DNS-validated via zone Z06464922... (none exists).
0.4 **WAF**: the deny-by-default regional Web ACL (UCSF egress allowlist + geofence). DRAFT lives at
    cypherid-web-infra/terraform/envs/prod-preview/web-waf/.
0.5 **seqtoid-sandbox bucket policy**: add `283694049553` (sandbox account 941377154785) for S3-import --
    mirrors the staging grant (see [[s3-import-iam-mirror-dev]]).
0.6 **Confirm app_service_account**: `helm template` the prod-preview release to read the SA name the chart
    emits; set `prod-preview.app_service_account` (blank today) so bootstrap pre-creates the IRSA SA.
0.7 **Deploy PR (cert + WAF)**: fill `REPLACE_PRODPREVIEW_CERT` + `REPLACE_PRODPREVIEW_WAF_ACL_ARN` in
    cypherid-web-infra values/seqtoid-web/prod-preview.yaml from 0.3/0.4. (Subnets wait for Phase 1.)

## Phase 1 -- provision the foundation + data tiers (gated apply)
    cd env-reconstitute
    RECON_APPLY_VIA_CI=1 ./reconstitute.sh prod-preview \
      --apply --only="preflight provision" \
      --reason "prod-preview first bring-up" --understand \
      --typed-confirm "reconstitute prod-preview"
Builds: foundation (VPC 10.150/16 + public/private subnets + EKS + Karpenter node role), search (OpenSearch
HA), data (Aurora Serverless v2 multi-AZ + RDS Proxy + Redis multi-AZ). The workflows stack routes through
the tf-apply CI channel (0.1). Verify each stack's plan BEFORE confirming apply (fail-closed).

## Phase 1.5 -- fill the public subnets (deploy PR)
Read the foundation's public subnet ids; fill `REPLACE_PRODPREVIEW_PUBLIC_SUBNETS` in prod-preview.yaml ->
merge. Now the ingress annotation is complete (cert + subnets + WAF).

## Phase 2 -- bootstrap (gated apply)
    ./reconstitute.sh prod-preview --apply --only="bootstrap" \
      --reason "..." --understand --typed-confirm "reconstitute prod-preview"
chamber-seed-prod-preview (clone dev's Chamber cross-account + repoint infra keys + fresh SECRET_KEY_BASE),
pre-create the app namespace + IRSA SA, install argocd + the addons (LBC/cert-manager/external-dns/argo-
rollouts/metrics-server/**Karpenter controller**), sync root-app-prod-preview -> the app + Karpenter CRs deploy.

## Phase 3 -- dataload (gated apply)
    ./reconstitute.sh prod-preview --apply --only="dataload" ...
Confirm the chart migrate + taxon-slice PreSync jobs, seed WDLs, seed **dev** users, run the **full** taxon
blue/green load (idempotent). All via the shared dev-mirror hooks.

## Phase 4 -- verify
- App serves HTTP 200 at the dark host `prod.seqtoid.org` (whitelist only).
- e2e: upload a sample, watch it auto-advance to CHECKED (the pipeline auto-finalize path, like staging).
- HA spot-checks: Aurora 2 instances across AZs behind RDS Proxy; OpenSearch 3 masters + 2 data; Karpenter
  provisions on load + consolidates to zero when idle; nodegroup floors at 1.
- Auth0: register `prod.seqtoid.org` callbacks; confirm a whitelisted UCSF login resolves to a seeded user.

## Rollback
`./reconstitute.sh prod-preview --apply --only="teardown" ...` (same gauntlet) tears the env down. State is
the isolated `prod-preview` workspace, so real prod state is never touched. Greenfield -> a failed bring-up
leaves no customer impact.

## Go / no-go gates
1. Tom's explicit go for EACH prod-account mutation (or a blanket go for Phase 0 + the reconstitute sequence).
2. Read every terraform plan before confirming apply (fail-closed; do not trust count=0 on a -refresh=false plan).
3. The typed phrase `reconstitute prod-preview` + `--reason` + `--understand` on every reconstitute --apply.
4. prod.seqtoid.org stays behind the deny-by-default WAF whitelist until explicitly opened.
