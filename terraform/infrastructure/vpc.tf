module "vpc" {
  source  = "terraform-aws-modules/vpc/aws"
  version = "6.9.0"

  name = var.cluster_name
  cidr = var.vpc_cidr
  azs  = local.azs

  private_subnets = local.private_subnets
  public_subnets  = local.public_subnets

  # One NAT Gateway in the first AZ, shared by both private route tables.
  # POC trade-off: a single-AZ egress dependency plus cross-AZ data charges for
  # the second AZ. Production uses one NAT Gateway per AZ (see README).
  enable_nat_gateway     = true
  single_nat_gateway     = true
  one_nat_gateway_per_az = false

  # Required for the private EKS endpoint to resolve inside the VPC.
  enable_dns_hostnames = true
  enable_dns_support   = true

  # Nothing in this POC gets a public IP except the NAT Gateway (via its EIP).
  map_public_ip_on_launch = false

  public_subnet_tags = {
    "kubernetes.io/role/elb" = "1"
  }

  private_subnet_tags = {
    "kubernetes.io/role/internal-elb" = "1"
    # Karpenter EC2NodeClass subnetSelectorTerms match on this tag:
    # only the private subnets carry it, so worker nodes never land in public subnets.
    "karpenter.sh/discovery" = var.cluster_name
  }
}
