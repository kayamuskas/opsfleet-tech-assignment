module "eks" {
  source  = "terraform-aws-modules/eks/aws"
  version = "21.30.2"

  name               = var.cluster_name
  kubernetes_version = var.kubernetes_version

  # Never slip into paid extended support silently; EKS auto-upgrades instead.
  upgrade_policy = {
    support_type = "STANDARD"
  }

  # Public + private API endpoint. Nodes reach the API privately inside the VPC;
  # the public endpoint is restricted to the operator CIDR allowlist.
  # Production alternative: private-only endpoint reached over VPN / Direct Connect.
  endpoint_private_access      = true
  endpoint_public_access       = true
  endpoint_public_access_cidrs = var.cluster_endpoint_public_access_cidrs

  # Access entries only (no aws-auth ConfigMap). The identity running Terraform
  # gets cluster-admin so Stage 2 can install Helm releases.
  authentication_mode                      = "API"
  enable_cluster_creator_admin_permissions = true

  # Karpenter uses EKS Pod Identity, so no IAM OIDC provider (IRSA) is created.
  enable_irsa = false

  # Security-relevant control plane logs only; verbose "api" logs are left off for cost.
  enabled_log_types                      = ["audit", "authenticator"]
  cloudwatch_log_group_retention_in_days = 7

  # Kubernetes Secrets are envelope-encrypted with a customer managed KMS key
  # (module default). A short deletion window keeps POC cleanup quick.
  kms_key_deletion_window_in_days = 7

  vpc_id     = module.vpc.vpc_id
  subnet_ids = module.vpc.private_subnets

  # Versions are pinned (the module default is most_recent = true) so that
  # repeated applies are reproducible.
  addons = {
    vpc-cni = {
      addon_version  = var.eks_addon_versions.vpc_cni
      before_compute = true
    }
    eks-pod-identity-agent = {
      addon_version  = var.eks_addon_versions.eks_pod_identity_agent
      before_compute = true
    }
    kube-proxy = {
      addon_version = var.eks_addon_versions.kube_proxy
    }
    # The EKS CoreDNS add-on tolerates CriticalAddonsOnly by default, so it
    # schedules onto the tainted system node group without extra configuration.
    coredns = {
      addon_version = var.eks_addon_versions.coredns
    }
  }

  # Karpenter EC2NodeClass securityGroupSelectorTerms match on this tag.
  # Only the shared node security group carries it, so the selection is unambiguous.
  node_security_group_tags = {
    "karpenter.sh/discovery" = var.cluster_name
  }

  eks_managed_node_groups = {
    # Small On-Demand group that exists before Karpenter. It runs the Karpenter
    # controller and core add-ons, which avoids the chicken-and-egg problem of
    # Karpenter provisioning the capacity it needs to run on.
    # min/max/desired = 1/2/1: max_size only allows a manual scale-out or a rolling
    # update; nothing autoscales this group.
    system = {
      ami_type                       = "AL2023_x86_64_STANDARD"
      ami_release_version            = var.system_node_ami_release_version
      use_latest_ami_release_version = false
      instance_types                 = [var.system_node_instance_type]
      capacity_type                  = "ON_DEMAND"

      min_size     = 1
      max_size     = 2
      desired_size = 1

      # Stable label used by the Karpenter chart nodeSelector.
      labels = {
        "node-group" = "system"
      }

      # Keep application pods off the system node. Every component that must run
      # here tolerates this taint: Karpenter and CoreDNS (CriticalAddonsOnly),
      # vpc-cni, kube-proxy and the Pod Identity Agent (tolerate everything).
      taints = {
        critical_addons_only = {
          key    = "CriticalAddonsOnly"
          value  = "true"
          effect = "NO_SCHEDULE"
        }
      }

      block_device_mappings = {
        xvda = {
          device_name = "/dev/xvda"
          ebs = {
            volume_size           = 20
            volume_type           = "gp3"
            encrypted             = true
            delete_on_termination = true
          }
        }
      }
    }
  }

  # Provider default_tags do not reach instances and volumes launched by the
  # node group's launch template, so the common tags are also passed explicitly.
  tags = local.common_tags
}
