################################################################################
# Lookups of Stage 1 resources (fail fast if the contract is not met)
################################################################################

data "aws_eks_cluster" "this" {
  name = var.cluster_name

  lifecycle {
    postcondition {
      condition     = self.status == "ACTIVE"
      error_message = "The EKS cluster must be ACTIVE before Karpenter is installed. Run Stage 1 (../infrastructure) first."
    }
  }
}

data "aws_sqs_queue" "interruption" {
  name = var.karpenter_interruption_queue_name
}

data "aws_iam_role" "karpenter_node" {
  name = var.karpenter_node_iam_role_name
}

# Karpenter selects subnets and security groups by the karpenter.sh/discovery
# tag. Check here that the tag resolves the way Stage 1 intended.
data "aws_security_groups" "karpenter_discovery" {
  tags = {
    "karpenter.sh/discovery" = var.cluster_name
  }

  lifecycle {
    postcondition {
      condition     = length(self.ids) == 1
      error_message = "Exactly one security group must carry karpenter.sh/discovery=${var.cluster_name} (the EKS node security group)."
    }
  }
}

data "aws_subnets" "karpenter_discovery" {
  tags = {
    "karpenter.sh/discovery" = var.cluster_name
  }

  lifecycle {
    postcondition {
      condition     = length(self.ids) >= 1
      error_message = "No subnets carry karpenter.sh/discovery=${var.cluster_name}. Karpenter would not be able to launch nodes."
    }
  }
}

locals {
  namespace = "kube-system"

  # Karpenter-launched instances inherit the organisational tags of the cluster
  # (set by Stage 1 default_tags), so tag values are not duplicated here.
  node_class_tags = merge(
    { for key in ["Project", "Environment", "Owner"] : key => data.aws_eks_cluster.this.tags[key] if contains(keys(data.aws_eks_cluster.this.tags), key) },
    { ManagedBy = "karpenter" },
  )

  nodepools_chart_path = "${path.module}/charts/karpenter-nodepools"

  # Helm only upgrades a local chart when its values or version change. Passing
  # a checksum of the chart files as a value makes any template edit show up in
  # `terraform plan`.
  nodepools_chart_checksum = sha1(join("", [
    for file in sort(fileset(local.nodepools_chart_path, "**")) : filesha1("${local.nodepools_chart_path}/${file}")
  ]))
}

################################################################################
# 1. Karpenter CRDs
# Installed from the dedicated karpenter-crd chart so that CRDs are upgraded
# together with the chart. Helm never upgrades CRDs placed in a chart's crds/ dir.
################################################################################

resource "helm_release" "karpenter_crd" {
  name       = "karpenter-crd"
  namespace  = local.namespace
  repository = "oci://public.ecr.aws/karpenter"
  chart      = "karpenter-crd"
  version    = var.karpenter_version

  wait    = true
  timeout = 300
}

################################################################################
# 2. Karpenter controller
################################################################################

resource "helm_release" "karpenter" {
  name       = "karpenter"
  namespace  = local.namespace
  repository = "oci://public.ecr.aws/karpenter"
  chart      = "karpenter"
  version    = var.karpenter_version

  # CRDs are owned by the karpenter-crd release above.
  skip_crds = true

  # Wait for the controller Deployment to become Ready: a controller stuck in
  # Pending (placement, image pull, IAM) fails the apply instead of passing silently.
  wait    = true
  timeout = 600

  values = [yamlencode({
    # One replica: the chart enforces required pod anti-affinity per hostname,
    # and the POC has a single system node. Production runs 2+ replicas spread
    # over multi-AZ system capacity.
    replicas = 1

    # Must match the EKS Pod Identity association created in Stage 1.
    serviceAccount = {
      name = "karpenter"
    }

    # Run only on the On-Demand system node group, never on capacity Karpenter
    # manages itself (the chart also adds a karpenter.sh/nodepool DoesNotExist affinity).
    nodeSelector = {
      "kubernetes.io/os" = "linux"
      "node-group"       = "system"
    }
    tolerations = [
      {
        key      = "CriticalAddonsOnly"
        operator = "Exists"
      },
    ]

    # Use the VPC resolver directly, so Karpenter can still provision capacity
    # even when CoreDNS is unhealthy. It only talks to AWS APIs and the
    # Kubernetes API (reached through the service IP environment variables).
    dnsPolicy = "Default"

    settings = {
      clusterName       = data.aws_eks_cluster.this.name
      clusterEndpoint   = data.aws_eks_cluster.this.endpoint
      interruptionQueue = data.aws_sqs_queue.interruption.name
    }

    controller = {
      # Explicit region: nodes use IMDSv2 with hop limit 1, so pods cannot
      # discover the region through instance metadata.
      env = [
        {
          name  = "AWS_REGION"
          value = var.aws_region
        },
      ]
      resources = {
        requests = {
          cpu    = "250m"
          memory = "512Mi"
        }
        limits = {
          memory = "1Gi"
        }
      }
    }
  })]

  depends_on = [helm_release.karpenter_crd]
}

################################################################################
# 3. EC2NodeClass + Spot-only NodePools (local chart: charts/karpenter-nodepools)
# A Helm release is used instead of kubernetes_manifest because the latter needs
# the CRDs to exist at plan time, which breaks the first apply on a new cluster.
#
# Destroy ordering: this release is removed first. Helm uninstall waits
# (wait = true) until the EC2NodeClass finalizer is released, which happens only
# after the still-running controller has drained and terminated every NodeClaim
# (Spot instance) and removed its instance profile. Only then are the controller
# and the CRDs uninstalled.
################################################################################

resource "helm_release" "karpenter_nodepools" {
  name      = "karpenter-nodepools"
  namespace = local.namespace
  chart     = local.nodepools_chart_path

  wait    = true
  timeout = 900

  values = [yamlencode({
    chartChecksum = local.nodepools_chart_checksum
    clusterName   = data.aws_eks_cluster.this.name
    nodeClass = {
      name     = "default"
      role     = data.aws_iam_role.karpenter_node.name
      amiAlias = var.node_ami_alias
      tags     = local.node_class_tags
    }
    limits = {
      cpu    = tostring(var.nodepool_cpu_limit)
      memory = var.nodepool_memory_limit
    }
  })]

  depends_on = [helm_release.karpenter]
}
