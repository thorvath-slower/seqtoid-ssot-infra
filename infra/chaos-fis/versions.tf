# chaos-fis stack -- AWS FIS (Fault Injection Simulator) infra-layer chaos for the sandbox env.
# The runtime-agnostic path for faults Chaos Mesh cannot do cleanly on AL2023 (real node terminate,
# AZ interruption, RDS failover; and SSM-run network/disk faults that replace the residue-prone
# HTTPChaos/IOChaos). Standalone + persistent (targets by stable name/tag, spin-independent) -- NOT part
# of the reconstitute lifecycle.
terraform {
  required_version = ">= 1.6"
  required_providers {
    aws = { source = "hashicorp/aws", version = ">= 5.0" }
  }
}
