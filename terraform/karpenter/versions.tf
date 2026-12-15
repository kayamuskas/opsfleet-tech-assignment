terraform {
  required_version = ">= 1.5.7"

  # No backend block: local state, separate from ../infrastructure on purpose.
  # The two root modules are coupled only through input variables, so moving
  # either state to S3 later does not break the link.

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.75"
    }
    helm = {
      source  = "hashicorp/helm"
      version = "~> 3.3"
    }
  }
}
