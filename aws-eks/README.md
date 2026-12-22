# Coder Community Edition on AWS Marketplace (Amazon EKS)

Assets for the [Coder Community Edition](https://aws.amazon.com/marketplace/pp/prodview-34vmflqoi3zo4) AWS Marketplace container product. Customers launch a CloudFormation stack that creates a VPC, Aurora PostgreSQL Serverless v2, CloudFront and an EKS Auto Mode cluster. A CodeBuild job then installs Coder with Helm and creates the first admin.

- Customer documentation: [Install Coder on AWS](https://coder.com/docs/install/server/cloud/aws-marketplace).
- Releasing, publishing and testing changes: [RELEASING.md](./RELEASING.md).

## Files

| File | Purpose |
| --- | --- |
| `coder-ce-cloudformation.yaml` | CloudFormation stack launched from the Marketplace listing |
| `coder-ce-deploy.sh` | Deploy and teardown logic run by the stack's CodeBuild job |
| `coder-ce-helm-values.yaml` | Helm values for Coder |
| `coder-ce-storageclass.yaml` | Default gp3 EBS StorageClass (EKS Auto Mode) |
| `codebuild-image/` | Image the CodeBuild job runs in: AWS CLI, kubectl, eksctl, Helm, and the matching Coder CLI and Terraform ([README](./codebuild-image/README.md)) |
| `seller/marketplace-notifications.yaml` | One-time seller-account stack that emails on Marketplace change set results |

The four `coder-ce-*` files are published together to S3 as a versioned, SHA-256-pinned [asset release](./RELEASING.md#asset-releases).

## What the stack does

1. **CloudFormation** creates the VPC (two private subnets, no public subnets), a regional NAT gateway, Aurora (IAM authentication, RDS-managed master password), CloudFront, a KMS key, the admin password secret, the IAM roles and the CodeBuild job.
2. **The deployment job** (`coder-ce-deploy.sh deploy`) checks every asset against the template's SHA-256s, then creates the EKS Auto Mode cluster, the namespaces, policies and node pools described below, the `coder_iam` database role, installs Coder, creates the first admin, configures Coder Agents, points CloudFront at Coder and checks it through CloudFront. Every step is idempotent.
   - On a stack create the job signals a wait condition; on a stack update it answers the deploy trigger's custom resource. A failed job fails the create or update.
   - The CodeBuild `PRE_BUILD` phase checks the assets and `BUILD` deploys, so a failed `PRE_BUILD` means an asset problem.
3. **Stack deletion** runs `coder-ce-deploy.sh teardown` first: it detaches CloudFront, uninstalls Coder, deletes the load balancer, namespaces, volumes, node pools, cluster and CloudFront VPC origin. Aurora is kept as a final snapshot, and the CloudFront log bucket is retained (logs expire after 90 days).

## Network

- **Ingress:** the Coder NLB is internal, in the two private subnets. CloudFront reaches it through a [CloudFront VPC origin](https://docs.aws.amazon.com/AmazonCloudFront/latest/DeveloperGuide/private-content-vpc-origins.html) (`<cluster>-<region>`), and the NLB's security group allows only the `com.amazonaws.global.cloudfront.origin-facing` ranges.
- **Egress:** the VPC has only private subnets. Everything reaches the internet through one [regional NAT gateway](https://docs.aws.amazon.com/vpc/latest/userguide/nat-gateways-regional.html) in manual mode, with one Elastic IP per Availability Zone. The addresses are fixed for the life of the stack and listed in the `NatGatewayPublicIps` output; allow-list them to recognise traffic from Coder and workspaces.
- **No public subnets:** nothing in the stack needs them, because ingress comes through CloudFront. To expose a service with an internet-facing load balancer, add public subnets to the VPC yourself.
- **Client IPs:** coderd trusts `X-Forwarded-For` only from the VPC CIDR and uses the rightmost address outside it, so audit logs show the viewer's IP. Workspaces can't reach coderd directly (see [Workspace egress](#workspace-egress)), so they can't forge it.
- **Availability Zones:** the first two zones, by name, that support both EKS and CloudFront VPC origins (zone IDs `use1-az3`, `usw1-az2`, `apne1-az3` and `cac1-az3` are skipped).
- CloudFront creates the `AWSServiceRoleForCloudFrontVPCOrigin` service-linked role the first time an account uses VPC origins.

## Workspaces

| | `coder` namespace | `coder-ws` namespace |
| --- | --- | --- |
| Runs | coderd | Workspaces. Set `coder-ws` (the `WorkspaceNamespace` output) as the namespace in Kubernetes templates |
| Service account | `coder` | `coder-ws`, no Kubernetes API token |
| AWS identity (EKS Pod Identity) | `CoderServerRole` | `CoderWorkspaceRole` (no permissions; attach policies to the `CoderWorkspaceRoleArn` output) |
| Kubernetes permissions | None; coderd can't create workspaces here | coderd manages pods, PVCs and deployments through a Role from the chart's `workspaceNamespaces` |
| Node pool | `coder-control-plane` | `coder-workspaces` |

### Admission policies

Bound to `coder-ws`, so they apply to every template:

| Policy | Kind | Effect |
| --- | --- | --- |
| `coder-ws-service-account` | Mutating | Pods with a blank or `default` service account run as `coder-ws`, with the API token volume removed. A template that names another service account keeps it |
| `coder-ws-node-pool` | Mutating | Pods without a `karpenter.sh/nodepool` node selector get `coder-workspaces` and its toleration. To use another pool, set the selector and toleration in the template |
| `coder-ws-no-host-network` | Validating | Rejects `hostNetwork: true`, which network policies don't apply to |

All use `failurePolicy: Fail`. `kubectl get pod -n coder-ws <pod> -o yaml` shows a pod after the policies ran.

### Workspace egress

The deployment job turns on EKS Auto Mode [network policy enforcement](https://docs.aws.amazon.com/eks/latest/userguide/auto-net-pol.html) and applies the `coder-ws-egress` NetworkPolicy to every pod in `coder-ws`. Workspaces can reach the internet, including the access URL, and nothing in the VPC or the Service range except DNS and Pod Identity:

| Destination | Allowed |
| --- | --- |
| Internet, AWS APIs, the CloudFront access URL (through the NAT gateway) | Yes |
| DNS: CoreDNS at the Service CIDR's `.10` address, port 53 (Auto Mode runs it on each node) | Yes |
| EKS Pod Identity, `169.254.170.23:80` | Yes |
| The VPC CIDR: coderd's pod, the NLB, Aurora, nodes, other workspaces | No |
| The Service range, including `coder.coder.svc` | No |
| Other link-local addresses, including instance metadata | No |

- The agent connects through the access URL, so terminals, apps and port forwarding work as usual.
- After installing Coder, the job starts a test pod in `coder-ws` and fails the deployment if it can reach coderd. If the test pod can't run, the job only warns.
- Ingress isn't restricted. Other workspaces can't connect to a workspace because their own egress is blocked.
- **Extending it:** Kubernetes allows a connection if any policy that selects the pod allows it. Add your own `NetworkPolicy` in `coder-ws` to open a destination (an internal service, a VPC endpoint), or restrict internet egress with Auto Mode's DNS-based `ApplicationNetworkPolicy` or a `ClusterNetworkPolicy`. Every deployment job run re-applies `coder-ws-egress`, so keep your rules in separately named policies.
- Privileged workspaces (for example Docker-in-Docker) can reach the node and get around the policy. Nitro Sandboxes don't have that problem.

### Nitro Sandboxes

Workspaces can run in [EC2 Nitro Sandboxes](https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/amazon-ec2-nitro-sandboxes.html), a lightweight VM per pod, by setting `runtimeClassName: isolated-sandbox` in the template's pod spec. Nothing else needs setting up.

- Auto Mode launches separate sandbox-capable nodes for sandbox workspaces (`kubectl get nodes -L eks.amazonaws.com/nitro-sandbox`). The first sandbox workspace on a new node waits about a minute for it; later ones start faster.
- On `m6a` (two threads per core), request CPU in multiples of 2. Don't request `ephemeral-storage`: sandboxes report none.
- Use `ReadWriteOncePod` volumes. Sandboxes have no GPUs, `hostNetwork` or `hostPath` access to the node, and limit outbound connections and DNS queries per pod; see the EC2 page.
- A sandbox runs its own IMDSv2 metadata service at `169.254.169.254` that returns only the Region, zone and partition, with no credentials. The egress policy doesn't affect it.

## Node pools

Two EKS Auto Mode node pools on the built-in `default` NodeClass, on-demand, AMD-based, non-burstable M-family instances. Both are tainted, so other pods stay on Auto Mode's built-in pools:

| Node pool | Runs | Instance types |
| --- | --- | --- |
| `coder-control-plane` | coderd (fixed at 1 vCPU and 2 GiB) | `m7a.large`, `m6a.large` |
| `coder-workspaces` | Workspace pods | `m7a` and `m6a`, `xlarge` to `4xlarge`. `large` is left out because it can't run Nitro Sandboxes |

- Auto Mode picks the cheapest listed type that fits, usually `m6a`. Edit the `node.kubernetes.io/instance-type` requirement to change the list.
- Only empty nodes are consolidated, so running workspaces aren't moved. Nodes are replaced after 14 days; workspaces on an expiring node get up to 24 hours to stop.
- Limits: 16 vCPU and 64 GiB for the control plane, 256 vCPU and 1024 GiB for workspaces (`kubectl edit nodepool <name>`). A deployment job run resets them.

## Database

- Aurora PostgreSQL Serverless v2 scales between 0.5 ACU and `DatabaseMaxCapacity` (default 16, up to 128).
- `DatabaseHighAvailability=true` adds a reader in the other Availability Zone that Aurora fails over to. It scales with the writer, so it roughly doubles the database cost.
- After a failover, restart coderd (`kubectl -n coder rollout restart deployment/coder`): web terminals, port forwarding and apps can stop working until it restarts. Turning `DatabaseHighAvailability` off after a failover deletes the reader even if it is now the writer, which causes another failover.
- coderd connects as `coder_iam` with RDS IAM authentication. `coder_iam` owns the Coder database and has no other privileges.

## Coder Agents (Amazon Bedrock)

Two parameters, both on by default, add Amazon Bedrock providers to Coder Agents:

| Parameter | Provider | Models | Bedrock API |
| --- | --- | --- | --- |
| `EnableBedrockAnthropic` | `aws-bedrock-anthropic` | Claude Sonnet 5.5 (`us.anthropic.claude-sonnet-5-5`, the default model) and Claude Haiku 5.5 (`us.anthropic.claude-haiku-5-5`) | `bedrock-runtime` InvokeModel, US cross-Region inference profiles |
| `EnableBedrockOpenAI` | `aws-bedrock-openai` | GPT-6.2 Sol (`openai.gpt-6.2-sol`, the default when Claude is off) and GPT-6 Luna (`openai.gpt-6-luna`) | `bedrock-mantle` Responses API |

- Both call Bedrock in `us-east-1`, whatever the stack's Region. coderd signs requests with `CoderServerRole` through Pod Identity; no AWS or Bedrock API keys are stored.
- Each parameter adds a Bedrock policy to `CoderServerRole` for these models, including `aws-marketplace:Subscribe` for their Marketplace products. The account needs a valid AWS Marketplace payment method.
- Turning a parameter off disables that provider and removes the policy. Other models and providers you configure are left alone; a deployment job run resets the four models above.
- The job signs in as the first admin to configure this. If that admin's password was changed, it skips the step with a warning.

## IAM

| Role | Used by | Permissions |
| --- | --- | --- |
| `CoderDeployRole` | CodeBuild job | eksctl's [documented minimum](https://eksctl.io/usage/minimum-iam-policies/) without IAM writes, scoped to this cluster and its `eksctl-<cluster>-*` stacks, plus this stack's secrets, KMS key, CloudFront distribution and VPC origins, `/coder-ce/<cluster>/*` SSM parameters and `/aws/eks/<cluster>/*` log groups. It can pass the EKS and pod roles but can't change IAM |
| `CoderEksClusterRole` | EKS cluster | `AmazonEKSClusterPolicy`, the Auto Mode compute, block storage, load balancing and networking policies, and `AmazonEKSVPCResourceController` |
| `CoderEksNodeRole` | Auto Mode nodes | `AmazonEKSWorkerNodeMinimalPolicy`, `AmazonEC2ContainerRegistryPullOnly`, `AmazonElasticContainerRegistryPublicReadOnly` (`aws` partition) |
| `CoderServerRole` | coderd (`coder/coder`) | `rds-db:connect` as `coder_iam`; the Coder Agents Bedrock models when enabled |
| `CoderWorkspaceRole` | Workspaces (`coder-ws/coder-ws`) | None |
| `CoderDeployTriggerRole`, `AvailabilityZoneSelectorRole` | The two Lambda functions | Run this CodeBuild project; describe Availability Zones and the Aurora writer; write to their own log groups |

## Operating a stack

- **Admin login:** the `CoderAdminUsername` output; the password is in the `CoderAdminPasswordSecretArn` secret.
- **kubectl access:** set `ClusterAdminPrincipalArn` to your IAM role or user.
- **Logs:** the job's log group is the `DeploymentLogs` output. `LogRetentionInDays` (default 30) applies to it, the Lambda log groups and the EKS control plane log group.
- **Upgrade Coder:** update the stack with a new `CoderVersion`. Coder can't be downgraded, so the job fails if `CoderVersion` is older than the installed Coder. The Kubernetes version isn't upgraded automatically.
- **If a deployment or update fails:** CloudFormation rolls the template back, but the cluster keeps whatever the job had already changed. Fix the cause and run the same update again, or start the `<cluster>-deploy` CodeBuild project to re-run the job with the current settings. After a failed Coder upgrade, update with the version Helm installed or a later one.

## Known limitations

- There's a single coderd replica, so a Coder upgrade, a stack update that changes coderd, or a control-plane node replacement (every 14 days) causes about a minute of downtime.
- Expected log messages: a first start logs one `[crit]` key-rotation duplicate-key error, and a restarted coderd warns that it can't ping the previous replica. Both are harmless.

## Asset releases

See [RELEASING.md](./RELEASING.md) for how releases are made. Each stack runs the release in its `AssetsVersion` output.

| Release | Changes | Updating to it |
| --- | --- | --- |
| `1.0.0`–`1.0.5` | Initial releases | |
| `1.0.6` | Workspace egress policy and `hostNetwork` rejection in `coder-ws`. `coder-workspaces` starts at `xlarge` for Nitro Sandboxes | Existing `large` workspace nodes are replaced, which restarts their workspaces (volumes are kept) |
| `1.0.7` | The egress policy also blocks the Service range (`coder.coder.svc` was reachable) and all link-local addresses except Pod Identity, and allows DNS only to CoreDNS. The job checks that `coder-ws` can't reach coderd. New `NatGatewayPublicIps` output | Stack update; no restarts |
| `1.0.8` | One regional NAT gateway (manual mode, one fixed Elastic IP per zone) replaces the two zonal NAT gateways, and the public subnets are removed | Outbound IP addresses change; take the new ones from `NatGatewayPublicIps` |
