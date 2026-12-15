# Inputs from Stage 1. Generate them with:
#   terraform -chdir=../infrastructure output -raw karpenter_tfvars > terraform.tfvars

variable "aws_region" {
  description = "AWS region of the Stage 1 deployment (output aws_region)."
  type        = string

  validation {
    condition     = can(regex("^[a-z]{2}(-gov)?-[a-z]+-[0-9]+$", var.aws_region))
    error_message = "The aws_region value must be a valid AWS region name, for example us-east-1."
  }
}

variable "cluster_name" {
  description = "EKS cluster name (Stage 1 output cluster_name). Also the karpenter.sh/discovery tag value on the private subnets and the node security group."
  type        = string

  validation {
    condition     = length(var.cluster_name) > 0
    error_message = "The cluster_name value must not be empty."
  }
}

variable "karpenter_interruption_queue_name" {
  description = "SQS interruption queue name (Stage 1 output karpenter_interruption_queue_name)."
  type        = string

  validation {
    condition     = length(var.karpenter_interruption_queue_name) > 0
    error_message = "The karpenter_interruption_queue_name value must not be empty."
  }
}

variable "karpenter_node_iam_role_name" {
  description = "IAM role name for Karpenter-launched nodes (Stage 1 output karpenter_node_iam_role_name)."
  type        = string

  validation {
    condition     = length(var.karpenter_node_iam_role_name) > 0
    error_message = "The karpenter_node_iam_role_name value must not be empty."
  }
}

# Stage 2 settings.

variable "karpenter_version" {
  description = "Version of the karpenter and karpenter-crd Helm charts. 1.15.x is the line that supports Kubernetes 1.37."
  type        = string
  default     = "1.15.4"

  validation {
    condition     = can(regex("^[0-9]+\\.[0-9]+\\.[0-9]+$", var.karpenter_version))
    error_message = "The karpenter_version value must be an exact chart version such as 1.15.4 (no ranges, no latest)."
  }
}

variable "node_ami_alias" {
  description = "EC2NodeClass AMI alias. Pinned to a specific EKS optimized AL2023 release so that node images change only on purpose; bumping it makes Karpenter replace nodes through drift."
  type        = string
  default     = "al2023@v20261210"

  validation {
    condition     = can(regex("^al2023@(latest|v[0-9]{8})$", var.node_ami_alias))
    error_message = "The node_ami_alias value must look like al2023@vYYYYMMDD (or al2023@latest)."
  }
}

variable "nodepool_cpu_limit" {
  description = "Maximum total vCPUs per NodePool. A guardrail against runaway provisioning, not a hard cost cap."
  type        = number
  default     = 16

  validation {
    condition     = var.nodepool_cpu_limit >= 4
    error_message = "The nodepool_cpu_limit value must be at least 4 so that one 4 vCPU node can always launch."
  }
}

variable "nodepool_memory_limit" {
  description = "Maximum total memory per NodePool (Kubernetes quantity)."
  type        = string
  default     = "64Gi"

  validation {
    condition     = can(regex("^[0-9]+(Mi|Gi|Ti)$", var.nodepool_memory_limit))
    error_message = "The nodepool_memory_limit value must be a quantity such as 64Gi."
  }
}
