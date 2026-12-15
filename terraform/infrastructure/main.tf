locals {
  common_tags = {
    Project     = var.project
    Environment = var.environment
    ManagedBy   = "terraform"
    Owner       = var.owner
  }

  # Two AZs that need no opt-in and offer the system node instance type
  # (for example, t3.medium is not offered in every us-east-1 AZ).
  # Sorted for a deterministic choice across plans.
  azs = slice(
    sort(tolist(setintersection(
      toset(data.aws_availability_zones.available.names),
      toset(data.aws_ec2_instance_type_offerings.system.locations),
    ))),
    0, 2
  )

  # With the default 10.42.0.0/16:
  #   private: 10.42.0.0/19, 10.42.32.0/19   (nodes and pods, VPC CNI uses one IP per pod)
  #   public:  10.42.128.0/24, 10.42.129.0/24 (NAT Gateway and future load balancers only)
  private_subnets = [for index, _ in local.azs : cidrsubnet(var.vpc_cidr, 3, index)]
  public_subnets  = [for index, _ in local.azs : cidrsubnet(var.vpc_cidr, 8, 128 + index)]
}

data "aws_availability_zones" "available" {
  state = "available"

  # Exclude Local Zones and Wavelength Zones.
  filter {
    name   = "opt-in-status"
    values = ["opt-in-not-required"]
  }
}

data "aws_ec2_instance_type_offerings" "system" {
  location_type = "availability-zone"

  filter {
    name   = "instance-type"
    values = [var.system_node_instance_type]
  }

  lifecycle {
    postcondition {
      condition = length(setintersection(
        toset(self.locations),
        toset(data.aws_availability_zones.available.names),
      )) >= 2
      error_message = "Fewer than two standard AZs in this region offer the system node instance type. Choose another region or system_node_instance_type."
    }
  }
}
