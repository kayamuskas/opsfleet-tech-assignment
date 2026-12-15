provider "aws" {
  region = var.aws_region
}

# The cluster is looked up by name (see main.tf). Authentication uses the
# official exec flow: a fresh token is requested from `aws eks get-token`
# whenever the provider needs one. The aws_eks_cluster_auth data source is
# avoided because its token expires after 15 minutes, which a long Helm
# install/uninstall (waiting on Spot node termination) can exceed.
# Requires the AWS CLI v2 and the same AWS credentials as Terraform (AWS_PROFILE).
provider "helm" {
  kubernetes = {
    host                   = data.aws_eks_cluster.this.endpoint
    cluster_ca_certificate = base64decode(data.aws_eks_cluster.this.certificate_authority[0].data)

    exec = {
      api_version = "client.authentication.k8s.io/v1beta1"
      command     = "aws"
      args        = ["eks", "get-token", "--cluster-name", var.cluster_name, "--region", var.aws_region, "--output", "json"]
    }
  }
}
