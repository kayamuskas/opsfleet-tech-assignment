# Credentials are taken from the standard AWS SDK chain (AWS_PROFILE, SSO,
# assumed role, environment variables). Nothing is configured or stored here.
provider "aws" {
  region = var.aws_region

  default_tags {
    tags = local.common_tags
  }
}
