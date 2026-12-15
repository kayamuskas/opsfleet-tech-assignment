terraform {
  # terraform-aws-modules/eks v21 requires Terraform >= 1.5.7.
  required_version = ">= 1.5.7"

  # No backend block: state is intentionally local for this POC (one state file
  # per root module). See README "POC Decisions vs Production Alternatives" for
  # the S3 backend used in production.

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.75"
    }
  }
}
