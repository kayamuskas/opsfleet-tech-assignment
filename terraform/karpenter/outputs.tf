output "karpenter_chart_version" {
  description = "Installed Karpenter chart version."
  value       = helm_release.karpenter.version
}

output "helm_release_status" {
  description = "Status of the Helm releases managed by this module."
  value = {
    karpenter_crd       = helm_release.karpenter_crd.status
    karpenter           = helm_release.karpenter.status
    karpenter_nodepools = helm_release.karpenter_nodepools.status
  }
}

output "karpenter_discovery" {
  description = "Subnets and security group that the EC2NodeClass resolves through the karpenter.sh/discovery tag."
  value = {
    subnet_ids         = data.aws_subnets.karpenter_discovery.ids
    security_group_ids = data.aws_security_groups.karpenter_discovery.ids
  }
}

output "verify_commands" {
  description = "Commands to confirm the Karpenter installation."
  value = [
    "kubectl -n ${local.namespace} get pods -l app.kubernetes.io/name=karpenter -o wide",
    "kubectl get ec2nodeclasses,nodepools",
  ]
}
