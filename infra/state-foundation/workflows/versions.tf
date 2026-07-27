terraform {
  required_version = ">= 1.6"
  required_providers {
    aws = {
      source = "hashicorp/aws"
      # Pinned to v5.x: the vendored swipe module still uses the pre-v6 AWS Batch schema
      # (aws_batch_job_queue.compute_environments, aws_batch_compute_environment.compute_environment_
      # name_prefix), which v6 removed. This stack has its own provider, so the v6 foundation is
      # unaffected. Modernizing swipe's Batch resources to the v6 schema is a separate fork forward-fix.
      version = "~> 5.0"
    }
    # Used by alignment_fanout.tf to render the aligner launch template's cloud-boothook user data
    # (reusing swipe's container_instance_user_data). Already a transitive dep of the swipe module.
    cloudinit = {
      source  = "hashicorp/cloudinit"
      version = "~> 2.3"
    }
  }
}
