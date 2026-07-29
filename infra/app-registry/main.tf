# =============================================================================
# app-registry/main.tf -- the PERSISTENT seqtoid-web image repo (support/sandbox account).
#
# WHY SEPARATE FROM THE FOUNDATION: the foundation's registries module makes NAMESPACED repos
# (seqtoid-sandbox/seqtoid-web) that are torn down + rebuilt every reconstitute cycle -- an ECR repo
# holding an image cannot even be destroyed without force_delete, and re-pushing the ~800MB image on
# every spin-up is wasteful. So the app image lives in its OWN persistent repo (like the ACM cert +
# the DNS zone are persistent edge), named the SIMPLE `seqtoid-web` the chart values expect.
#
# Encryption is AES256 (not the foundation KMS key) precisely so it does NOT depend on a reconstituted
# key. Tags are MUTABLE so `latest` can be re-copied as dev advances (the rehearsal pins tag: latest).
# =============================================================================

provider "aws" {
  region              = var.region
  allowed_account_ids = [var.account_id]
  default_tags {
    tags = {
      ManagedBy = "terraform"
      Stack     = "app-registry"
      Persists  = "across-reconstitute"
    }
  }
}

resource "aws_ecr_repository" "seqtoid_web" {
  name                 = var.repository_name
  image_tag_mutability = "MUTABLE"

  image_scanning_configuration {
    scan_on_push = true
  }

  encryption_configuration {
    encryption_type = "AES256"
  }
}

resource "aws_ecr_lifecycle_policy" "seqtoid_web" {
  repository = aws_ecr_repository.seqtoid_web.name
  policy = jsonencode({
    rules = [
      {
        rulePriority = 1
        description  = "Expire untagged images after 14 days"
        selection    = { tagStatus = "untagged", countType = "sinceImagePushed", countUnit = "days", countNumber = 14 }
        action       = { type = "expire" }
      },
      {
        rulePriority = 2
        description  = "Keep only the last 30 tagged images"
        selection    = { tagStatus = "any", countType = "imageCountMoreThan", countNumber = 30 }
        action       = { type = "expire" }
      },
    ]
  })
}
