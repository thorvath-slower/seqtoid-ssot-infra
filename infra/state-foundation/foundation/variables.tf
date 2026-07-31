# =============================================================================
# foundation/variables.tf — inputs for the shared (cloud-edition) foundation
# =============================================================================

variable "region" {
  description = "AWS region for the foundation."
  type        = string
  default     = "us-west-2"
}

variable "name_prefix" {
  description = "Prefix for all foundation resources."
  type        = string
  default     = "czid"
}

variable "environment" {
  description = "Environment this foundation serves (dev|staging|prod). Drives naming/sizing/state key prefix."
  type        = string
  default     = "prod"
}

# --- Networking ---------------------------------------------------------------
variable "vpc_cidr" {
  description = "VPC CIDR (a /16)."
  type        = string
  default     = "10.40.0.0/16"
}

variable "az_count" {
  description = "Number of AZs to spread across."
  type        = number
  default     = 3
}

variable "single_nat_gateway" {
  description = "One shared NAT (dev) vs one per AZ (prod HA)."
  type        = bool
  default     = false
}

# --- EKS ----------------------------------------------------------------------
variable "eks_cluster_version" {
  description = "EKS control-plane Kubernetes version."
  type        = string
  default     = "1.30"
}

variable "eks_node_instance_types" {
  type    = list(string)
  default = ["m6i.large"]
}

variable "eks_node_min_size" {
  type    = number
  default = 2
}

variable "eks_node_max_size" {
  type    = number
  default = 6
}

variable "eks_node_desired_size" {
  type = number
  # 4 (was 3): the app workload fills ~2 of 3 m6i.large nodes, leaving no room for a 2nd seqtoid-web
  # replica on a SEPARATE node (the chart's HARD hostname topology spread). Unlike dev's Karpenter, this
  # managed nodegroup does not auto-provision to satisfy an unschedulable pod, so HA web (>=2 replicas on
  # different nodes) needs the extra node. Surfaced by the chaos gameday's single-replica finding.
  default = 4
}

variable "eks_public_access_cidrs" {
  description = "CIDRs allowed to reach the public API endpoint. Tighten in prod."
  type        = list(string)
  default     = ["0.0.0.0/0"]
}

# --- GitHub Actions OIDC (least-privilege deploy, no static keys) -------------
# github_orgs is the canonical input: the OIDC deploy-role trusts every listed org.
# During the merge-back transition (CZID-81/26) we trust the thorvath-slower fork (active development +
# CI) AND the live IT-Academic-Research-Services org (main + integration merged back there), so deploys
# work from either while the team cuts over. jsims-slower is also kept: Jay still deploys his own live
# staging env from that org, so dropping it would break him.
variable "github_orgs" {
  description = "GitHub orgs allowed to assume the OIDC deploy role (fork + merged-back upstream + jsims)."
  type        = list(string)
  default     = ["thorvath-slower", "IT-Academic-Research-Services", "jsims-slower"]
}

# Retained for back-compat with any caller that still sets a single org. Folded into
# the trust alongside github_orgs (empty default = ignored). Superseded by github_orgs
# (jsims-slower now lives in that list, since Jay still deploys from it).
variable "github_org" {
  description = "DEPRECATED -- use github_orgs. Optional single legacy org, folded into the trust."
  type        = string
  default     = ""
}

variable "github_deploy_repos" {
  description = "Repos allowed to assume the deploy role via OIDC (e.g. [\"cypherid-web-infra\"])."
  type        = list(string)
  default     = ["cypherid-web-infra", "cypherid-workflow-infra"]
}

variable "github_deploy_ref" {
  description = "Git ref the deploy role is scoped to (branch protection in IAM)."
  type        = string
  default     = "refs/heads/main"
}

# The pipeline's deployment_environment (see workflows stack). Foundation needs it ONLY to scope the
# tf-apply role's IAM permissions to this env's isolated swipe roles (idseq-swipe-<deployment_environment>-*)
# rather than the broader idseq-swipe-* which, in a shared account, would overlap a live legacy env's roles.
# Blank -> environment (unchanged for envs that do not isolate).
variable "deployment_environment" {
  type    = string
  default = ""
}

# --- GitHub Actions terraform-apply role (see tf_apply_role.tf) ----------------
variable "create_tf_apply_role" {
  description = "Create the GitHub Actions OIDC terraform-apply role for this env (tf_apply_role.tf)."
  type        = bool
  default     = true
}

