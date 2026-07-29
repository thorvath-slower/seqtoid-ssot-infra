# data stack -- the app's stateful backing services (Aurora MySQL + Redis) in the foundation's VPC.
terraform {
  required_version = ">= 1.6"
  required_providers {
    aws    = { source = "hashicorp/aws", version = ">= 5.0" }
    random = { source = "hashicorp/random", version = ">= 3.4" }
  }
}
