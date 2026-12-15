variable "aws_region" {
  description = "AWS region to deploy into."
  type        = string
  default     = "us-east-1"

  validation {
    condition     = can(regex("^[a-z]{2}(-gov)?-[a-z]+-[0-9]+$", var.aws_region))
    error_message = "The aws_region value must be a valid AWS region name, for example us-east-1."
  }
}

variable "cluster_name" {
  description = "Name of the EKS cluster. Also used as the VPC name, the Karpenter discovery tag value and the prefix of IAM role names."
  type        = string
  default     = "opsfleet-poc"

  validation {
    # Kept short so that derived IAM role names stay below the 64 character limit.
    condition     = can(regex("^[a-z][a-z0-9-]{1,30}$", var.cluster_name))
    error_message = "The cluster_name value must be 2-31 characters: lowercase letters, digits and hyphens, starting with a letter."
  }
}

variable "kubernetes_version" {
  description = "EKS Kubernetes minor version. Pinned on purpose: upgrades are an explicit change, never a side effect of apply."
  type        = string
  default     = "1.37"

  validation {
    condition     = can(regex("^1\\.[0-9]+$", var.kubernetes_version))
    error_message = "The kubernetes_version value must be a minor version such as 1.37."
  }
}

variable "eks_addon_versions" {
  description = "Pinned EKS managed add-on versions. They must be compatible with kubernetes_version (aws eks describe-addon-versions --kubernetes-version <version> --addon-name <name>)."
  type = object({
    vpc_cni                = string
    kube_proxy             = string
    coredns                = string
    eks_pod_identity_agent = string
  })
  default = {
    vpc_cni                = "v1.23.3-eksbuild.3"
    kube_proxy             = "v1.37.0-eksbuild.48"
    coredns                = "v1.14.7-eksbuild.44"
    eks_pod_identity_agent = "v1.5.0-eksbuild.3"
  }
}

variable "vpc_cidr" {
  description = "IPv4 CIDR of the dedicated VPC. Subnets are derived from it: private /(prefix+3), public /(prefix+8)."
  type        = string
  default     = "10.42.0.0/16"

  validation {
    condition     = can(cidrnetmask(var.vpc_cidr)) && try(tonumber(split("/", var.vpc_cidr)[1]) >= 16 && tonumber(split("/", var.vpc_cidr)[1]) <= 20, false)
    error_message = "The vpc_cidr value must be a valid IPv4 CIDR with a prefix length between /16 and /20."
  }
}

variable "cluster_endpoint_public_access_cidrs" {
  description = "Public IPv4 CIDRs allowed to reach the EKS public API endpoint, for example [\"203.0.113.10/32\"]. Required: there is intentionally no default and 0.0.0.0/0 is rejected."
  type        = list(string)

  validation {
    condition     = length(var.cluster_endpoint_public_access_cidrs) > 0 && length(var.cluster_endpoint_public_access_cidrs) <= 40
    error_message = "Provide between 1 and 40 CIDRs (EKS limit) in cluster_endpoint_public_access_cidrs."
  }

  validation {
    condition     = alltrue([for cidr in var.cluster_endpoint_public_access_cidrs : can(cidrnetmask(cidr))])
    error_message = "Every entry in cluster_endpoint_public_access_cidrs must be a valid IPv4 CIDR such as 203.0.113.10/32."
  }

  validation {
    condition     = alltrue([for cidr in var.cluster_endpoint_public_access_cidrs : try(tonumber(split("/", cidr)[1]) > 0, false)])
    error_message = "Opening the EKS API to the whole Internet (0.0.0.0/0) is not allowed. Use your operator IP, for example <YOUR_PUBLIC_IP>/32."
  }
}

variable "system_node_instance_type" {
  description = "Instance type of the On-Demand system managed node group that hosts Karpenter and cluster add-ons."
  type        = string
  default     = "t3.medium"
}

variable "system_node_ami_release_version" {
  description = "Pinned EKS optimized AL2023 AMI release for the system node group (SSM: /aws/service/eks/optimized-ami/<k8s>/amazon-linux-2023/x86_64/standard/recommended/release_version)."
  type        = string
  default     = "1.37.3-20261210"
}

variable "project" {
  description = "Value of the Project tag applied to all resources."
  type        = string
  default     = "opsfleet-karpenter-poc"
}

variable "environment" {
  description = "Value of the Environment tag applied to all resources."
  type        = string
  default     = "poc"
}

variable "owner" {
  description = "Value of the Owner tag (a team name, not a person)."
  type        = string
  default     = "platform-team"
}
