# EKS + Karpenter POC: x86 and Graviton on Spot

Terraform for an initial Kubernetes platform on AWS: a dedicated VPC, an Amazon EKS cluster on the latest available Kubernetes version (1.37), and Karpenter with two Spot-only NodePools, one for `amd64` (x86) and one for `arm64` (AWS Graviton). A small demo shows how a developer targets either architecture.

The setup is production-oriented in structure but deliberately minimal in size and cost. What would change for production is listed in [POC decisions vs production alternatives](#12-poc-decisions-vs-production-alternatives).

> **Status:** verified end-to-end in us-east-1 on 2026-12-15: both stages, the demo on one `amd64` and one `arm64` Spot node, scale-down back to the system node, and a full `terraform destroy` with no billable leftovers (see [Validation evidence](#14-validation-evidence)).

## Contents

1. [Overview and task requirements](#1-overview-and-task-requirements)
2. [Architecture](#2-architecture)
3. [Prerequisites](#3-prerequisites)
4. [Repository layout](#4-repository-layout)
5. [Configure AWS credentials and inputs](#5-configure-aws-credentials-and-inputs)
6. [Stage 1: deploy the infrastructure](#6-stage-1-deploy-the-infrastructure)
7. [Stage 2: deploy Karpenter](#7-stage-2-deploy-karpenter)
8. [Demo: deploy to amd64 and arm64](#8-demo-deploy-to-amd64-and-arm64)
9. [Autoscaling and scale-down](#9-autoscaling-and-scale-down)
10. [Troubleshooting](#10-troubleshooting)
11. [Cleanup](#11-cleanup)
12. [POC decisions vs production alternatives](#12-poc-decisions-vs-production-alternatives)
13. [Security and cost notes](#13-security-and-cost-notes)
14. [Validation evidence](#14-validation-evidence)

---

## 1. Overview and task requirements

| Requirement | How it is met |
|---|---|
| EKS on the latest Kubernetes version | EKS **1.37**, the newest version available on EKS as of 2026-12-14. It is pinned (`kubernetes_version`), so an upgrade is always a deliberate change. |
| Dedicated new VPC | `terraform-aws-modules/vpc`: `10.42.0.0/16`, 2 AZs, 2 public + 2 private subnets, one NAT Gateway. |
| Karpenter deployed by Terraform | Stage 2 installs the Karpenter CRDs, the controller and the node configuration as three Helm releases. The AWS side (IAM, Pod Identity, SQS, EventBridge, access entry) is created in Stage 1 with `terraform-aws-modules/eks//modules/karpenter`. |
| NodePools for x86 and Graviton | NodePool `amd64` and NodePool `arm64`. Both are **Spot only** (`karpenter.sh/capacity-type In [spot]`), with no On-Demand fallback, as clarified by Opsfleet. |
| Developer can target an architecture | `examples/` deploys the same nginx page twice; a `nodeSelector` picks the architecture and Spot capacity. |
| Everything for the POC in `terraform/` | Both root modules, the demo and this README live here. |

What runs where:

- **System managed node group:** 1 × `t3.medium` On-Demand, AL2023, `amd64`. It runs the Karpenter controller, CoreDNS and the node agents. It exists before Karpenter, so Karpenter never has to provision the capacity it needs to run on.
- **Karpenter NodePools:** `amd64` and `arm64`. Workload nodes are created only when pods need them and removed when they are empty.

## 2. Architecture

```mermaid
flowchart LR
    operator["Operator workstation<br/>Terraform, AWS CLI, kubectl"]

    subgraph region["AWS region (default us-east-1)"]
        cp["EKS control plane, Kubernetes 1.37<br/>public endpoint: operator CIDR allowlist<br/>private endpoint: inside the VPC"]
        eb["EventBridge rules<br/>Spot interruption, rebalance,<br/>state change, AWS Health"]
        sqs["SQS interruption queue"]

        subgraph vpc["VPC 10.42.0.0/16, 2 AZs"]
            igw["Internet Gateway"]
            subgraph public["Public subnets"]
                nat["NAT Gateway<br/>(first AZ only)"]
            end
            subgraph private["Private subnets (no public IPs)"]
                system["System managed node group<br/>1 x t3.medium On-Demand<br/>Karpenter, CoreDNS, add-ons"]
                amd["NodePool amd64<br/>Spot only, c/m/r gen 5+, 2-4 vCPU"]
                arm["NodePool arm64 (Graviton)<br/>Spot only, c/m/r gen 6+, 2-4 vCPU"]
            end
        end
    end

    operator -->|"Terraform, Helm, kubectl over HTTPS"| cp
    eb --> sqs
    sqs -->|"interruption events"| system
    system -->|"Karpenter launches Spot instances"| amd
    system -->|"Karpenter launches Spot instances"| arm
    private -->|"egress"| nat
    nat --> igw
```

### Network layout

Subnets are derived from `vpc_cidr` with `cidrsubnet()`. With the default `10.42.0.0/16`:

| Subnet | AZ | CIDR | Purpose |
|---|---|---|---|
| private-1 | first selected AZ | `10.42.0.0/19` | EKS nodes and pods. The VPC CNI gives every pod a VPC IP, hence the large range. |
| private-2 | second selected AZ | `10.42.32.0/19` | Same as above. |
| public-1 | first selected AZ | `10.42.128.0/24` | NAT Gateway (with an Elastic IP). |
| public-2 | second selected AZ | `10.42.129.0/24` | Reserved for future load balancers. Nothing runs here. |

The ranges `10.42.64.0`–`10.42.127.255` and `10.42.130.0`–`10.42.255.255` remain free for future use.

The two AZs are chosen automatically: AZs that need no opt-in **and** offer the system instance type, sorted, first two. In us-east-1, for example, `t3.medium` is not offered in every AZ.

### Karpenter wiring

| Concern | Implementation |
|---|---|
| Controller placement | `nodeSelector node-group=system` plus a toleration for `CriticalAddonsOnly`. The chart also adds `karpenter.sh/nodepool DoesNotExist`, so the controller never runs on a node it manages. |
| Controller AWS access | EKS Pod Identity (not IRSA): the `eks-pod-identity-agent` add-on and an association `kube-system/karpenter` → controller IAM role. The trust policy is limited to this cluster with `aws:SourceArn`. |
| Node identity | A separate node IAM role with an `EC2_LINUX` access entry. Karpenter creates and deletes the instance profile itself. |
| Subnet / security group discovery | Tag `karpenter.sh/discovery=<cluster_name>`, only on the two private subnets and the EKS node security group. Stage 2 checks that the tag selects exactly one security group. |
| Spot interruptions | An SQS queue fed by EventBridge rules, configured as `settings.interruptionQueue`. Karpenter cordons and drains a node when its interruption warning arrives. |
| Node configuration | One shared `EC2NodeClass default`: AL2023 AMI alias pinned to `al2023@v20261210`, private subnets, IMDSv2 with hop limit 1, encrypted 20 GiB gp3 root volume. The CPU architecture comes from each NodePool. |

### NodePool settings

| Setting | `amd64` | `arm64` |
|---|---|---|
| `kubernetes.io/arch` | `amd64` | `arm64` |
| `karpenter.sh/capacity-type` | `spot` only | `spot` only |
| `karpenter.k8s.aws/instance-category` | `c`, `m`, `r` | `c`, `m`, `r` |
| `karpenter.k8s.aws/instance-generation` | `Gt 4` (5th gen or newer) | `Gt 5` (Graviton2 or newer) |
| `karpenter.k8s.aws/instance-cpu` | `2`, `4` | `2`, `4` |
| Disruption | `WhenEmptyOrUnderutilized`, `consolidateAfter: 2m`, budget `nodes: "10%"` | same |
| Node lifetime | `expireAfter: 720h`, `terminationGracePeriod: 5m` | same |
| Limits | `cpu: 16`, `memory: 64Gi` (variables) | same |

No specific instance type is pinned. Karpenter chooses from everything that matches, using the pending pods' requests and current Spot availability. A read-only check on 2026-12-14 found 134 matching x86 types and 64 matching Graviton types offered in each of the two selected us-east-1 AZs. *Offered* does not mean *Spot capacity available right now*.

## 3. Prerequisites

### Tools

| Tool | Required version | Used for | Checked in this repo with |
|---|---|---|---|
| Terraform | `>= 1.5.7` (required by `terraform-aws-modules/eks` v21) | both stages | 1.8.4 (latest release on 2026-12-14: 1.17.3) |
| AWS CLI v2 | a current v2 release (Pod Identity commands need 2.15 or newer) | credentials, `aws eks get-token` (used by the Helm provider), verification commands | 2.44.0 (read-only checks re-run on 2026-12-15) |
| kubectl | within one minor version of the cluster: 1.36–1.38 | demo and checks; includes kustomize (`-k`) | 1.37.3 |
| curl | any | finding your public IP | – |

The Helm CLI is not required: the Terraform Helm provider includes Helm.

### Pinned versions (verified 2026-12-14)

| Component | Version |
|---|---|
| EKS Kubernetes | `1.37` |
| `terraform-aws-modules/eks/aws` (and `//modules/karpenter`) | `21.30.2` |
| `terraform-aws-modules/vpc/aws` | `6.9.0` |
| `hashicorp/aws` provider | `~> 6.75` (locked: 6.75.0) |
| `hashicorp/helm` provider | `~> 3.3` (locked: 3.3.0) |
| Karpenter / karpenter-crd charts | `1.15.4` (the Karpenter compatibility matrix lists only 1.15.x for Kubernetes 1.37) |
| EKS add-ons | vpc-cni `v1.23.3-eksbuild.3`, kube-proxy `v1.37.0-eksbuild.48`, coredns `v1.14.7-eksbuild.44`, eks-pod-identity-agent `v1.5.0-eksbuild.3` |
| AL2023 EKS AMI | system node group `1.37.3-20261210`; Karpenter `al2023@v20261210` |
| Demo image | `public.ecr.aws/docker/library/nginx:1.30.9-alpine@sha256:83cc137b…` (the Docker Official Image mirrored on ECR Public, same digest as Docker Hub; linux/amd64 and linux/arm64) |

Provider lock files (`.terraform.lock.hcl`) are committed with checksums for `darwin_amd64`, `darwin_arm64`, `linux_amd64` and `linux_arm64`.

### AWS account

- **Permissions:** an identity that can create VPC, EC2, EKS, IAM roles and policies, KMS keys, SQS, EventBridge and CloudWatch Logs resources (for example `AdministratorAccess` in a sandbox account). The same identity becomes cluster admin through an EKS access entry, so use it for both stages and for `kubectl`.
- **Spot service-linked role:** EC2 needs `AWSServiceRoleForEC2Spot` before it can launch Spot instances. It exists in accounts that have used Spot before. To create it, run the command below. An error saying the role name "has been taken" means it already exists.

  ```bash
  aws iam create-service-linked-role --aws-service-name spot.amazonaws.com
  ```

- **Quotas:** the demo needs a few vCPUs of Spot capacity (up to 4 per node) and 2 vCPUs On-Demand for the system node.

  ```bash
  # All Standard (A, C, D, H, I, M, R, T, Z) Spot Instance Requests, in vCPUs
  aws service-quotas get-service-quota --service-code ec2 --quota-code L-34B43A08 --query 'Quota.Value'
  # Running On-Demand Standard (A, C, D, H, I, M, R, T, Z) instances, in vCPUs
  aws service-quotas get-service-quota --service-code ec2 --quota-code L-1216C47A --query 'Quota.Value'
  ```

- **Region:** default `us-east-1` (large Spot and Graviton pools). Any region with EKS 1.37, Graviton and at least two AZs offering `t3.medium` should work. Override `aws_region` in both stages.
- **Your public IP:** the EKS public endpoint only accepts the CIDRs you allow (see below).
- **Cost:** this creates billable resources; see [Security and cost notes](#13-security-and-cost-notes).

## 4. Repository layout

```text
terraform/
├── README.md                     # this file
├── .gitignore                    # state, plans, real tfvars and credentials are never committed
├── .tflint.hcl                   # shared TFLint configuration
├── infrastructure/               # Stage 1 root module (local state)
│   ├── versions.tf  providers.tf  variables.tf  outputs.tf
│   ├── main.tf                   # tags, AZ selection, subnet math
│   ├── vpc.tf                    # VPC, subnets, NAT, discovery tags
│   ├── eks.tf                    # EKS cluster, add-ons, system node group
│   ├── karpenter.tf              # Karpenter IAM, Pod Identity, SQS, EventBridge, access entry
│   ├── terraform.tfvars.example
│   └── .terraform.lock.hcl
├── karpenter/                    # Stage 2 root module (separate local state)
│   ├── versions.tf  providers.tf  variables.tf  outputs.tf
│   ├── main.tf                   # cluster lookups + Helm releases (CRDs, controller, NodePools)
│   ├── charts/karpenter-nodepools/   # local chart: EC2NodeClass + NodePools amd64 / arm64
│   ├── terraform.tfvars.example
│   └── .terraform.lock.hcl
└── examples/                     # developer demo (kubectl apply -k)
    ├── kustomization.yaml        # builds ConfigMaps from app/ and nginx/
    ├── namespace.yaml  services.yaml
    ├── deployment-amd64.yaml  deployment-arm64.yaml
    ├── nginx/nginx.conf          # non-root nginx configuration
    └── app/                      # static page: amd64/index.html, arm64/index.html, style.css, runtime.js
```

**Why two root modules?** Kubernetes and Helm providers can only connect to a cluster that already exists. Keeping AWS infrastructure (Stage 1) and in-cluster Karpenter resources (Stage 2) in separate states avoids provider bootstrapping problems and gives a clean destroy order. Stage 2 receives four values from Stage 1 outputs as plain input variables, not through `terraform_remote_state`, so moving either state to S3 later changes nothing.

**Why a local chart for NodePools?** `kubernetes_manifest` needs the Karpenter CRDs to exist at *plan* time, which breaks the first apply on a new cluster. A tiny local Helm chart, installed after the CRD and controller releases, works in a single apply with official providers only. It also gives a safe destroy order (see [Cleanup](#11-cleanup)).

## 5. Configure AWS credentials and inputs

Use your usual AWS credential mechanism: a named profile, IAM Identity Center (SSO) or an assumed role. Nothing is stored in this repository.

```bash
export AWS_PROFILE=<your-profile>      # or: aws sso login --profile <your-profile>
aws sts get-caller-identity            # sanity check: the expected account and identity
```

Create the Stage 1 inputs. `terraform.tfvars` is git-ignored.

```bash
cd terraform/infrastructure
cp terraform.tfvars.example terraform.tfvars

# Allow only your current public IPv4 address to reach the EKS public API endpoint.
MY_IP=$(curl -s https://checkip.amazonaws.com)
sed -i.bak "s|<YOUR_PUBLIC_IP>|${MY_IP}|" terraform.tfvars && rm terraform.tfvars.bak
cat terraform.tfvars
```

| Variable | Default | Notes |
|---|---|---|
| `cluster_endpoint_public_access_cidrs` | **none (required)** | List of IPv4 CIDRs such as `["203.0.113.10/32"]`. `0.0.0.0/0` is rejected by validation. |
| `aws_region` | `us-east-1` | |
| `cluster_name` | `opsfleet-poc` | Also the VPC name, the discovery tag value and the IAM role name prefix. |
| `kubernetes_version` | `1.37` | |
| `eks_addon_versions` | see `variables.tf` | Must match `kubernetes_version`. |
| `vpc_cidr` | `10.42.0.0/16` | `/16`–`/20`. Subnets are derived from it. |
| `system_node_instance_type` | `t3.medium` | |
| `system_node_ami_release_version` | `1.37.3-20261210` | |
| `project`, `environment`, `owner` | `opsfleet-karpenter-poc`, `poc`, `platform-team` | Tags on every resource, including Karpenter-launched instances. |

## 6. Stage 1: deploy the infrastructure

```bash
cd terraform/infrastructure
terraform init
terraform fmt -check
terraform validate
terraform plan -out=tfplan          # expect "Plan: 80 to add, 0 to change, 0 to destroy."
terraform apply tfplan
```

Creating the EKS control plane alone usually takes around 10 minutes; the node group and add-ons follow.

Useful outputs:

```bash
terraform output                    # cluster name, region, AZs, queue name, node role name, ...
terraform output -raw configure_kubectl
```

### Get a kubeconfig

The AWS CLI writes a kubeconfig entry that obtains short-lived tokens with `aws eks get-token`. Nothing secret is stored in it.

```bash
# Adds a context named "opsfleet-poc" to ~/.kube/config and makes it the current context.
# --profile stores the AWS profile in the kubeconfig, so kubectl uses it even when AWS_PROFILE is not set.
aws eks update-kubeconfig --region us-east-1 --name opsfleet-poc --profile <your-profile> --alias opsfleet-poc

kubectl config current-context      # opsfleet-poc
```

To keep your main `~/.kube/config` untouched, write the entry to a separate file instead and select it per terminal:

```bash
aws eks update-kubeconfig --region us-east-1 --name opsfleet-poc --profile <your-profile> --alias opsfleet-poc \
  --kubeconfig ~/.kube/opsfleet-poc
export KUBECONFIG=~/.kube/opsfleet-poc
```

Switch back to a previous context with `kubectl config use-context <name>`. `terraform output -raw configure_kubectl` prints the basic form of the command.

### Check the system components

```bash
kubectl get nodes -L node-group,node.kubernetes.io/instance-type,topology.kubernetes.io/zone
kubectl -n kube-system get deploy,daemonset
kubectl -n kube-system get pods -o wide
```

Expected: one `Ready` node with `node-group=system`; `coredns` 2/2 available; `aws-node`, `kube-proxy` and `eks-pod-identity-agent` running on the node; no `Pending` pods. The node has the taint `CriticalAddonsOnly=true:NoSchedule`. Every component listed above tolerates it, and application pods are kept away.

## 7. Stage 2: deploy Karpenter

Stage 2 depends on Stage 1: it looks up the cluster, the queue and the node role by name. Generate its inputs from the Stage 1 outputs:

```bash
cd terraform/karpenter
terraform -chdir=../infrastructure output -raw karpenter_tfvars > terraform.tfvars
cat terraform.tfvars                # aws_region, cluster_name, interruption queue, node role

terraform init
terraform validate
terraform plan -out=tfplan
terraform apply tfplan
```

Terraform installs three Helm releases into `kube-system`, in this order:

1. `karpenter-crd`: the Karpenter CRDs. They come from a separate chart so that they are upgraded together with the chart version.
2. `karpenter`: the controller (1 replica on the system node). Terraform waits until it is Ready.
3. `karpenter-nodepools`: the local chart with `EC2NodeClass default` and the NodePools `amd64` and `arm64`.

The Helm provider authenticates with `aws eks get-token` (exec plugin) instead of a static token. A long install or uninstall therefore never fails on the 15-minute token lifetime. Run Terraform with the same `AWS_PROFILE` as `kubectl`.

Verify:

```bash
kubectl -n kube-system get pods -l app.kubernetes.io/name=karpenter -o wide
kubectl -n kube-system logs deployment/karpenter --tail=50

kubectl get ec2nodeclasses,nodepools
kubectl wait --for=condition=Ready ec2nodeclass/default nodepool/amd64 nodepool/arm64 --timeout=3m

# Pod Identity association created in Stage 1 (needs AWS CLI >= 2.15)
aws eks list-pod-identity-associations --cluster-name opsfleet-poc \
  --query 'associations[].[namespace,serviceAccount,associationId]' --output table
```

At this point no workload nodes exist; `kubectl get nodeclaims` returns nothing.

## 8. Demo: deploy to amd64 and arm64

The demo is one static page served by the official multi-arch nginx image. Each architecture gets its own Deployment, page variant and Service. No custom image, registry, load balancer or Ingress is involved: HTML, CSS and the nginx config are shipped as ConfigMaps generated by kustomize.

### How a developer targets an architecture

This is the only part a developer has to write. From `examples/deployment-arm64.yaml`:

```yaml
spec:
  template:
    spec:
      nodeSelector:
        kubernetes.io/arch: arm64            # or amd64
        karpenter.sh/capacity-type: spot
        karpenter.sh/nodepool: arm64         # optional: pin the NodePool explicitly
```

`kubernetes.io/arch` together with `karpenter.sh/capacity-type: spot` is already enough to land on the right NodePool. The image must support the architecture; official images such as nginx are multi-arch.

### Deploy

From the repository root:

```bash
kubectl apply -k terraform/examples

# Karpenter sees the two pending pods and creates one NodeClaim per architecture.
kubectl get nodeclaims -w           # Ctrl+C once both show READY=True
kubectl -n opsfleet-demo wait --for=condition=Available deployment --all --timeout=10m
kubectl -n opsfleet-demo get pods -o wide
```

With Spot capacity available this results in **one Spot node per architecture**. Which instance types are chosen cannot be predicted: it depends on current Spot prices and capacity.

### Which instance types, and why

In the test run Karpenter launched `c5a.large` for `amd64` and `c8gn.large` for `arm64`, both with 2 vCPUs and 4 GiB. That is the smallest size the NodePools allow. The size limits live in the `requirements` of `karpenter/charts/karpenter-nodepools/templates/nodepool-amd64.yaml` and `nodepool-arm64.yaml`:

- `karpenter.k8s.aws/instance-cpu In ["2", "4"]`: `.large` (2 vCPUs) or `.xlarge` (4 vCPUs) only.
- `karpenter.k8s.aws/instance-category In [c, m, r]` and `instance-generation Gt 4` / `Gt 5`: modern compute, general purpose and memory families.

No instance type is pinned. For Spot, Karpenter launches through EC2 Fleet with the `price-capacity-optimized` strategy. It picks among the cheapest matching pools the ones least likely to be interrupted, so the result is not always the single cheapest type. At the time of the test, the chosen Spot prices were about 60–70% below On-Demand.

Adding `"1"` to `instance-cpu` would allow 1 vCPU `.medium` types, which are cheaper. However, such a node fits only about 8 pods (VPC CNI limit), and the DaemonSets take a larger share of it. For this POC, 2 vCPUs is the practical minimum.

### Verify architecture and Spot

```bash
# Kubernetes view: labels set by Karpenter on the nodes it launched
kubectl get nodes -l karpenter.sh/nodepool \
  -L kubernetes.io/arch,karpenter.sh/capacity-type,karpenter.sh/nodepool,node.kubernetes.io/instance-type,topology.kubernetes.io/zone

# EC2 view: instance IDs come from each node's providerID (aws:///<az>/<instance-id>)
kubectl get nodes -l karpenter.sh/nodepool -o jsonpath='{range .items[*]}{.spec.providerID}{"\n"}{end}' \
  | awk -F/ '{print $NF}' \
  | xargs aws ec2 describe-instances \
      --query 'Reservations[].Instances[].[InstanceId,InstanceType,Architecture,InstanceLifecycle,Placement.AvailabilityZone]' \
      --output table --instance-ids
```

Expected: the node labels show `amd64`/`arm64` and `spot`. In EC2, `Architecture` is `x86_64` and `arm64`, and `InstanceLifecycle` is `spot` for both.

### Open the pages

The Services are `ClusterIP` only, so the pages are reached through `kubectl port-forward`. Each command keeps running in the foreground: start each one in its own terminal and leave it open while you browse.

Terminal 1, x86 (`amd64`):

```bash
kubectl -n opsfleet-demo port-forward svc/opsfleet-demo-amd64 8080:80
```

Terminal 2, Graviton (`arm64`):

```bash
kubectl -n opsfleet-demo port-forward svc/opsfleet-demo-arm64 8081:80
```

Each prints `Forwarding from 127.0.0.1:8080 -> 8080` (or `8081`). Then open:

- <http://localhost:8080>: "Running on x86" (`amd64`, Spot)
- <http://localhost:8081>: "Running on AWS Graviton" (`arm64`, Spot)

Stop a port-forward with Ctrl+C. If a local port is already in use, change the left-hand number, for example `18080:80`, and open `http://localhost:18080`.

The architecture and capacity cards show what the Deployment *requests*. The "Observed at container start" section shows facts recorded by an init container on the node the pod actually landed on: the node name (Downward API `spec.nodeName`) and the kernel architecture (`uname -m`: `x86_64` or `aarch64`). The page does not claim instance type or Spot status from inside the pod: the Downward API cannot read node labels, and granting the pod API access for that would not be justified. Use the commands above for those facts.

```bash
curl -s localhost:8081/runtime.json    # {"nodeName":"ip-10-42-…","podName":"…","kernelArch":"aarch64",…}
```

### Workload hardening (what the manifests do)

- Namespace `opsfleet-demo` enforces the `restricted` Pod Security Standard.
- nginx runs as uid/gid 101 with a read-only root filesystem, all capabilities dropped and `seccompProfile: RuntimeDefault`. Its config listens on 8080 and keeps the pid and temp files on an `emptyDir`.
- Requests `100m` CPU / `64Mi` memory, memory limit `128Mi`. There is no CPU limit, to avoid CFS throttling.
- Readiness and liveness probes on `/healthz`; a `preStop` sleep lets endpoints drain before nginx stops.
- The image is pinned by digest. The ServiceAccount token is not mounted.

## 9. Autoscaling and scale-down

Observe Karpenter while you change the workload:

```bash
kubectl get nodeclaims -w
kubectl -n kube-system logs deployment/karpenter -f
kubectl get events -A --field-selector involvedObject.kind=NodeClaim --sort-by=.lastTimestamp
```

**Scale out (optional).** Each replica requests 100m CPU, so 40 replicas (4 vCPUs) do not fit on the largest allowed node (4 vCPUs minus system overhead) and Karpenter adds capacity:

```bash
kubectl -n opsfleet-demo scale deployment/opsfleet-demo-arm64 --replicas=40
kubectl get nodes -l karpenter.sh/nodepool=arm64 -L node.kubernetes.io/instance-type
kubectl -n opsfleet-demo scale deployment/opsfleet-demo-arm64 --replicas=1
```

After scaling back, `WhenEmptyOrUnderutilized` consolidation removes nodes that are no longer needed.

**Scale down.** Delete the demo and watch the Spot nodes go away:

```bash
kubectl delete -k terraform/examples
kubectl get nodeclaims -w           # both NodeClaims disappear
kubectl get nodes                   # only the system node remains
```

Empty nodes become eligible for removal after `consolidateAfter: 2m` and are then drained and terminated. In practice this takes a few minutes. In the test run Karpenter removed both nodes in a single decision with the reason `Empty`, and both NodeClaims were gone about 40 seconds after that decision. No exact time is guaranteed: the disruption budget, PodDisruptionBudgets, pods marked `karpenter.sh/do-not-disrupt` and pending scheduling decisions all influence it. The system node group is not managed by Karpenter and keeps running.

Notes:

- The `10%` budget applies to voluntary disruption only (consolidation, drift, expiry). Karpenter rounds percentages up, so a 1-node pool can still be consolidated.
- Spot-to-Spot replacement consolidation is an alpha Karpenter feature and is disabled. Karpenter deletes and repacks Spot nodes but does not replace a Spot node with a cheaper Spot node.
- A Spot interruption is not voluntary: budgets do not protect against it. Karpenter receives the 2-minute warning through SQS, cordons and drains the node, and starts a replacement (Spot only). If no Spot capacity matches, the pod stays `Pending` until capacity returns. That is the accepted trade-off of Spot-only pools.

## 10. Troubleshooting

| Symptom | Likely cause and fix |
|---|---|
| Demo pod `Pending`, no NodeClaim or a NodeClaim that fails to launch with `InsufficientInstanceCapacity` / "no instance type satisfied" | Not enough Spot capacity for the requirements in that region/AZ right now. Check `kubectl describe pod`, `kubectl describe nodeclaim` and the Karpenter logs. Wait and retry, or relax the requirements in `karpenter/charts/karpenter-nodepools/templates/nodepool-*.yaml` (drop the `instance-cpu` filter first, then widen `instance-generation`) and run `terraform apply` in Stage 2. There is no On-Demand fallback by design. |
| `AuthFailure.ServiceLinkedRoleCreationNotPermitted` in the Karpenter logs | The Spot service-linked role is missing. Create it (see [Prerequisites](#aws-account)). |
| `MaxSpotInstanceCountExceeded` / `VcpuLimitExceeded` | Spot or On-Demand vCPU quota too low. Check the quotas from [Prerequisites](#aws-account) and request an increase. |
| NodeClaim `Launched` but never `Registered` / node never `Ready` | The node cannot join. Check that the node role access entry exists (`aws eks list-access-entries --cluster-name opsfleet-poc`). Check that the private route table sends `0.0.0.0/0` to the NAT Gateway (nodes pull images and reach AWS APIs through NAT). Check the boot log with `aws ec2 get-console-output --instance-id <id> --latest`. |
| Terraform or `kubectl` time out connecting to the API, or `Unauthorized` | Your public IP changed or is not in `cluster_endpoint_public_access_cidrs` (compare with `curl -s https://checkip.amazonaws.com`): update `terraform.tfvars` and re-apply Stage 1. For `Unauthorized`, use the same IAM identity that created the cluster, or add an access entry for your identity. |
| `dial tcp: lookup <id>.<suffix>.<region>.eks.amazonaws.com: i/o timeout`, while `dig <endpoint>` resolves | A local split-DNS rule sends EKS hostnames to a resolver that is not reachable, typically a leftover from a VPN or Zero Trust client. On macOS, look for files under `/etc/resolver/` and run `scutil --dns`. Remove the stale resolver, or add a more specific one for this cluster's endpoint, then flush the cache: `sudo dscacheutil -flushcache; sudo killall -HUP mDNSResponder`. Workaround for Go tools (kubectl, Terraform providers): `export GODEBUG=netdns=go`. |
| Karpenter controller `CrashLoopBackOff` with `AccessDenied` / no credentials | The Pod Identity association is missing or the agent is not running: `aws eks list-pod-identity-associations --cluster-name opsfleet-poc`, `kubectl -n kube-system get ds eks-pod-identity-agent`. If the association was created after the pod started, restart it: `kubectl -n kube-system rollout restart deployment/karpenter`. |
| Karpenter or CoreDNS `Pending` on the system node | Taint/toleration mismatch or the node is not Ready. `kubectl describe pod` shows the scheduling reason. All required components tolerate `CriticalAddonsOnly` (CoreDNS and Karpenter explicitly; vpc-cni, kube-proxy and the Pod Identity Agent tolerate everything). The single `t3.medium` has room for 17 pods (VPC CNI limit), and about 6 run on it. |
| Karpenter logs `no subnets found (NodePool=amd64/arm64)` right after Stage 2 | Usually a harmless start-up race: the NodePools are reconciled before the `EC2NodeClass` status lists its subnets. It stops within seconds once `kubectl get ec2nodeclass default` shows `READY=True` (observed in the test run: errors only during a 1-second window). If it continues, check the `karpenter.sh/discovery` tags on the private subnets. |
| `EC2NodeClass default` not `Ready` | `kubectl describe ec2nodeclass default` lists failing conditions: subnets, security groups, AMI or instance profile. Check the `karpenter.sh/discovery` tags and the AMI alias. |
| Stage 2 plan fails with `couldn't find resource` for the cluster, queue or role | Stage 1 has not been applied, or `terraform.tfvars` in `karpenter/` is stale. Regenerate it from the Stage 1 outputs. |
| Helm: `no matches for kind "NodePool"` | The CRD release did not install. `kubectl get crd | grep karpenter`, then re-run `terraform apply` in Stage 2. |
| Helm: `403 Forbidden` pulling `oci://public.ecr.aws/karpenter/...` | Stale ECR Public credentials in your local Docker/Helm config. Run `helm registry logout public.ecr.aws` (and `docker logout public.ecr.aws`). Anonymous pulls work. |
| `exec: executable aws not found` / token errors | The Helm provider runs `aws eks get-token`: the AWS CLI v2 must be on `PATH` with the same credentials (`AWS_PROFILE`) as Terraform. |
| Stage 1 plan fails: "Fewer than two standard AZs ... offer the system node instance type" | Pick another region or `system_node_instance_type`. |
| `terraform destroy` in `infrastructure/` fails with `DeleteConflict` on the Karpenter node role, or the VPC/subnets cannot be deleted (dependent ENIs) | Karpenter-launched instances or the Karpenter-created instance profile still exist because Stage 2 was not destroyed first. Re-create access if needed, destroy Stage 2 properly, then check with the commands in [Cleanup](#11-cleanup). Do not strip finalizers to force deletion: that orphans EC2 instances. |

## 11. Cleanup

Order matters: Karpenter must remove its own instances while it still has its controller, IAM role and the cluster. **Never destroy Stage 1 while Karpenter nodes exist.**

```bash
# 1. Remove the demo workloads (from the repository root)
kubectl delete -k terraform/examples

# 2. Wait until Karpenter has terminated the workload nodes
kubectl get nodeclaims -w           # until no NodeClaims are left (a few minutes)

# 3. Destroy Stage 2
cd terraform/karpenter
terraform destroy
```

Terraform destroys Stage 2 in reverse dependency order:

1. `karpenter-nodepools`: deleting the NodePools also deletes their NodeClaims. The `EC2NodeClass` has a finalizer that is released only after the **still-running** controller has drained and terminated every node and deleted its instance profile. Helm uninstall waits for that (`wait = true`, 15-minute timeout). Step 2 should already have removed the nodes; this is the safety net.
2. `karpenter`: the controller.
3. `karpenter-crd`: the CRDs.

Check that nothing Karpenter-managed is left before touching Stage 1:

```bash
# Karpenter-launched instances carry ManagedBy=karpenter (EC2NodeClass tags) - expect an empty list
aws ec2 describe-instances \
  --filters Name=tag:ManagedBy,Values=karpenter Name=tag:Project,Values=opsfleet-karpenter-poc \
            Name=instance-state-name,Values=pending,running,stopping,stopped,shutting-down \
  --query 'Reservations[].Instances[].InstanceId'

# Instance profile created by Karpenter for the node role - expect an empty list
aws iam list-instance-profiles-for-role --role-name opsfleet-poc-karpenter-node \
  --query 'InstanceProfiles[].InstanceProfileName'

# Launch templates created by Karpenter - expect an empty list
aws ec2 describe-launch-templates --filters Name=tag:ManagedBy,Values=karpenter \
  --query 'LaunchTemplates[].LaunchTemplateName'
```

Then destroy Stage 1:

```bash
cd ../infrastructure
terraform destroy
```

Final check for billable leftovers (all lists should be empty or show only deleted resources):

```bash
aws eks list-clusters --query 'clusters[?@==`opsfleet-poc`]'
aws ec2 describe-nat-gateways --filter Name=tag:Project,Values=opsfleet-karpenter-poc \
  Name=state,Values=pending,available,deleting --query 'NatGateways[].NatGatewayId'
aws ec2 describe-addresses --filters Name=tag:Project,Values=opsfleet-karpenter-poc --query 'Addresses[].PublicIp'
aws ec2 describe-volumes --filters Name=tag:Project,Values=opsfleet-karpenter-poc --query 'Volumes[].VolumeId'
aws ec2 describe-vpcs --filters Name=tag:Project,Values=opsfleet-karpenter-poc --query 'Vpcs[].VpcId'
aws sqs list-queues --queue-name-prefix opsfleet-poc-karpenter
aws logs describe-log-groups --log-group-name-prefix /aws/eks/opsfleet-poc --query 'logGroups[].logGroupName'
```

Expected leftover: the customer managed KMS key used for Kubernetes Secrets encryption stays in **Pending deletion** for 7 days (`kms_key_deletion_window_in_days = 7`). That is how KMS deletion works, and keys pending deletion are not billed. The POC creates no load balancers.

If you also search with the Resource Groups Tagging API (`aws resourcegroupstaggingapi get-resources --tag-filters Key=Project,Values=opsfleet-karpenter-poc`), expect it to keep listing already-deleted resources for a while: the API is eventually consistent. It also lists records that are not billable: closed Spot instance requests and `instant`-type EC2 Fleet records created by Karpenter's launches. Check each ARN with the owning service before you treat it as a leftover.

Finally, remove the local kubeconfig entries (`kubectl config delete-context opsfleet-poc`, plus `kubectl config delete-cluster` / `delete-user` for the cluster ARN). Also delete the local state and `terraform.tfvars` files if you no longer need them.

## 12. POC decisions vs production alternatives

| Topic | POC | Production considerations |
|---|---|---|
| Terraform state | Local state, one per root module; nothing to bootstrap for a reviewer | S3 backend created by a separate bootstrap stack: SSE-KMS, versioning, public access block, restrictive bucket policy and IAM, native S3 locking (`use_lockfile = true`), backups. Changes go through a CI workflow, not laptops. |
| NAT | One managed NAT Gateway in the first AZ. Single-AZ egress dependency; traffic from the second AZ pays cross-AZ data charges. | One NAT Gateway per AZ for HA and zonal isolation, with regional cost and traffic in mind. Small self-managed Graviton NAT instances can save money at low traffic, but only where their operational cost is acceptable: source/destination check disabled, IP forwarding and NAT rules, patching, failover and monitoring for each instance. Not implemented here. |
| EKS API | Public + private endpoint; public access limited to the operator CIDR allowlist | Private-only endpoint, reached over VPN / Direct Connect / a bastion with SSM or another private connectivity option. CI runners inside the network. |
| Networking | Private worker subnets; all AWS API, ECR and image traffic goes through NAT; no VPC flow logs | VPC endpoints where they pay off (ECR API/DKR, S3 gateway, STS, EC2, SQS, CloudWatch Logs) for cost, security and resilience. VPC flow logs. Kubernetes NetworkPolicies. |
| System compute | 1 On-Demand `t3.medium` in one AZ, Karpenter with 1 replica. Losing that node temporarily stops CoreDNS and provisioning. | Multi-AZ system node group (2–3 nodes, non-burstable instances), Karpenter with 2+ replicas spread across AZs, PodDisruptionBudgets, capacity alarms. |
| Workload compute | Spot-only NodePools for x86 and arm64, small shapes, CPU/memory limits | Classify workloads: Spot for stateless and interruption-tolerant services; On-Demand and Savings Plans / Reserved capacity for critical or stateful ones (separate NodePools, weights). PodDisruptionBudgets, graceful shutdown, topology spread, broader instance diversification. |
| Node images | AMI pinned (`al2023@v20261210`, MNG release `1.37.3-20261210`); bumping the version rolls nodes through Karpenter drift | Same principle, automated: a pipeline that tests new AMI releases, then bumps the pin; disruption budgets and maintenance windows control the rollout. |
| Add-ons | EKS managed add-ons pinned to explicit versions | Same, plus scheduled upgrade testing; consider the AWS Load Balancer Controller, EBS CSI driver, metrics-server, ExternalDNS, cert-manager as needed. |
| Monitoring | Minimal: `kubectl`, Karpenter logs, `audit` and `authenticator` control plane logs (7 days) | CloudWatch Container Insights or Prometheus/Grafana, Karpenter metrics and alerts (pending pods, launch failures, interruptions), SLO-based alerting, longer log retention. |
| Deployment | Manual two-stage Terraform from a workstation | CI/CD pipeline with plan review, approvals, policy checks (OPA/Conftest, Checkov/Trivy), drift detection; applications deployed with GitOps (Argo CD / Flux). |
| Access | Cluster creator gets cluster-admin through an access entry | IAM Identity Center roles mapped to least-privilege access policies; break-glass role; no long-lived admin users. |
| Security | Minimal scoped IAM, Pod Identity with `aws:SourceArn` scoping, IMDSv2 (hop limit 1), encrypted volumes, KMS for Secrets, restricted Pod Security for the demo | Organisation guardrails (SCPs), GuardDuty EKS protection, Security Hub, image scanning and signing, admission policies (Kyverno/Gatekeeper), Secrets Manager integration, regular CIS benchmark checks. |
| Ingress | `kubectl port-forward` | AWS Load Balancer Controller with ALB/NLB or Gateway API, TLS via ACM, WAF, DNS via Route 53. |

### Decisions and assumptions

- **Kubernetes 1.37** is the newest EKS version available on 2026-12-14. It is pinned, and `upgrade_policy.support_type = STANDARD` prevents silently paying for extended support.
- **Spot only for workloads** follows the Opsfleet clarification. On-Demand is used only for the system node group that hosts Karpenter.
- **`CriticalAddonsOnly` taint on the system node** keeps application pods off it. Before relying on it, the defaults were checked: the CoreDNS add-on schema default tolerates the taint, the Karpenter chart tolerates it by default (it is also set explicitly), and vpc-cni, kube-proxy and the Pod Identity Agent tolerate all taints.
- **Karpenter `replicas: 1`**: the chart requires pod anti-affinity per hostname, and there is only one system node; a second replica would stay `Pending`.
- **Karpenter `dnsPolicy: Default`**: the controller only needs AWS APIs and the Kubernetes API. Using the VPC resolver lets it keep provisioning even when CoreDNS is unhealthy.
- **`AWS_REGION` set explicitly for Karpenter**: nodes use IMDSv2 with hop limit 1, so pods cannot read the region from instance metadata.
- **Instance requirements**: categories `c/m/r`, 2–4 vCPUs, 5th gen+ for x86 and Graviton2+ for arm64. This keeps the POC cheap while leaving dozens of instance types per AZ (verified for us-east-1). If Spot capacity becomes a problem, relax `instance-cpu` first.
- **Local Helm chart for NodePools** instead of `kubernetes_manifest`, for the reason explained in [Repository layout](#4-repository-layout). Terraform passes a checksum of the chart files, so a template change shows up in `terraform plan` without a chart version bump.
- **Demo image from ECR Public** (`public.ecr.aws/docker/library/nginx`): the same Docker Official Image and digest as Docker Hub, without Docker Hub's anonymous pull rate limits.

## 13. Security and cost notes

**Cost.** This POC creates billable resources. There is no fixed monthly figure, because the cost depends on region, runtime, Spot prices and traffic. Billable components:

- EKS control plane (per cluster-hour; standard support pricing as long as the version is in standard support).
- System node: 1 × `t3.medium` On-Demand, running 24/7, plus its 20 GiB gp3 volume. T3 instances run in *unlimited* mode by default: sustained CPU above the baseline is billed as surplus credits.
- NAT Gateway: per hour plus per GB processed. The NAT Elastic IP is also billed as a public IPv4 address.
- Spot instances launched by Karpenter, each with a 20 GiB gp3 volume, while the demo runs.
- CloudWatch Logs for the `audit` and `authenticator` control plane logs (7-day retention).
- The KMS customer managed key (monthly, prorated; not billed once pending deletion).
- Cross-AZ data transfer (the second AZ egresses through the NAT in the first AZ).
- SQS and EventBridge: negligible at this volume.

Destroy everything when you are done ([Cleanup](#11-cleanup)).

**Security.**

- **Spot interruptions** can stop the demo pods at any time with a 2-minute warning; Karpenter replaces the node with Spot capacity only.
- **Public API endpoint**: exposed only to the CIDRs in `cluster_endpoint_public_access_cidrs`, never `0.0.0.0/0`. Authentication is still IAM-based. Remove your IP or destroy the cluster when done.
- **Local state files** (`terraform.tfstate`) contain resource details such as ARNs, endpoints and the cluster CA. They are git-ignored; keep them private and delete them after cleanup. The same applies to `terraform.tfvars` (your IP) and the `kubectl` config entry created by `aws eks update-kubeconfig`.
- **Cluster admin**: the identity that runs Terraform is cluster-admin through an access entry. Anyone with that identity has full cluster access.
- **IAM scope**: the Karpenter controller policy from `terraform-aws-modules/eks//modules/karpenter` mirrors the upstream Karpenter policy. EC2 actions are scoped by `kubernetes.io/cluster/<name>` and Karpenter tags, `iam:PassRole` only for the node role, and the queue actions only on its own queue. No `*` admin policies are created.
- **No SSH**: no key pairs, no inbound rules from the Internet; nodes have no public IPs.

## 14. Validation evidence

All checks below were actually run on **2026-12-14** (static and local) and **2026-12-15** (live AWS), from a macOS `darwin_arm64` workstation. Nothing in this section is assumed. Account IDs, IP addresses and resource IDs are omitted.

### Static checks

| Check | Result |
|---|---|
| `terraform fmt -check -recursive` (Terraform 1.8.4) | Pass, no changes |
| `terraform init` + `terraform validate` in `infrastructure/` and `karpenter/` | Pass (`Success! The configuration is valid.`) |
| `terraform providers lock` for darwin/linux × amd64/arm64 | Lock files updated, committed |
| `tflint --recursive` (TFLint 0.61.0, terraform `recommended` preset, aws ruleset 0.50.0) | Pass, 0 issues |
| `helm lint` + `helm template` of `karpenter/charts/karpenter-nodepools` (Helm 4.3.2) | Pass. Rendering without values fails on `required`, as intended |
| `kubectl kustomize terraform/examples` | Renders Namespace, 3 ConfigMaps, 2 Services, 2 Deployments |
| Mermaid architecture diagram rendered with `mermaid-cli` 12.0.1 (Docker) | Renders without syntax errors |
| `docker buildx imagetools inspect` of the nginx image | Same index digest on Docker Hub and ECR Public; `linux/amd64` and `linux/arm64/v8` present |
| `trivy config` (Trivy 0.77.0) on `terraform/` | Own Terraform: 0 findings. Manifests and module usage: findings explained below |

Trivy findings that are intentional for this POC:

| Finding | Rationale |
|---|---|
| AWS-0040 (CRITICAL) EKS public access enabled | Required so a reviewer can run the POC without a VPN; restricted to an explicit CIDR allowlist. Private-only API is the production alternative. |
| AWS-0104 (CRITICAL) node security group allows all egress | Nodes reach AWS APIs, ECR and image registries through NAT. Production narrows this with VPC endpoints and egress controls. |
| AWS-0038 (MEDIUM) not all control plane log types enabled | `audit` and `authenticator` are enabled; verbose `api`, `controllerManager` and `scheduler` logs are off for cost. |
| AWS-0178 (MEDIUM) no VPC flow logs | Cost; listed as a production item. |
| AWS-0342 (MEDIUM) `iam:PassRole` in the Karpenter policy | Needed to launch nodes; the module limits it to the Karpenter node role and the EC2 service. |
| KSV-0011 (LOW) no CPU limit | Deliberate: CPU requests are set, CPU limits cause throttling; the memory limit is set. |
| KSV-0020/0021 (LOW) UID/GID ≤ 10000 | The official image's unprivileged `nginx` user (101) is used, with `runAsNonRoot`. |
| KSV-0110 (LOW) default namespace | False positive: the namespace is set by `kustomization.yaml`, which Trivy does not evaluate. |
| KSV-0125 (MEDIUM) untrusted registry | The image is the Docker Official Image from ECR Public, pinned by digest; a registry allowlist is an organisation policy. |

### Read-only AWS checks (us-east-1, no resources created)

| Check | Result |
|---|---|
| `aws eks describe-addon-versions --kubernetes-version 1.37` for the four add-ons | Versions exist; the pinned versions are the newest builds for 1.37 |
| `aws eks describe-addon-configuration` for CoreDNS | Schema supports `nodeSelector`/`tolerations`; default tolerations include `CriticalAddonsOnly: Exists` |
| SSM `/aws/service/eks/optimized-ami/1.37/amazon-linux-2023/{x86_64,arm64}/standard/...-v20261210/image_id` | Both AMIs exist; release version `1.37.3-20261210` |
| `aws ec2 describe-instance-type-offerings` for `t3.medium` | Offered in 5 of 6 us-east-1 AZs (not in `us-east-1e`); the module selects `us-east-1a` and `us-east-1b` |
| Spot-capable types matching the NodePool requirements | 134 x86 types and 64 Graviton types offered in each selected AZ |
| `terraform plan` of Stage 1 with a documentation-range CIDR (`203.0.113.10/32`) | `Plan: 80 to add, 0 to change, 0 to destroy.` Discovery tag only on the node security group and the 2 private subnets; Pod Identity association `kube-system/karpenter`; MNG with the label, taint and pinned AMI release; add-on versions as pinned |

Stage 2 cannot be planned before the Stage 1 cluster exists (by design: it looks the cluster up).

### Local Kubernetes validation (k3s v1.37.3 in Docker, deleted afterwards)

| Check | Result |
|---|---|
| Install `karpenter-crd` 1.15.4, then `kubectl apply --dry-run=server` the rendered `EC2NodeClass` and NodePools | Accepted by the CRD OpenAPI schema and CEL rules. A negative test with an invalid operator is rejected, proving that validation is active |
| `helm template` of the Karpenter 1.15.4 chart with this module's values, then server-side dry-run | Accepted; rendered Deployment has `replicas: 1`, ServiceAccount `karpenter`, `nodeSelector node-group=system`, the `CriticalAddonsOnly` toleration, `dnsPolicy: Default`, `AWS_REGION`, settings and resources as configured |
| `helm install` / `helm uninstall --wait` of the local NodePool chart | Installs `EC2NodeClass default`, NodePools `amd64` and `arm64`; uninstall completes. No controller ran, so the finalizer-based wait during destroy is not covered by this test |
| `kubectl apply -k terraform/examples` with the k3s node labelled as an arm64 Spot node of NodePool `arm64` | Namespace admitted under `restricted` Pod Security without warnings; arm64 pod `Running`/Ready; amd64 pod `Pending` as expected (no matching node); `port-forward` 8081 serves the Graviton page; `/runtime.json` reports the real node name and `aarch64`; delete completes in about 11 s |

### Container test of the demo image

The init command and nginx (with this repository's `nginx.conf`) were run with `--read-only --user 101:101 --cap-drop ALL` on both `linux/amd64` and `linux/arm64`. `/`, `style.css`, `runtime.js` and `/healthz` return 200, and unknown paths return 404. `uname -m` reports `x86_64` / `aarch64`. nginx logs no errors.

### Live AWS end-to-end (us-east-1, 2026-12-15)

Run from the operator workstation with Terraform 1.8.4, AWS CLI 2.44.0 and kubectl 1.37.3, following sections 5 to 11 of this README.

| Step | Result |
|---|---|
| Stage 1 `terraform apply` | `Apply complete! Resources: 80 added, 0 changed, 0 destroyed.` AZs `us-east-1a`, `us-east-1b` |
| EKS cluster (AWS API) | `ACTIVE`, Kubernetes `1.37`; public + private endpoint, public access limited to one operator `/32`; authentication mode `API`; support type `STANDARD`; `audit` + `authenticator` logs; Secrets encryption enabled |
| System node group | `ACTIVE`, `t3.medium` On-Demand, `AL2023_x86_64_STANDARD` release `1.37.3-20261210`, scaling 1/1/2, label `node-group=system`, taint `CriticalAddonsOnly=true:NoSchedule`, no health issues |
| EKS add-ons | `vpc-cni`, `kube-proxy`, `coredns`, `eks-pod-identity-agent`: all `ACTIVE` at the pinned versions, no health issues |
| Access | Access entries for the cluster creator, the Karpenter node role and the node group role; Pod Identity association `kube-system/karpenter` |
| Networking | Discovery tag only on the two private subnets; exactly one security group in the account with the tag (the node SG); no subnet assigns public IPs; NAT Gateway `available`; the private route table sends `0.0.0.0/0` to it |
| Interruption handling resources | SQS queue with SSE; 5 EventBridge rules (Spot interruption, rebalance, state change, AWS Health, capacity reservation) targeting it |
| System components (`kubectl`) | Node `Ready` with the taint; CoreDNS 2/2 (tolerates `CriticalAddonsOnly`); `aws-node`, `kube-proxy`, `eks-pod-identity-agent` 1/1; no `Pending` pods; 350m of 1930m CPU requested, 5 of 17 pods |
| Stage 2 `terraform apply` | `Apply complete! Resources: 3 added`; Helm releases `karpenter-crd`, `karpenter` (chart 1.15.4) and `karpenter-nodepools` all `deployed` |
| Karpenter controller | 1/1 `Running` on the system node, no restarts; Pod Identity credentials injected (`AWS_CONTAINER_CREDENTIALS_FULL_URI`); `AWS_REGION` set |
| `EC2NodeClass default` | `Ready`: AMIs `v20261210` resolved for x86_64 and arm64, both private subnets, the node SG; instance profile created by Karpenter. The only errors in the controller log were the start-up race described in [Troubleshooting](#10-troubleshooting), within one second |
| NodePools `amd64`, `arm64` | `Ready`, 0 nodes before the demo; `NodeRegistrationHealthy=True` after the demo |
| Demo `kubectl apply -k terraform/examples` | Both NodeClaims created in the same second; instances launched after ~3 s, registered after ~20 s, initialized after ~35–40 s; both pods `Running`/Ready |
| Node labels | `amd64` NodePool: `c5a.large`, `amd64`, `spot`, `us-east-1a`. `arm64` NodePool: `c8gn.large`, `arm64`, `spot`, `us-east-1b` |
| EC2 view | Both instances `InstanceLifecycle=spot`, architectures `x86_64` / `arm64`, no public IP, IMDSv2 required with hop limit 1, 20 GiB gp3 encrypted root volume, tags `ManagedBy=karpenter` and `Project` present. Spot price at the time: c5a.large $0.0298/h (On-Demand $0.077), c8gn.large $0.0347/h (On-Demand $0.1185) |
| Pages | `port-forward` 8080/8081 served "Running on x86" and "Running on AWS Graviton" (also checked in a browser); `runtime.json` showed the actual node names and `x86_64` / `aarch64` |
| Scale-down `kubectl delete -k terraform/examples` | Karpenter: `disrupting node(s)`, reason `Empty`, both nodes in one decision; EC2 instances `terminated`; both NodeClaims deleted ~40 s after the decision; only the system node remains; no running instances tagged `ManagedBy=karpenter` |
| Stage 2 `terraform destroy` | `Destroy complete! Resources: 3 destroyed.` The instance profile created by Karpenter was removed (`list-instance-profiles-for-role` returned `[]`) |
| Stage 1 `terraform destroy` | `Destroy complete! Resources: 80 destroyed.` |
| Leftover checks ([Cleanup](#11-cleanup)) | No EKS cluster, NAT Gateway (`deleted`), Elastic IP, EBS volume, ENI, VPC, Karpenter launch template, SQS queue, EventBridge rule, CloudWatch log group, IAM role/policy or instance profile left; no EC2 instance running in the region. The KMS key is `PendingDeletion` (7-day window). The Tagging API still listed recently deleted resources, closed Spot requests and `instant` EC2 Fleet records; each ARN was checked individually |

### Not tested against AWS

- Spot interruption handling (no interruption happened during the test). The SQS queue and EventBridge rules were verified, but no interruption event was processed.
- The optional scale-out to 40 replicas from [section 9](#9-autoscaling-and-scale-down).