variable "tf_apply_org" {
  description = "GitHub org that owns the ssot-infra repo the tf-apply workflow runs in (OIDC trust)."
  type        = string
  default     = "IT-Academic-Research-Services"
}

variable "tf_apply_repo" {
  description = "Repo the tf-apply workflow runs in; the OIDC sub is repo:<org>/<repo>:environment:tf-apply-<env>."
  type        = string
  default     = "seqtoid-ssot-infra"
}

variable "tf_apply_managed_policy_arns" {
  description = "Policy ARNs to attach to the tf-apply role. FAIL-CLOSED default [] = inert until a reviewed policy is set."
  type        = list(string)
  default     = []
}

variable "create_tf_bootstrap_role" {
  description = "Create the privileged GitHub Actions OIDC foundation-bootstrap role for this env (tf_bootstrap_role.tf). Off = foundation stays a local-admin apply for this env."
  type        = bool
  default     = true
}

variable "tf_bootstrap_managed_policy_arns" {
  description = "Managed policy ARNs on the foundation-bootstrap role. Default PowerUserAccess + IAMFullAccess: foundation needs full IAM (it creates the tf-apply role, IRSA roles, the rds-proxy role, the GitHub OIDC provider) and broad service access, but this deliberately withholds Organizations/account/billing that AdministratorAccess would add. The reviewer-gated tf-bootstrap-<env> Environment + foundation-only workflow pinning are the real control."
  type        = list(string)
  default = [
    "arn:aws:iam::aws:policy/PowerUserAccess",
    "arn:aws:iam::aws:policy/IAMFullAccess",
  ]
}

# --- Registries ---------------------------------------------------------------
variable "ecr_repositories" {
  type = list(string)
  # NOT seqtoid-web: the app image lives in a PERSISTENT, simple-named `seqtoid-web` repo (see
  # infra/app-registry/) that survives reconstitute, which is what the chart values pull. A foundation
  # copy would be a redundant namespaced repo (seqtoid-<env>/seqtoid-web) the app never uses AND would
  # false-trip the name-collision preflight against the persistent repo.
  default = ["graphql-federation", "seqtoid-workflows"]
}

# ECR pull-through cache rules for public base images (GA-#511). Defaults in the
# registries module to a single Docker Hub rule (the only upstream our builds
# use); override per-account here if a stack needs extra upstreams.
variable "ecr_pull_through_cache_rules" {
  description = "Per-account override for the registries module's ECR pull-through cache rules. See modules/registries/variables.tf for the shape and Docker Hub default."
  type = map(object({
    ecr_repository_prefix = string
    upstream_registry_url = string
    authenticated         = bool
  }))
  default = {
    dockerhub = {
      ecr_repository_prefix = "docker-hub"
      upstream_registry_url = "registry-1.docker.io"
      authenticated         = true
    }
  }
}

variable "tags" {
  description = "Extra tags merged into every resource."
  type        = map(string)
  default     = {}
}

variable "create_github_oidc_provider" {
  description = "Create the account-global GitHub Actions OIDC provider. Set false when the account already has one (a singleton per URL) -- the foundation then data-sources it. Default true (fresh account)."
  type        = bool
  default     = true
}

# --- Observability (CZID-364) -------------------------------------------------
variable "enable_container_insights" {
  description = <<-EOT
    Enable the amazon-cloudwatch-observability EKS addon (Container Insights) in
    the foundation eks module. Publishes node/pod metrics that the EKS baseline
    alarms depend on. Opt-in per env (per-node CloudWatch cost; only reconciles
    once nodes are Ready) — apply deliberately (Bucket B).
  EOT
  type        = bool
  default     = false
}

variable "enable_eks_alarms" {
  description = <<-EOT
    Create the baseline EKS CloudWatch alarms (node NotReady / low node count /
    pods failed / node CPU+memory in monitoring-eks.tf, plus the control-plane
    apiserver-5xx alarm in monitoring-eks-controlplane.tf). The node/pod alarms
    require enable_container_insights so the ContainerInsights metrics exist; the
    control-plane 5xx alarm only needs cluster audit logging (already enabled).
    Keep false until the cluster (+ addon, for the node/pod alarms) is live.
  EOT
  type        = bool
  default     = false
}

variable "eks_apiserver_5xx_threshold" {
  description = <<-EOT
    Sum of apiserver 5xx audit entries over the alarm period (5m) above which the
    EKS control-plane 5xx alarm fires. Conservative default; tune once a real
    baseline is observed. Only used when enable_eks_alarms = true.
  EOT
  type        = number
  default     = 10
}
