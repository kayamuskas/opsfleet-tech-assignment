output "aws_region" {
  description = "AWS region of the deployment."
  value       = var.aws_region
}

output "cluster_name" {
  description = "EKS cluster name."
  value       = module.eks.cluster_name
}

output "cluster_endpoint" {
  description = "EKS Kubernetes API endpoint."
  value       = module.eks.cluster_endpoint
}

output "cluster_version" {
  description = "EKS Kubernetes version."
  value       = module.eks.cluster_version
}

output "vpc_id" {
  description = "ID of the dedicated VPC."
  value       = module.vpc.vpc_id
}

output "availability_zones" {
  description = "The two AZs used by the VPC subnets."
  value       = local.azs
}

output "private_subnet_ids" {
  description = "Private subnets (EKS nodes, Karpenter discovery)."
  value       = module.vpc.private_subnets
}

output "public_subnet_ids" {
  description = "Public subnets (NAT Gateway only)."
  value       = module.vpc.public_subnets
}

output "nat_public_ips" {
  description = "Egress public IP(s) of the NAT Gateway."
  value       = module.vpc.nat_public_ips
}

output "karpenter_interruption_queue_name" {
  description = "SQS queue consumed by Karpenter for interruption handling."
  value       = module.karpenter.queue_name
}

output "karpenter_node_iam_role_name" {
  description = "IAM role for nodes launched by Karpenter (EC2NodeClass spec.role)."
  value       = module.karpenter.node_iam_role_name
}

output "karpenter_controller_iam_role_arn" {
  description = "IAM role assumed by the Karpenter controller through EKS Pod Identity."
  value       = module.karpenter.iam_role_arn
}

output "configure_kubectl" {
  description = "Command that adds this cluster to the local kubeconfig."
  value       = "aws eks update-kubeconfig --region ${var.aws_region} --name ${module.eks.cluster_name}"
}

output "karpenter_tfvars" {
  description = "Ready-to-use terraform.tfvars content for the ../karpenter root module."
  value       = <<-EOT
    aws_region                        = "${var.aws_region}"
    cluster_name                      = "${module.eks.cluster_name}"
    karpenter_interruption_queue_name = "${module.karpenter.queue_name}"
    karpenter_node_iam_role_name      = "${module.karpenter.node_iam_role_name}"
  EOT
}
