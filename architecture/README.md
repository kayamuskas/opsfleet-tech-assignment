# Innovate Inc. | AWS architecture for the web platform

**Recommendation.** Serve the React single-page application (SPA) from Amazon S3 through CloudFront. Run the Flask REST API on Amazon EKS Auto Mode and store customer data in Amazon RDS for PostgreSQL. Use two Availability Zones (AZs) for production and a separate AWS account for development and staging.

At a few hundred users per day, the main cost is keeping the platform available. Managed Kubernetes gives the team a standard deployment model and lets AWS handle node provisioning and replacement. It also adds a fixed cluster fee and operational work. Keeping static content outside Kubernetes reduces both the load on Flask and the number of services the team must operate.

| Business consideration | Proposed starting point |
|---|---|
| Monthly infrastructure budget | **About $720–$1,150** across all accounts under the [planning assumptions](#2-monthly-cost). Confirm the budget before provisioning. |
| Service interruption | A pod failure should leave another replica serving traffic. A database failover can interrupt requests for roughly 60–120 seconds. |
| Regional outage | Aim to lose at most **15 minutes of database writes** and restore core service within **4 hours** for existing users with supported sign-in methods. Confirm the [recovery scope](#8-availability-and-disaster-recovery) and test it in drills. |
| Growth | Scale API replicas and nodes independently. Use peak requests per second, latency and database saturation to guide investment. |
| Operations | Assign an engineering owner and backup for releases, incidents, recovery tests and spending. |

**Scope and assumptions.** This is a design proposal. Capacity, costs and recovery times are estimates pending deployment and testing. The example uses US East (Ohio) as primary and US East (N. Virginia) for recovery, assuming US data residency is acceptable. Confirm user geography, legal obligations, service availability and the exact PostgreSQL version and replication route before creating resources. Millions of accounts do not imply millions of simultaneous sessions.

[Architecture](#1-high-level-design) · [Cost](#2-monthly-cost) · [Accounts](#3-aws-accounts) · [Network](#4-network-and-edge) · [Kubernetes](#5-compute-and-scaling) · [Delivery](#6-build-release-and-rollback) · [PostgreSQL](#7-postgresql-and-credentials) · [Recovery](#8-availability-and-disaster-recovery) · [Operations](#9-security-and-operations) · [Decisions](#10-decisions-and-trade-offs) · [Growth](#11-growth-decisions) · [Validation](#12-launch-checklist)

## 1. High-level design

Route 53 resolves the application hostname to CloudFront. The browser uses one HTTPS origin for both the SPA and the API. Only API requests reach the cluster.

```mermaid
flowchart TB
    browser["Browser"] -. "DNS lookup" .-> dns["Route 53"]
    browser -->|HTTPS| edge["CloudFront + AWS WAF"]
    browser -->|Sign-in| idp
    idp -. "User pool replication" .-> idpdr["Recovery Region · Cognito replica"]
    subgraph primary["Production account · primary Region"]
        idp["Cognito · managed login"]
        spa["Private S3 bucket · React"]
        subgraph vpc["VPC · two Availability Zones"]
            alb["Internal Application Load Balancer"]
            api["EKS Auto Mode · Flask replicas across two AZs"]
            db[("RDS PostgreSQL · Multi-AZ")]
            alb --> api
            api -->|TLS| db
        end
        secrets["Secrets Manager"]
        api -. "Pod Identity" .-> secrets
    end
    edge -->|Static files via OAC| spa
    edge -->|API via VPC origin| alb
    db -. "Snapshots and logs" .-> dr["Recovery Region · automated backups"]
    db -. "Daily copy" .-> vault["Security account · locked backup vault"]
    spa -. "Replication" .-> replica["Recovery Region · SPA bucket"]
```

Solid arrows show user requests. Dashed arrows show supporting operations. Flask validates access tokens locally using cached Cognito signing keys. The recovery Region holds replicated data, release artifacts, identity services and deployment prerequisites. It incurs no standing EKS or database compute charges.

## 2. Monthly cost

Use 730 hours, two EKS clusters on standard support, three zonal NAT gateways with one public IPv4 address each and two internal ALBs. Development and staging share an ALB with separate host rules. Model 2,000 monthly active users (MAUs) signing in directly, one million viewer requests, 50 GB of viewer delivery and 10 GB of application logs per month. These assumptions represent an initial workload, not a traffic forecast.

| Monthly item (USD) | Basis | Low | High |
|---|---|---:|---:|
| EKS control planes | 2 × 730 × $0.10 | $146.00 | $146.00 |
| NAT gateway hours | 3 × 730 × $0.045 | $98.55 | $98.55 |
| Public IPv4 | 3 × 730 × $0.005 | $10.95 | $10.95 |
| Worker capacity | 4–6 average node equivalents × 730 hours × assumed blended $0.08–$0.11/hour, including Auto Mode and node storage, rounded | $234 | $482 |
| PostgreSQL | Multi-AZ production, smaller Single-AZ test instance and storage | $110 | $170 |
| Delivery and networking | Two ALBs, capacity units, WAF, CloudFront, DNS, NAT data and transfers | $60 | $105 |
| Cognito Essentials | 2,000 direct MAUs × $0.0045 for one replica, assuming available base-tier free usage | $9 | $9 |
| Operations and recovery | Logs, monitoring, audit, builds, health checks, keys, secrets, registries, storage and backup replication | $50 | $130 |
| **Estimated total** | **All accounts, before tax and support** | **$718.50** | **$1,151.50** |

Fixed infrastructure rates are the public [EKS](https://aws.amazon.com/eks/pricing/) and [VPC](https://aws.amazon.com/vpc/pricing/) prices for US East (Ohio), checked in December 2026. The [Cognito estimate](https://aws.amazon.com/cognito/pricing/) assumes the organization has enough of its 10,000 direct MAUs of free usage remaining. If that allowance is exhausted, add $30 at the assumed volume. Messaging costs depend on the chosen MFA method and destination.

The other figures are planning allowances. The low case models two production application nodes, one non-production Spot node and one system node on average across both clusters. The high case adds two node equivalents. Actual placement, additional system capacity, backup churn, cross-AZ traffic and security telemetry can push spending higher. Each extra full-time node at the assumed rates adds roughly $58–$80 per month.

Before approval, enter the selected instance sizes, storage, [ALB](https://aws.amazon.com/elasticloadbalancing/pricing/), [WAF](https://aws.amazon.com/waf/pricing/), authentication and log volumes in the [AWS Pricing Calculator](https://calculator.aws/). Quote unsupported items separately. Exclude promotional credits and compare the first full bill with this estimate. Once usage has been stable for two or three months, cover the production baseline with a Compute Savings Plan and an RDS reserved instance. The Auto Mode management fee is charged regardless of the purchase option.

**Lower-cost scenario.** If the ceiling is $500 per month, provision non-production only for integration windows. Removing one cluster, NAT gateway and public IPv4 for 530 hours saves $79.50 before worker, ALB and database savings. That leaves about $139 to cut even in the low case. Keep build artifacts and synthetic fixtures outside the temporary stack. Reprice the full scenario, including slower feedback and recreation time. If the cap still cannot be met, discuss whether the founders would relax the Kubernetes requirement to evaluate ECS on Fargate. Preserve production isolation, backups and Multi-AZ coverage.

## 3. AWS accounts

Use AWS Organizations with consolidated billing and four accounts. Production isolation protects customer data from routine development changes. A separate security account preserves evidence and recovery copies if production credentials are compromised.

| Account | Responsibilities | Access |
|---|---|---|
| Management | Organizations, IAM Identity Center, billing, budgets and service control policies (SCPs) | Small administrator group with MFA. No workloads. |
| Security | Organization CloudTrail, protected log archive, security findings and locked backup vault | Separate audit and recovery roles. Workload accounts cannot delete archived data. |
| Non-production | One VPC, EKS cluster, build registry and Single-AZ RDS instance shared by development and staging | Developers with scoped access. Synthetic data only. |
| Production | Customer-facing edge, Cognito user pool, VPC, EKS, production registry, RDS and regional recovery resources | Reviewed pipelines, limited operational views and audited emergency access. |

```mermaid
flowchart TB
    people["Engineers · Identity Center and MFA"]
    github["GitHub Actions · short-lived OIDC roles"]
    subgraph org["AWS Organization"]
        mgmt["Management · billing, Identity Center and SCPs"]
        subgraph nonprod["Non-production account"]
            npecr["ECR · every build"]
            npeks["EKS Auto Mode · dev and staging on Spot"]
            npdb[("RDS PostgreSQL · Single-AZ")]
            npeks --> npdb
        end
        subgraph prod["Production account"]
            pecr["ECR · approved digests"]
            peks["EKS Auto Mode · On-Demand"]
            pdb[("RDS PostgreSQL · Multi-AZ")]
            peks --> pdb
        end
        sec["Security · log archive, findings and locked backup vault"]
    end
    people -->|Scoped access| npeks
    people -->|Limited views, audited emergency access| peks
    github -->|Push image| npecr
    github -->|Deploy via private runner| npeks
    github -->|Approved release via private runner| peks
    npecr -. "Copy approved digest" .-> pecr
    pdb -. "Daily backup copy" .-> sec
    mgmt ~~~ sec
```

Solid arrows show access and delivery. Dashed arrows show artifact promotion and backup copies. Every account sends audit logs and findings to Security.

Combining audit and archive duties reduces administration for a small team. Split them when independent oversight is required. Development and staging are namespaces in one cluster. A namespace is a weaker boundary than an account, which is acceptable only while non-production holds synthetic data. Separate development and staging when access requirements diverge or staging requires guaranteed capacity. Separate accounts have no inherent cluster fee. Duplicating the infrastructure inside them creates the expense.

- Use Identity Center, MFA and temporary roles. Keep management account access especially narrow because SCPs do not apply to it.
- Apply member-account SCPs to protect audit services and recovery points, prevent leaving the organization and restrict Regions with tested exceptions for global services. Test restore and emergency procedures under these policies.
- Activate cost allocation tags for environment, service and owner. Validate them in infrastructure CI. Alert on anomalies and at 50%, 80% and 100% of the approved monthly budget.

## 4. Network and edge

### VPC layout

Use independent, non-overlapping VPCs. Production uses `10.20.0.0/16`. Non-production uses `10.30.0.0/16` with the same subnet offsets. Reserve `10.40.0.0/16` for recovery and keep its origin subnets out of zone ID `use1-az3`, where VPC origins are unavailable. No peering is required.

| Production tier | AZ A | AZ B | Routes and resources |
|---|---|---|---|
| Public | `10.20.0.0/24` | `10.20.1.0/24` | NAT gateways with default routes to the internet gateway |
| Private origin | `10.20.4.0/24` | `10.20.5.0/24` | Internal ALB and CloudFront interfaces, local routing |
| Private application | `10.20.32.0/19` | `10.20.64.0/19` | Nodes, pods, automation and EKS interfaces. Same-AZ NAT plus an S3 gateway endpoint |
| Isolated database | `10.20.10.0/24` | `10.20.11.0/24` | RDS subnet group with local routes only |

```mermaid
flowchart TB
    cf["CloudFront VPC origin"] --> lb["Internal ALB · private subnets A and B"]
    lb --> a["App subnet A · Flask"]
    lb --> b["App subnet B · Flask"]
    a --> db[("RDS writer endpoint")]
    b --> db
    a -->|Permitted egress| na["Public subnet A · NAT"]
    b -->|Permitted egress| nb["Public subnet B · NAT"]
    na --> igw["Internet gateway"]
    nb --> igw
    a --> s3["S3 gateway endpoint"]
    b --> s3
    igw --> services["AWS public endpoints · HTTPS"]
    rot["Rotation Lambda · private app subnets"] -->|TLS 5432| db
    rot -->|In AZ A| na
    rot -->|In AZ B| nb
    runner["Private deploy runner"] --> eks["Private EKS API"]
```

Each private application subnet uses its local NAT gateway for permitted public endpoints. The S3 gateway endpoint takes precedence for S3 traffic. Non-production accepts an outbound interruption if its single NAT gateway fails. Monitor free IPs because pods receive VPC addresses. The [CloudFront VPC origin](https://docs.aws.amazon.com/AmazonCloudFront/latest/DeveloperGuide/private-content-vpc-origins.html) requires an attached internet gateway, but incoming origin traffic stays on private interfaces.

### Request handling

- **Static content.** Use a private, versioned S3 bucket with Block Public Access and Origin Access Control (OAC) scoped to the distribution. Cache content-hashed assets for a year. Set minimum TTL to zero for HTML and runtime configuration and require revalidation. Rewrite only extensionless SPA routes to `/index.html` in the default behavior. Preserve asset errors and API status codes.
- **API.** Route both `/api` and `/api/*` to the internal ALB. Disable caching, allow required methods and forward authorization, cookies and query strings. Forward the viewer Host header and use a matching regional ACM certificate on the ALB. Use an ACM viewer certificate in `us-east-1`. Test TLS name matching in both Regions.
- **Origin access.** Terraform owns the internal ALB, its security group, HTTPS listener and target group, so the ALB ARN referenced by the VPC origin does not depend on Kubernetes objects. The cluster attaches pod IPs through an Auto Mode `TargetGroupBinding`. Keep that binding in the platform pipeline, because Auto Mode deletes the target group when its binding is deleted. Provision the ALB first, bootstrap access from the CloudFront origin-facing prefix list, create the VPC origin, then replace that rule with the CloudFront service-managed security group. Restrict who can associate origins with distributions. This removes the public ALB and shared origin password.
- **Edge protection.** Redirect viewers to HTTPS, require TLS 1.2 or later and apply HSTS and a tested Content Security Policy. Start managed WAF rules in count mode, review false positives and then block. Rate-limit sensitive API routes. The application distribution does not handle managed login. Protect that path with [regional Cognito web ACLs](https://docs.aws.amazon.com/cognito/latest/developerguide/user-pool-waf.html) and verify enforcement after failover.

### Access paths

| Source | Destination | Allowed traffic |
|---|---|---|
| CloudFront VPC origin security group | Internal ALB | HTTPS 443 |
| ALB security group | API targets | HTTP 8000 for requests and health checks |
| API and migration workloads | RDS security group | PostgreSQL over TLS 5432 |
| API pods | Cognito issuer host via same-AZ NAT | HTTPS 443 for signing keys and discovery |
| Rotation Lambda security group | RDS database security group | PostgreSQL over TLS 5432 |
| Rotation Lambda | Regional Secrets Manager and RDS API endpoints via NAT | HTTPS 443 for secret management and database metadata |
| Deploy runners and approved operator environments | Private EKS API | HTTPS 443 with separate IAM and Kubernetes authorization |
| Nodes and platform agents | EKS and required AWS services | Cluster traffic, DNS and registry, identity, secret and telemetry APIs |
| CodeBuild runners | GitHub and required AWS APIs | Outbound HTTPS 443 via NAT for runner registration, artifacts and short-lived credentials |

Terminate TLS at the ALB and use HTTP on the private target hop. Document this residual risk and enable HTTPS targets before launch if data classification requires encryption on every hop. Use a dedicated application node security group for database clients, combined with default-deny Kubernetes NetworkPolicies. A node security group alone cannot distinguish pods. Use pod security groups where supported and tested, or isolate database clients on dedicated nodes.

Enable the [Auto Mode network policy controller](https://docs.aws.amazon.com/eks/latest/userguide/auto-net-pol.html). Allow CoreDNS, ALB probes and requests, and required database paths before setting `networkPolicy: DefaultDeny` on the application NodeClass. Give platform agents separate policies. Use an `ApplicationNetworkPolicy` on Auto Mode nodes to permit the exact Cognito issuer hostname on TCP 443 for Flask. Migration pods need no public API access. Test that unrelated destinations are blocked, including during pod startup.

NAT supplies routing. DNS-based rules restrict connections by resolved address and cannot distinguish services sharing an IP. Validate TLS hostnames in clients. Keep external integrations disabled until approved. If an integration needs HTTP-level filtering, budget for a redundant egress proxy before enabling it. Compare interface endpoint costs with NAT processing as traffic grows. Archive VPC Flow Logs centrally.

Both clusters use private API endpoints. CodeBuild runners and authorized operator sessions connect from designated VPC security groups. Engineers use a VPC-connected CloudShell environment or a managed VPN with role-based EKS access entries. No public Kubernetes endpoint or inbound SSH is required.

## 5. Compute and scaling

[EKS Auto Mode](https://docs.aws.amazon.com/eks/latest/userguide/automode.html) manages node provisioning through Karpenter, node replacement, networking and load balancer integration. The management fee reduces operational work for the small team. The [Terraform proof of concept](../terraform/README.md) in this repository shows the alternative, self-managed Karpenter on standard EKS. It uses the same NodePool model, but the team owns the controller, node images and add-on upgrades. Engineers still own Kubernetes version planning, workload policies, resource sizing, releases and optional add-ons. Reconsider standard EKS if custom AMIs or unsupported node agents become necessary.

| Setting | Production | Non-production |
|---|---|---|
| Workload isolation | Separate API and migration namespaces | Separate dev and staging namespaces, quotas, service accounts and database roles |
| NodePools | On-Demand C and M families, generation 6+, across two AZs | Diversified Spot C, M and R families for application pods. Accept interruptions |
| System capacity | Retain the tainted built-in system pool for critical add-ons | Same. Account for On-Demand nodes even when the API is idle |
| Starting limits | Application pool cap of 32 vCPU, alert before exhaustion | 12 vCPU cap |
| API resources per pod | Request 250m CPU and 512 MiB memory, limit memory to 512 MiB | Request 150m CPU and 384 MiB memory, limit memory to 384 MiB |
| Horizontal Pod Autoscaler (HPA) | 2–10 replicas, target 60% of requested CPU | 1–3 per active environment, target 70% |
| Deployment | Zero unavailable, 25% surge, disruption budget of one available pod | Best-effort placement, interruptible tests |

Disable the built-in general-purpose pool. Pin workloads to their application pools using selectors and taints. Start with Linux AMD64 throughout to simplify testing of compiled Python packages. Benchmark Graviton later on native ARM64 runners before changing the production architecture. Use namespace quotas and monitor CPU contention before imposing CPU limits on latency-sensitive workers.

**Scaling sequence.** Metrics Server supplies CPU metrics to HPA. A 60% target on a 250m request means 150m average CPU per pod. HPA adds replicas, then pending pods drive node provisioning. For database-bound traffic, inspect query latency and worker saturation before adding replicas. Introduce requests per ready target as a scaling signal when CPU fails to track demand. Keep the database connection budget in sync with the HPA maximum.

**Placement and failure.** Use zone spread with `maxSkew: 1`, `minDomains: 2` and `DoNotSchedule` for the production API, plus preferred hostname separation. Test provisioning in both zones from a cold start. Alert on fewer than two healthy targets or loss of zone diversity. Strict spread can block scale-out during an AZ outage. A pre-approved emergency deployment removes `minDomains` and switches to `ScheduleAnyway` in the surviving zone. Restore strict spread and rebalance after recovery. A disruption budget covers voluntary evictions only. Verify that one zone can serve peak traffic until the change takes effect. Add baseline capacity if it cannot.

**Rollouts.** Startup and liveness probes check the process. Readiness checks worker availability. Monitor database health separately so a short database failover does not remove every target. Wait for healthy ALB targets as well as Kubernetes readiness. Tune deregistration delay, drain time, Gunicorn graceful timeout and pod termination grace together. Measure dropped requests during node replacement and deployment.

**Idle environments.** A scheduled workflow pauses test deployments outside working hours, removes their HPAs and scales replicas to zero. It restores replicas and HPAs before integration tests. Serialize scheduling with releases and allow an explicit after-hours wake-up. Consolidation removes unused Spot nodes. Cluster fees, NAT, the database and any system nodes remain billable.

## 6. Build, release and rollback

```mermaid
flowchart TB
    pr["Pull request checks"] --> build["Build and test API image and SPA once"]
    build --> dev["Dev smoke tests"]
    dev --> stage["Staging integration and rollback tests"]
    stage --> gate["Approve immutable release manifest"]
    gate --> promote["Copy artifacts and verify digests"]
    promote --> migrate["Run one migration Job"]
    migrate -->|Pass| api["Deploy API and check targets"]
    migrate -->|Fail| stopRelease["Stop and inspect migration"]
    api -->|Fail| revert["Restore API only"]
    api -->|Pass| spa["Publish SPA and test"]
    spa -->|Pass| done["Record stable release"]
    spa -->|Fail| back["Restore SPA and check clients"]
    back -->|Previous API compatible| prev["Roll back API if needed"]
    back -->|Incompatible| fix["Keep current API and fix forward"]
```

1. **Build.** GitHub Actions runs linting, unit tests, dependency checks, static analysis and Helm validation on GitHub-hosted runners. A multi-stage Dockerfile uses a pinned base image and hash-locked dependencies. Run tests against the final image, generate a software bill of materials and block unresolved critical vulnerabilities. Run Gunicorn as a non-root user with a read-only root filesystem, a writable temporary volume and dropped capabilities.
2. **Record the release.** Push to a tag-immutable non-production ECR repository. Record the commit, image digest, chart version, migration revision, SPA archive checksum and runtime configuration version in one release manifest. Promote that exact manifest through staging. Copy the approved image to production ECR and verify its digest before deployment. Retain rollback versions in both Regions.
3. **Authorize.** Protect release tags and workflow files with independent review. Require environment approval where the GitHub plan supports it. Run only reviewed deployment workflows on ephemeral CodeBuild runners in private subnets. The runner service role cannot deploy. Pull requests run outside the production network.
4. **Separate duties.** Map EKS access entries to groups bound to custom Kubernetes Roles. The platform pipeline owns the `TargetGroupBinding`, Services, service accounts, autoscaling, network policy and admission rules. Limit the API Helm chart to the Deployment and its release metadata. Keep that chart in the application repository with one values file per environment. A separate migration role creates and monitors Jobs in the migration namespace. Admission rules restrict images, digests, service accounts and pod security in both namespaces.
5. **Migrate and deploy.** Serialize releases per environment. Run Alembic once from the approved image with a database advisory lock, a deadline and no automatic retries. Stop on failure. Expand the schema first, deploy compatible code, backfill separately and remove old fields after the rollback window. Take a snapshot before risky changes. Deploy the API with Helm, wait for readiness and check the public API before publishing the SPA.
6. **Publish and verify.** Upload hashed assets first, then versioned configuration and finally `index.html`. Keep old assets available for open browser sessions. Invalidate changed entry points, including rewritten routes where necessary. Test sign-in and a representative read/write journey through CloudFront. Observe latency, error rate and database connections before marking the release stable.

### Production trust boundaries

Each job exchanges its GitHub OIDC token for one short-lived AWS role. Validate the audience `sts.amazonaws.com`, repository ID, environment-specific subject and [`job_workflow_ref`](https://docs.aws.amazon.com/IAM/latest/UserGuide/reference_policies_iam-condition-keys.html) for a distinct reusable workflow pinned to a reviewed commit. Match the exact subject issued for this repository. Restrict callers, protected refs and accepted inputs to the approved release manifest.

| Protected environment | AWS role | Permitted change |
|---|---|---|
| `production-migrate` | `DatabaseMigrationRole` | Run the approved migration Job. Only its service account can read the schema-owner login. |
| `production-deploy` | `ApiDeployRole` | Promote release artifacts, update the API, publish the SPA and invalidate the distribution cache. |
| `production-infra` | `InfrastructureRole` | Apply reviewed Terraform and cluster policy changes under separate approval. |

Grant OIDC token issuance only to jobs that need it. Do not allow role chaining between these roles. Test that a deploy token cannot assume the migration role and that a deploy job cannot substitute a migration service account.

### Rollback

If the API rollout fails, restore the previous Helm revision and leave the SPA untouched. After SPA publication, disable the new feature, restore the previous HTML and configuration from S3 versions, invalidate caches and verify the result. Roll back the API only if active clients remain compatible. Otherwise keep the compatible API and ship a forward fix. Helm cannot reverse a schema migration. Prefer corrective migrations and reserve database restoration for incidents with an explicit data-loss decision.

## 7. PostgreSQL and credentials

Choose an **RDS PostgreSQL Multi-AZ DB instance**. It preserves Flask and SQLAlchemy compatibility and provides managed patching, backups and synchronous replication to a standby. The standby does not serve reads. Aurora or a Multi-AZ DB cluster can provide readable capacity at a higher baseline cost. The latter also lacks [cross-Region automated backup replication](https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/USER_ReplicateBackups.html). Operating PostgreSQL inside EKS would transfer failover, patching and recovery work to the team.

- **Production.** Start with `db.t4g.medium`, 50 GiB gp3 and storage autoscaling capped at 200 GiB. Alarm on CPU credits, surplus charges, memory pressure, storage headroom and query latency. Enable deletion protection and a final snapshot. Test minor updates in non-production first.
- **Non-production.** Use a smaller Single-AZ instance with separate databases and roles for dev and staging. Retain automated backups for three days. Never copy identifiable production records into test environments.
- **Transport and storage.** Disable public access. Require `rds.force_ssl=1` and verify the RDS hostname with `sslmode=verify-full` and the RDS CA bundle. Encrypt storage, backups and secrets with customer-managed KMS keys. Test CA and key changes before rollout.

### Connection budget

Start with three synchronous Gunicorn workers per pod and one pooled connection per worker, with one overflow connection. Create pools after forking. Enable connection pre-checks, bounded checkout and statement timeouts, and reconnect with backoff. Retry writes only when idempotency is assured.

| Peak release scenario | Calculation |
|---|---:|
| HPA maximum plus surge | 10 + ceil(10 × 25%) = 13 pods |
| Allowance for draining pods | 3 additional pods |
| API connection ceiling under this assumption | 16 × 3 × (1 + 1) = 96 |
| Migration, monitoring and operator allowance | 20 |
| **Planned peak** | **116 connections** |

Check the live `SHOW max_connections` setting and reserved slots. A ceiling of 80% of usable slots requires at least 145 usable connections for this example. Three draining pods is a test assumption, not a Kubernetes limit. Measure overlap during slow shutdowns, connection churn and query throughput before increasing workers or replicas. Alert at 70% utilization. Evaluate RDS Proxy for reconnect storms or sustained pool pressure.

### Credentials and rotation

- Create separate PostgreSQL group roles for runtime DML and schema ownership. Grant each pair of alternating login users the corresponding group role. Migration sessions explicitly assume the stable owner role so object ownership survives rotation. Keep administrative credentials out of application pods.
- Use EKS Pod Identity with a separate service account per workload. Mount only its own Secrets Manager secret via the Secrets Store CSI driver and AWS provider. Keep passwords out of images, environment variables, Helm values and Terraform state.
- Rotate application logins every 30 days using [alternating users](https://docs.aws.amazon.com/secretsmanager/latest/userguide/rotation-strategy.html). Run the rotation Lambda in private application subnets. Scope Secrets Manager and KMS permissions to the login and administrative secrets and their keys. Allow PostgreSQL on 5432 and HTTPS to **both Secrets Manager and the RDS API**. With an RDS-managed administrative secret, the function also needs [read-only RDS API permissions](https://docs.aws.amazon.com/secretsmanager/latest/userguide/rotating-secrets-required-permissions-function.html) to retrieve connection metadata. Verify grants and schema ownership for both logins after rotation.
- Trigger a controlled rollout after successful rotation. Verify a new connection with the current secret before retiring old pods. On suspected compromise, refresh mounts through replacement pods, revoke compromised credentials and terminate affected sessions. Alarm on stale mounts, failed rotation and repeated authentication errors. Rotation is independent of node replacement.
- Keep the master password under [RDS-managed Secrets Manager integration](https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/rds-secrets-manager.html) initially. Restrict access to approved administration and rotation automation. **Before creating a PostgreSQL read replica**, disable RDS-managed master credentials in a maintenance window, set a fresh password via a protected process, store it in a separately managed secret and test independent rotation. Update rotation dependencies and verify recovery before proceeding. This restriction applies to read replica creation, including a future regional standby.

## 8. Availability and disaster recovery

A standby covers infrastructure failure. Backups cover mistakes, corruption and regional loss. The recovery point objective (RPO) specifies how much recent database activity the business can afford to lose. The recovery time objective (RTO) sets the deadline for an existing customer to sign in with a supported method, load the SPA and complete an authorized read and write. Identity replication is eventually consistent and must be tested separately.

| Failure | Response | Expected impact |
|---|---|---|
| Pod or node failure | Route to healthy targets and replace lost capacity | In-flight requests may fail. Test under peak load. |
| AZ loss | Surviving API capacity, same-zone NAT and [RDS failover](https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/Concepts.MultiAZ.Failover.html) | Database interruption typically 60–120 seconds. Reconnect using the writer endpoint. |
| Corruption or unsafe migration | Restore to a new instance immediately before the event and reconcile later writes | Recovery time depends on size and validation. Retain local point-in-time recovery (PITR) for 14 days. |
| Compromised production account | Copy a protected recovery point from Security into a clean account, then restore locally. | Exposure equals the age of the latest successful copy. Delayed copies can exceed 24 hours of loss. |
| Regional outage | Restore from 14 days of cross-Region automated snapshots and transaction logs | Proposed RPO ≤ 15 minutes and RTO ≤ 4 hours. Validate both in drills. |

### Recovery preparation

- Replicate RDS automated backups under a destination KMS key. Monitor the age of the latest restorable time every five minutes and alert above 15 minutes. AWS provides no fixed replication delay. Record the actual incident-to-restore-point gap during recovery.
- Copy daily AWS Backup snapshots into a Security-account vault encrypted with a destination-owned key. Use [Vault Lock compliance mode](https://docs.aws.amazon.com/aws-backup/latest/devguide/vault-lock.html) with 35-day retention, a 35-day minimum, a 90-day maximum and a seven-day change window. Validate retention obligations and restore a test copy before the lock becomes irreversible.
- Pre-stage recovery IAM roles, KMS keys, regional certificates, quotas and access to DNS and edge configuration. Replicate ECR images, application secrets, versioned SPA assets and release manifests. Verify existing artifacts as well as new releases. Configure the recovery SPA bucket as a secondary origin with OAC and test CloudFront failover on origin timeouts and selected 5xx errors.
- Store infrastructure code and charts in version control. Use versioned, encrypted S3 state with locking and separate keys for global, primary and recovery resources. Keep the recovery backend in the recovery Region and a protected copy of global state there. Test access without the primary Region. Fence the original state writer before promoting a state copy.

**Account compromise.** Use a separate recovery role to provision a clean member account from the organization baseline. Prepare its vault, customer-managed key, network and restore permissions. [AWS Backup requires a copy before cross-account restoration](https://docs.aws.amazon.com/aws-backup/latest/devguide/create-cross-account-backup.html). Copy the selected recovery point from Security to the clean vault with destination-key encryption, wait for completion and restore there. Test without production credentials or the original production key. Rotate compromised credentials before reconnecting clients. This incident has a separate recovery timeline from a regional outage.

**Independent deployment path.** Pre-create an on-demand CodeBuild project in the recovery Region outside the application VPC. An approved recovery operator starts it using a separately protected role and a verified infrastructure bundle in regional S3. Its service role can provision the network and a VPC-attached runner. The runner uses a separate recovery role to configure the cluster through its private endpoint. Rehearse with primary-region runners, state and artifact storage unavailable.

**Customer sign-in.** Use [Cognito Essentials multi-Region replication](https://docs.aws.amazon.com/cognito/latest/developerguide/user-pool-multi-region.html) with a multi-Region customer-managed KMS key, an [updated issuer](https://docs.aws.amazon.com/cognito/latest/developerguide/federation-endpoints.html) and an active secondary pool. Configure regional messaging and any Lambda triggers in both Regions. Associate a Route 53 health check with the Cognito domain to switch managed login and token endpoints. Test issuer discovery, signing key refresh, existing sessions, new sign-ins and supported MFA during failover.

The secondary pool cannot register users, reset passwords, update profiles or authenticate users who require TOTP. Disable unavailable actions during failover and maintain every required MFA check. Confirm a supported method for users covered by the RTO. If TOTP access during outages is mandatory, choose an identity provider that meets that requirement before launch.

### Regional recovery procedure

```mermaid
flowchart TB
    incident["Declare outage · freeze releases and isolate writes"] --> ready["Verify recovery point and start regional CodeBuild"]
    incident --> login["Verify Cognito failover and signing keys"]
    ready --> net["Create VPC, subnets, security groups and DB subnet group"]
    net --> db["Restore PostgreSQL and import into Terraform"]
    net --> eks["Create private runner, EKS and platform services"]
    db --> auth["Reconcile endpoint, credentials and grants"]
    auth --> app["Deploy compatible release"]
    eks --> app
    app --> verify["Check data, TLS and recovery origin"]
    login --> verify
    verify --> switch["Switch traffic and verify signed-in read and write"]
```

1. The incident lead records the outage start, suspends deployments and stops application writes, workers and scheduled jobs. Use edge maintenance rules while isolating the old writer. If isolation cannot be confirmed, keep the recovery application read-only until the incident lead resolves the risk of concurrent writers.
2. Verify the latest restorable time, select the recovery point and record expected loss. Check Cognito domain routing and test login. Start regional CodeBuild and apply the recovery network stack **before** restoring the private database.
3. Build the private runner and EKS while [restoring RDS](https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/USER_PIT.html) in the recovery subnet group with the intended security groups. Exclude database creation from the initial apply. Once restored, declare the instance in a dedicated database configuration with separate state. Match its intended Terraform address, including any module or count index. Add an [import block](https://developer.hashicorp.com/validated-designs/terraform/user-guide/import-existing-resources) for its identifier. Apply only a plan showing one import and zero additions, changes or destroys. Confirm a clean plan before resuming normal management.
4. Match the restored schema to a release manifest. A replicated application secret can be newer than the restored password. If an update is needed while the primary is unavailable, first [promote the replica to a standalone secret](https://docs.aws.amazon.com/secretsmanager/latest/userguide/standalone-secret.html) in the recovery Region. Reconcile logins and grants, reset credentials as needed and update the RDS endpoint and secret references. Verify TLS and a fresh connection before enabling regional rotation with the restored database's administrative secret.
5. Deploy the compatible image and SPA. Verify row counts and business invariants. Create the regional VPC origin, check its certificate and restrict its security group. Switch both API behaviors and confirm which SPA origin serves the compatible build. After CloudFront propagation, verify public sign-in, token refresh and an authorized read. Once the former writer is isolated, enable writes on the new primary and verify a controlled transaction.
6. Record actual RPO and RTO, communicate impact and monitor errors. Keep the former writer isolated. Rebuild it from the authoritative data before rehearsed failback. Re-establish secret replication from the authoritative version, verify rotation and confirm Cognito routing after recovery.

Perform a sample restore quarterly and a timed regional exercise twice a year. If daily recovery points suffice, daily cross-Region snapshot copies may replace continuous regional replication. If the approved targets cannot be met, compare a warm standby with the cost of downtime. Include database replica prerequisites, minimum EKS capacity and periodic promotion tests.

## 9. Security and operations

Use Cognito managed login with the authorization code flow and PKCE for the SPA. In Flask, validate the access token signature, issuer, token type, intended client, expiry and scopes. Cache public signing keys and refresh them on a new key ID with bounded retries. Reject tokens that cannot be verified. Enforce object ownership on every request. Require MFA for privileged accounts. Keep workforce identities separate.

Collect organization CloudTrail logs in an S3 Object Lock archive. Centralize GuardDuty findings and enable targeted AWS Config checks for public exposure, encryption and audit changes. Price broader Security Hub coverage, runtime monitoring and tracing against the risk profile. Review high-severity findings immediately.

**Telemetry.** Install the `amazon-cloudwatch-observability` add-on. It ships container logs to CloudWatch Logs and collects Container Insights metrics. Send EKS control plane and PostgreSQL logs to CloudWatch Logs as well. Instrument the API with OpenTelemetry-based Application Signals only after pricing its request-based charges. Run the public synthetic journeys as CloudWatch Synthetics canaries. Route CloudWatch alarms through SNS to the on-call channel. Defer a Prometheus and Grafana stack until CloudWatch proves limiting.

**Data handling.** Use structured logs with a request ID, route template, status and latency. Exclude bodies, credentials, tokens, cookies, personal identifiers and SQL parameters. Redact WAF logs and review sampled requests separately. Test trace attributes and database logging with synthetic identifiers before enabling them. Limit access to operators, encrypt logs and start with 30 days of application retention. Agree on audit retention, deletion obligations and backup expiry before accepting customer data.

| Owner | Responsibilities and signals |
|---|---|
| Engineering on-call | Check public synthetic journeys, API 5xx rate, p95 latency, WAF anomalies and database failover. Acknowledge pages and escalate to a named backup. |
| Platform owner | Manage Terraform, upgrades, node drains, add-ons and restores. Alert on low target count, missing AZ coverage, pending pods over five minutes, IP exhaustion and backup lag. |
| Backend owner | Own migrations, pool sizing and query performance. Watch connection utilization, CPU credits, storage, timeouts and failed rotations. |
| Security owner | Review access, emergency role use, findings and log samples. Validate recovery permissions independently. |
| Engineering lead | Agree availability and latency targets, confirm on-call coverage and review monthly spending and forecasts. |

These are responsibilities that a small team can share. Assign a primary and deputy before launch. Page on production impact and urgent security events. Route routine capacity and cost warnings to the engineering backlog. Track successful valid requests and end-to-end synthetic transactions so a failed sign-in or unexpected 403 is visible even when server errors remain low.

## 10. Decisions and trade-offs

Each choice fits the current stage. The last column states what it costs.

| Decision | Reason | Accepted trade-off |
|---|---|---|
| Four accounts | Isolates production and keeps audit logs and recovery copies beyond a compromised production administrator | Audit and log archive share one account. Dev and staging share another |
| EKS Auto Mode over self-managed Karpenter | AWS operates node provisioning, images and core add-ons | Per-instance management fee. No custom AMIs or node access |
| On-Demand production, Spot non-production | Predictable customer capacity and cheaper test environments | Interrupted tests. No Spot savings in production |
| AMD64 only at launch | One architecture to build, test and debug | Graviton savings wait for a benchmark |
| Terraform-owned internal ALB behind a CloudFront VPC origin | No public origin, no shared origin secret and a stable origin ARN | Two-step bootstrap. Target groups managed outside Helm |
| TLS ends at the ALB | Simple certificate handling inside private subnets | No encryption on the pod hop until classification requires it |
| Strict zone spread for the API | Guarantees replicas in both zones | Manual override to scale out during an AZ outage |
| RDS PostgreSQL Multi-AZ DB instance | Managed failover and PITR at the lowest baseline, with cross-Region backup replication | 60–120 second failover. The standby serves no reads |
| Direct connection pools | A small, calculable connection budget | The application absorbs reconnect storms until RDS Proxy is justified |
| Alternating-user rotation with a rollout | Credentials rotate without an outage window | Two logins per role and a rollout after each rotation |
| Cognito with a recovery replica | Existing users can sign in during a regional outage | No registration, password reset or TOTP during failover |
| GitHub Actions and Helm | One delivery model for a small team | No continuous drift correction as in GitOps |
| CodeBuild runners in private subnets | Reaches private cluster APIs without a runner fleet | Releases depend on CodeBuild and NAT egress |
| Backup-and-restore regional recovery | No standing recovery compute | Recovery takes hours and is proven only by drills |

## 11. Growth decisions

Measure peak demand using active users in the busiest interval, calls per session and burstiness. For example, 1,000 sessions each making 12 calls in five minutes average 40 requests per second. Test a 3× burst at 120 requests per second as an experiment. Neither figure predicts actual traffic. Measure p95 latency, error rate, database wait time, connection use and scale-out delay with realistic data.

| Trigger | Next decision |
|---|---|
| Latency rises while CPU stays low | Profile worker queues and SQL first. Add request-based scaling if the application tier is saturated. |
| CPU credits decline or database waits grow | Optimize expensive queries and indexes, then benchmark a general-purpose instance. |
| Primary is read-bound after tuning | Prepare independent master credential rotation, add a read replica and route only lag-tolerant reads. Cache measured hot paths. |
| Slow exports or email delay responses | Move idempotent work to SQS and scale a worker Deployment on queue age. |
| A surviving AZ cannot serve peak demand | Add baseline headroom or a third AZ and retest loss of a zone. |
| Restore drills exceed the agreed window | Evaluate a warm standby. Compare Aurora PostgreSQL if failover or write capacity remains limiting. |
| Additional teams need independent release or access controls | Separate staging, split audit and log archive accounts, and evaluate GitOps when managing multiple clusters. |

## 12. Launch checklist

These checks define acceptance criteria for implementation. Record results and owners before launch.

- [ ] Confirm data residency, retention, MFA requirements, peak demand, recovery scope and budget with Innovate Inc.
- [ ] Verify the selected Region pair, engine version, backup replication, instance availability, service quotas and [Auto Mode `TargetGroupBinding` behavior](https://docs.aws.amazon.com/eks/latest/userguide/auto-configure-alb.html), including the required target group tag and deletion handling. Save a dated cost estimate.
- [ ] Test deep SPA routes, API 401/403/404 responses, disabled API caching and private origin isolation. Verify direct S3 access and unauthorized network paths fail.
- [ ] Verify default-deny egress from startup, allowed key refresh, private cluster access and namespace isolation. Confirm that deploy credentials cannot assume migration or infrastructure roles, run unapproved workflows or change protected service accounts.
- [ ] Exercise a cold start, Spot interruption, rolling update, node drain, AZ loss and RDS failover under load. Record pod placement, connection peaks, errors and recovery time.
- [ ] Test [rotation network access](https://docs.aws.amazon.com/secretsmanager/latest/userguide/troubleshoot_rotation.html) to PostgreSQL, Secrets Manager and the RDS API. Exercise emergency rotation, PITR across a password change and promotion of a secret replica.
- [ ] Simulate an API rollout failure before SPA publication, then a separate failure after publication with an old browser session open. Verify schema compatibility and both rollback paths.
- [ ] Copy a protected recovery point to a clean account and restore locally without production credentials. Independently run the regional drill from recovery CodeBuild with the primary unavailable. Verify Terraform import, single-writer operation, measured RPO and RTO and alert delivery.
- [ ] Test managed login failover, token refresh, signing key discovery, supported MFA, disabled registration and password reset, and safe denial for TOTP-only users. Record customer impact and verify failback.
