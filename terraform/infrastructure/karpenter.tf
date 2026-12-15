# AWS-side dependencies of Karpenter. The Kubernetes side (Helm chart,
# EC2NodeClass, NodePools) lives in the separate ../karpenter root module.
module "karpenter" {
  source  = "terraform-aws-modules/eks/aws//modules/karpenter"
  version = "21.30.2"

  cluster_name = module.eks.cluster_name

  # Controller IAM role, bound to kube-system/karpenter through EKS Pod Identity.
  # The trust policy is additionally scoped to this cluster (aws:SourceArn).
  iam_role_name                 = "${var.cluster_name}-karpenter-controller"
  iam_role_use_name_prefix      = false
  iam_role_source_arn_condition = true
  iam_policy_name               = "${var.cluster_name}-karpenter-controller"
  iam_policy_use_name_prefix    = false

  create_pod_identity_association = true
  namespace                       = "kube-system"
  service_account                 = "karpenter"

  # Node IAM role for instances launched by Karpenter. It is separate from the
  # system node group role. The module also creates an EC2_LINUX access entry so
  # these nodes can join the cluster. Karpenter itself creates and deletes the
  # instance profile for this role (EC2NodeClass spec.role).
  node_iam_role_name            = "${var.cluster_name}-karpenter-node"
  node_iam_role_use_name_prefix = false

  # SQS queue + EventBridge rules for Spot interruption warnings, rebalance
  # recommendations, instance state changes, AWS Health and capacity reservation events.
  enable_spot_termination = true
  queue_name              = "${var.cluster_name}-karpenter-interruption"
}
