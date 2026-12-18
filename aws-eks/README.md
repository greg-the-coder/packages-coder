# Coder Community Edition on AWS Marketplace (Amazon EKS)

Assets for the [Coder Community Edition](https://aws.amazon.com/marketplace/pp/prodview-34vmflqoi3zo4) AWS Marketplace container product. Customers launch a CloudFormation stack that creates a VPC, Aurora PostgreSQL Serverless v2, CloudFront and an EKS Auto Mode cluster. A CodeBuild job then installs Coder with Helm and creates the first admin.

Customer documentation: [Install Coder on AWS](https://coder.com/docs/install/server/cloud/aws-marketplace).

## Files

| File | Purpose | Published to S3 |
| --- | --- | --- |
| `coder-ce-cloudformation.yaml` | CloudFormation stack launched from the Marketplace listing | `community-edition/v<version>/coder-ce-cloudformation.yaml` |
| `coder-ce-deploy.sh` | Deploy and teardown logic run by the stack's CodeBuild job | `community-edition/v<version>/coder-ce-deploy.sh` |
| `coder-ce-helm-values.yaml` | Helm values for Coder | `community-edition/v<version>/coder-ce-helm-values.yaml` |
| `coder-ce-storageclass.yaml` | Default gp3 EBS StorageClass (EKS Auto Mode) | `community-edition/v<version>/coder-ce-storageclass.yaml` |
| `codebuild-image/` | Verified image the CodeBuild job runs in, with the AWS CLI, kubectl, eksctl, Helm, and the matching Coder CLI and Terraform. Also usable for custom Coder deployment automation ([README](./codebuild-image/README.md)) | No, published to ECR Public |
| `seller/marketplace-notifications.yaml` | One-time stack in the seller account: emails on Marketplace change set success, failure or cancellation | No |

All S3 objects live in `s3://codermktplc-assets/`. `<version>` is the asset release version (see [Asset releases](#asset-releases)), not the Coder version.

### Legacy objects

Marketplace versions published before these files existed launch `community-edition/eks-cluster.yaml`, which downloads `community-edition/coder-core-values-v2.yaml` and `community-edition/storageclass.yaml`. Those objects are frozen. Nothing in this repository writes to them, so existing versions keep deploying as they did when published.

## What the stack does

1. **CloudFormation** creates the VPC, Aurora (IAM authentication enabled, RDS-managed master password), CloudFront, a KMS key, the admin password secret, the IAM roles (including the EKS cluster and node roles), the log groups, and the CodeBuild job.
2. **`coder-ce-deploy.sh deploy`** (CodeBuild) runs these steps, after the job has checked every asset against the SHA-256 in the template (see [Asset releases](#asset-releases)):
   1. Creates the EKS Auto Mode cluster with eksctl, using the stack's EKS cluster and node roles.
   2. Creates the `coder` and `coder-ws` namespaces and the `coder-ws` service account, applies the `coder-ws` admission policies, creates the two Coder node pools, and links both pod roles with EKS Pod Identity.
   3. Creates the passwordless `coder_iam` database role from an in-cluster Job and makes it the owner of the Coder database (see [Database](#database)).
   4. Installs Coder with Helm.
   5. Restricts the NLB to CloudFront's origin-facing IP ranges.
   6. Creates the first admin over a port-forward, before the deployment is reachable.
   7. Configures the Coder Agents providers and models that `EnableBedrockAnthropic` and `EnableBedrockOpenAI` turn on.
   8. Creates a CloudFront VPC origin for the NLB and points CloudFront at it.
   9. Checks `/api/v2/buildinfo` through CloudFront.
   10. Signals the stack. Any failure signals the stack immediately. On a stack create the job signals a wait condition; on a stack update it answers the deploy trigger's custom resource, so a failed job fails the update and CloudFormation rolls the stack back. During that rollback the trigger doesn't re-run the job; start the `<cluster>-deploy` CodeBuild project to re-apply the previous settings.

   The CodeBuild `PRE_BUILD` phase downloads and checks the assets; the `BUILD` phase runs `coder-ce-deploy.sh`. A failed `PRE_BUILD` phase means an asset problem, a failed `BUILD` phase a deployment problem.
3. **Stack deletion** runs `coder-ce-deploy.sh teardown` before the network is deleted:
   1. Points CloudFront back at its placeholder origin.
   2. Uninstalls Coder and deletes the load balancer, both namespaces and their volumes, and the Coder node pools.
   3. Deletes the EKS cluster and its control plane log group, the CloudFront VPC origin and leftover security groups.
   4. Answers CloudFormation's Delete request.

   Aurora is kept as a final snapshot. The CloudFront log bucket is retained, and its logs expire after 90 days. The CodeBuild and Lambda log groups are deleted with the stack.

### Database

- Aurora PostgreSQL Serverless v2 scales between 0.5 ACU and `DatabaseMaxCapacity` (default 16 ACU, up to 128). Raise it with a stack update if Aurora stays at its maximum.
- By default Aurora has only a writer, so if the writer or its Availability Zone fails, Coder is down until Aurora replaces the instance. `DatabaseHighAvailability=true` adds a reader (`<cluster>-aurora-reader`) in the other zone, which Aurora fails over to automatically. The reader scales with the writer, so it roughly doubles the database cost. coderd uses the cluster endpoint, which follows the writer.
- After a failover, restart coderd: `kubectl -n coder rollout restart deployment/coder`. Coder keeps connection coordination data in tables that aren't replicated, so web terminals, port forwarding and workspace apps can stop working until coderd restarts. Turning `DatabaseHighAvailability` off after a failover deletes the reader instance even if it is now the writer, which causes another brief failover.
- coderd connects as `coder_iam` with RDS IAM authentication. `coder_iam` owns the Coder database and so its `public` schema, where Coder's migrations create their tables. It isn't a member of the master user and has no other privileges.
- The master user is a member of `coder_iam` only inside the transaction that hands the database over, which PostgreSQL 16 and later require, and never inherits from it. `coder_iam` holds `rds_iam`, and a master that inherited `rds_iam` would have to use IAM authentication, so its password would stop working. CONNECT on the `postgres` and `template1` databases is revoked from `PUBLIC`. On Aurora, `template1` may belong to `rdsadmin`; the job then only logs a warning.
- Stacks created with asset release `1.0.1` or `1.0.2` left the master inheriting `rds_iam`, so the master password stopped working after the first deployment. On those stacks the database step of a re-run logs `PAM authentication failed` and a warning, and the deployment continues with the existing setup. To use the master password again, connect as the master with an [IAM authentication token](https://docs.aws.amazon.com/AmazonRDS/latest/AuroraUserGuide/UsingWithRDS.IAMDBAuth.Connecting.html) and run `REVOKE coder_iam FROM <master>;`, or recreate the stack.

### Logs

`LogRetentionInDays` (default 30) sets the retention of the CodeBuild job's log group (the `DeploymentLogs` output), both Lambda log groups and the EKS control plane log group (`/aws/eks/<cluster>/cluster`, all log types). The deployment job applies it to the EKS log group on every run, so a stack update changes it too.

- CloudFormation names the CodeBuild and Lambda log groups (`<stack>-<logical ID>-<suffix>`), so a log group left behind by an earlier stack with the same name can't block creating a new stack.
- The job and the functions can write only to their own log group and can't create log groups, so nothing recreates a group without retention after the stack deletes it.

### Network

- The Coder NLB is internal. It sits in the two private subnets and has no public IP addresses. CloudFront reaches it through a [CloudFront VPC origin](https://docs.aws.amazon.com/AmazonCloudFront/latest/DeveloperGuide/private-content-vpc-origins.html) named `<cluster>-<region>`, so the NLB can't be reached directly from the internet.
- The EKS cluster uses only the two private subnets, so every node, including the built-in `system` and `general-purpose` pools' nodes, is private and reaches the internet through the stack's NAT gateways. Allow-list the NAT gateways' Elastic IPs to recognise workspace traffic. The public subnets hold only the NAT gateways. Clusters created by asset release `1.0.3` or earlier also used the public subnets; a stack update moves them to the private subnets, and the deployment job warns about nodes that still have public IPs (`kubectl delete node <name>` replaces them).
- The NLB's security group allows only the `com.amazonaws.global.cloudfront.origin-facing` ranges, which is the rule CloudFront documents for VPC origins. The deployment job copies the ranges into `loadBalancerSourceRanges`, so a re-run picks up changes to the list.
- Client IP addresses: coderd sees requests coming from VPC addresses (the VPC origin and the NLB). CloudFront appends the viewer's address to `X-Forwarded-For`, and coderd trusts that header only from the VPC CIDR (`CODER_PROXY_TRUSTED_HEADERS`, `CODER_PROXY_TRUSTED_ORIGINS`). It uses the rightmost address outside the VPC, so audit logs show the viewer's IP and a client can't spoof it through CloudFront. Workspaces can't reach coderd directly either (see [Workspace network policy](#workspace-network-policy-coder-ws)), so they can't set the recorded IP by sending their own `X-Forwarded-For`. Stacks on asset release `1.0.5` had this gap.
- The subnets use the first two Availability Zones, by name, that both EKS and CloudFront VPC origins support. The `AvailabilityZones` custom resource skips zone IDs `use1-az3`, `usw1-az2`, `apne1-az3` and `cac1-az3`.
- CloudFront creates the `AWSServiceRoleForCloudFrontVPCOrigin` service-linked role the first time an account uses VPC origins.
- Stacks created before the NLB became internal must be deleted and recreated: the load balancer scheme and the subnets' Availability Zones both changed.

### Kubernetes namespaces

| Namespace | Runs | Service account | Kubernetes permissions | AWS identity (EKS Pod Identity) |
| --- | --- | --- | --- | --- |
| `coder` | Coder control plane (coderd) | `coder` | No Role in this namespace, so coderd can't create workspaces here | `CoderServerRole` |
| `coder-ws` | Workspaces | `coder-ws` (no API token mounted) | None. coderd manages pods, PVCs and deployments here through a Role and RoleBinding from the chart's `coder.serviceAccount.workspaceNamespaces` (no ClusterRole) | `CoderWorkspaceRole` |

In Kubernetes workspace templates, set the namespace to `coder-ws` (the `WorkspaceNamespace` output). Workspaces in `coder` fail, because coderd can't create pods there.

### Workspace admission policies (`coder-ws`)

The deployment job applies two `MutatingAdmissionPolicy` objects (Kubernetes 1.36 or later), bound to the `coder-ws` namespace. They change workspace pods at creation, so a template's `kubernetes_pod` or `kubernetes_deployment` spec isn't the whole story. They work the same for every template, including your own:

| Policy | Applies to | Sets |
| --- | --- | --- |
| `coder-ws-service-account` | Pods whose service account is blank or `default` | `serviceAccountName: coder-ws` and `automountServiceAccountToken: false`, and removes the Kubernetes API token volume (`kube-api-access-*`) and its mounts |
| `coder-ws-node-pool` | Pods without a `karpenter.sh/nodepool` node selector | Node selector `karpenter.sh/nodepool: coder-workspaces` and a toleration for the `coder.com/node-pool=coder-workspaces:NoSchedule` taint, added to the pod's own selectors and tolerations |

- **Service account:** workspaces get `CoderWorkspaceRole` and no Kubernetes API token, whether the template sets `service_account_name = "coder-ws"`, `"default"` or nothing. A template that names another service account in `coder-ws` keeps it, along with that account's token and Pod Identity association. The namespace's `default` service account also has `automountServiceAccountToken: false`.
- **Ordering:** Kubernetes' built-in ServiceAccount admission plugin runs before admission policies, so by then a blank service account already reads `default` and may have its token mounted. That's why the policy matches `default` and removes the token volume. Mutating webhooks run after admission policies, so the EKS Pod Identity webhook injects credentials for `coder-ws`.
- **Node pool:** to run a workspace on another node pool, set `karpenter.sh/nodepool` in the template's node selector and add a toleration for that pool's taints.
- **Debugging:** `kubectl get pod -n coder-ws <pod> -o yaml` shows the pod after the policies ran, and `kubectl get mutatingadmissionpolicies` lists them. Both policies use `failurePolicy: Fail`, so if a policy can't be evaluated the pod is rejected rather than created with the default identity.

### Workspace network policy (`coder-ws`)

The deployment job turns on EKS Auto Mode's [network policy enforcement](https://docs.aws.amazon.com/eks/latest/userguide/auto-net-pol.html) (the `amazon-vpc-cni` ConfigMap in `kube-system`) and applies a base egress policy to every pod in `coder-ws`:

| Object | Kind | Effect |
| --- | --- | --- |
| `coder-ws-egress` | `NetworkPolicy` | Egress allowed to `0.0.0.0/0` except the VPC CIDR (`192.168.0.0/16`) and the instance metadata service (`169.254.169.254`) |
| `coder-ws-no-host-network` | `ValidatingAdmissionPolicy` | Rejects pods with `hostNetwork: true`, which network policies don't apply to |

- **Allowed:** the internet and AWS APIs through the NAT gateways, the access URL (CloudFront), DNS (Auto Mode's node-local resolver listens on the Service CIDR, outside the VPC), and EKS Pod Identity credentials (`169.254.170.23`). The Coder agent connects through the access URL, so terminals, apps and port forwarding work as before.
- **Blocked:** everything with a VPC address: coderd's pod, the internal NLB, Aurora, the nodes and other workspaces. A workspace can't read coderd's metrics, reach the database port or connect to another user's workspace over the pod network.
- **Ingress** isn't restricted by this policy. Other workspaces can't open connections to a workspace because their own egress is blocked; pods in other namespaces can.
- **Extending it:** the policy is a starting point. Kubernetes allows a connection if any policy that selects the pod allows it, so:
  - to open a VPC address (for example an internal service or a VPC endpoint), add another `NetworkPolicy` in `coder-ws` with that `ipBlock`, `podSelector` or `namespaceSelector`;
  - to restrict internet egress further (for example to an egress proxy or a list of CIDRs), replace the `to:` rule in `coder-ws-egress`. Auto Mode also supports [DNS-based rules](https://docs.aws.amazon.com/eks/latest/userguide/auto-net-pol.html) (`ApplicationNetworkPolicy`) and cluster-wide policies.
  - The deployment job re-applies `coder-ws-egress` on each stack update, so keep your own rules in separately named policies, or re-apply your edited version after an update.
- **Privileged workspaces** (for example Docker-in-Docker with `privileged: true`) can reach the node and get around the policy. Don't allow them in templates if workspace isolation matters.
- **Debugging:** `kubectl get networkpolicy -n coder-ws` and `kubectl get validatingadmissionpolicies`. Inside a workspace, `curl -m 5 http://<coderd pod IP>:8080` should time out.

### Node pools

The deployment job creates two EKS Auto Mode node pools on the built-in `default` NodeClass. Both are on-demand AMD-based M-family instances (no burstable T-family), and both are tainted, so other pods stay on Auto Mode's built-in `general-purpose` pool:

| Node pool | Runs | Instance types | Taint |
| --- | --- | --- | --- |
| `coder-control-plane` | coderd (Helm `nodeSelector` and `tolerations`) | `m7a.large`, `m6a.large` (2 vCPU, 8 GiB) | `coder.com/node-pool=coder-control-plane:NoSchedule` |
| `coder-workspaces` | Workspace pods in `coder-ws` (`coder-ws-node-pool` policy) | `m7a` and `m6a`, `xlarge` to `4xlarge` (4 to 16 vCPU, 16 to 64 GiB) | `coder.com/node-pool=coder-workspaces:NoSchedule` |

- The previous template used `t3.large` (2 vCPU, 8 GiB). `m7a.large` and `m6a.large` are the non-burstable AMD equivalents. coderd has a fixed 1 vCPU and 2 GiB (requests equal limits), which fits on a `large` node.
- Auto Mode launches the cheapest listed type that fits the pending pods and is offered in the Region. That is usually `m6a`, which costs less than `m7a`. To use only `m7a`, edit the node pool's `node.kubernetes.io/instance-type` requirement.
- Workspace nodes start at `xlarge` so that every node in the pool can run [EC2 Nitro Sandboxes](https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/amazon-ec2-nitro-sandboxes.html) (`runtimeClassName: isolated-sandbox` in the pod spec): `m7a.large` and `m6a.large` don't support them. Several small workspaces share one node, so the larger minimum mostly matters when only one workspace is running.
- Sandboxed workspaces: on `m6a` (two threads per core) request CPU in multiples of 2; `m7a` has one thread per core. Sandboxes don't report ephemeral storage, so don't request `ephemeral-storage`. See the EC2 page for the other limits (no GPUs, no `hostNetwork` or `hostPath` to the node, outbound connection and DNS rate limits).
- Both pools consolidate only empty nodes, so running workspaces and coderd aren't moved to pack nodes. Nodes are replaced after 14 days (`expireAfter: 336h`). That restarts the single coderd replica, and workspaces on an expiring node get up to 24 hours to stop.
- Limits: 16 vCPU and 64 GiB for the control plane, 256 vCPU and 1024 GiB for workspaces. Change them with `kubectl edit nodepool <name>`. A re-run of the deployment job resets them.

### Coder Agents (Amazon Bedrock)

Two parameters, both on by default, add Amazon Bedrock providers to Coder Agents:

| Parameter | Provider | Models | Bedrock API |
| --- | --- | --- | --- |
| `EnableBedrockAnthropic` | `aws-bedrock-anthropic` ("AWS Bedrock (Anthropic)") | Claude Sonnet 5.5 (`us.anthropic.claude-sonnet-5-5`, the default model) and Claude Haiku 5.5 (`us.anthropic.claude-haiku-5-5`) | `bedrock-runtime` InvokeModel, US cross-Region inference profiles |
| `EnableBedrockOpenAI` | `aws-bedrock-openai` ("AWS Bedrock (OpenAI)") | GPT-6.2 Sol (`openai.gpt-6.2-sol`, the default model when Claude is off) and GPT-6 Luna (`openai.gpt-6-luna`) | `bedrock-mantle` Responses API |

- Both providers call Bedrock in `us-east-1`, whatever Region the stack runs in: `bedrock-mantle` serves these GPT models only there, and the Claude profiles route within the US.
- coderd signs Bedrock requests with `CoderServerRole` through EKS Pod Identity. No AWS keys or Bedrock API keys are stored in Coder or Secrets Manager.
- Each parameter also adds the matching Bedrock policy to `CoderServerRole`, limited to these models. It includes `aws-marketplace:Subscribe` for these models' Marketplace products only, so the first invocation can subscribe the account to them. The account needs a valid payment method for AWS Marketplace.
- Turning a parameter off on a stack update disables that provider in Coder and removes the policy. Models and providers you add or change in Coder are left alone, apart from the four models above, which a re-run resets to these settings.
- The deployment job signs in as the first admin to configure Coder. If that admin's password was changed, a re-run skips this step with a warning.

### IAM

| Role | Used by | Permissions |
| --- | --- | --- |
| `CoderDeployRole` | CodeBuild job | eksctl's [documented minimum](https://eksctl.io/usage/minimum-iam-policies/) without IAM writes, scoped to `eksctl-<cluster>-*` stacks and this cluster, plus this stack's secrets, KMS key, CloudFront distribution, CloudFront VPC origins tagged `coder:stack=<stack name>`, `/coder-ce/<cluster>/*` SSM parameters and `/aws/eks/<cluster>/*` log groups. It can pass the EKS cluster and node roles (to EKS and EC2 only) and the two pod roles, but can't create, change or attach policies to IAM roles |
| `CoderEksClusterRole` | EKS cluster (Auto Mode) | `AmazonEKSClusterPolicy` and the Auto Mode policies `AmazonEKSComputePolicy`, `AmazonEKSBlockStoragePolicy`, `AmazonEKSLoadBalancingPolicy`, `AmazonEKSNetworkingPolicy`, plus `AmazonEKSVPCResourceController` |
| `CoderEksNodeRole` | EKS Auto Mode nodes | `AmazonEKSWorkerNodeMinimalPolicy`, `AmazonEC2ContainerRegistryPullOnly`, and (in the `aws` partition) `AmazonElasticContainerRegistryPublicReadOnly` |
| `CoderServerRole` | coderd pod (EKS Pod Identity, `coder/coder` service account only) | `rds-db:connect` as `coder_iam` on this Aurora cluster. When enabled, invoking the Coder Agents models above on Bedrock and subscribing to their Marketplace products |
| `CoderWorkspaceRole` | Workspace pods (EKS Pod Identity, `coder-ws/coder-ws` service account only) | None. Attach policies to the `CoderWorkspaceRoleArn` output to give workspaces AWS access |
| `CoderDeployTriggerRole` | Trigger Lambda | Start, stop and list builds of this CodeBuild project; write to its own log group |
| `AvailabilityZoneSelectorRole` | Availability Zone selector Lambda | `ec2:DescribeAvailabilityZones`; write to its own log group |

### Operating a stack

- **Admin login**: the `CoderAdminUsername` output, with the password in the `CoderAdminPasswordSecretArn` secret.
- **Re-run a failed deployment**: start the `<cluster>-deploy` CodeBuild project again. Every step is idempotent.
- **Upgrade Coder**: update the stack with a new `CoderVersion`. This re-runs the deployment job. The Kubernetes version is not upgraded automatically. Coder can't be downgraded, so the job fails if `CoderVersion` is older than the installed Coder. That happens after a failed upgrade: CloudFormation rolls `CoderVersion` back, but Helm may already have upgraded Coder. Update the stack with the installed version or a later one.
- **kubectl access**: set `ClusterAdminPrincipalArn` to your IAM role or user.

## Asset releases

The four `coder-ce-*` files above are versioned together as an **asset release**, independently of Coder releases. The first release was `1.0.0`.

| Release | Changes | Upgrading from the previous release |
| --- | --- | --- |
| `1.0.0` | First release, used to test the release versioning and SHA-256 integrity checks | |
| `1.0.1` | CloudFormation owns the EKS cluster and node roles, and the deployment job has no IAM write permissions. `coder_iam` owns the Coder database instead of being a member of the master user. New `DatabaseMaxCapacity` and `LogRetentionInDays` parameters. coderd fixed at 1 vCPU and 2 GiB on `large` control-plane nodes | Recreate test stacks made with `1.0.0` instead of updating them: an updated cluster would keep the IAM roles eksctl created, which the new deployment job can't delete on teardown |
| `1.0.2` | Fixes `1.0.1` deployments failing with `AccessDenied` on `iam:PassRole` for the EKS node role: the deployment role may pass the EKS cluster and node roles to EKS and EC2 | Stack update from `1.0.1`. A `1.0.1` stack that failed to create must be deleted and created again |
| `1.0.3` | CloudFormation generates the CodeBuild and Lambda log group names (the `DeploymentLogs` output now shows the job's real log group), and the Lambda roles lose `AWSLambdaBasicExecutionRole` (they can write only to their own log group). Fixes creating a stack failing at once because a log group of an earlier stack with the same name still exists. Fixes re-runs failing at the database step with `PAM authentication failed` (see [Database](#database)). A failed deployment job now fails a stack update. The buildspec checks assets in `PRE_BUILD` and deploys in `BUILD` | Stack update: the log groups are replaced, and their old logs are deleted |
| `1.0.4` | The EKS cluster uses only the private subnets, so no node gets a public IP address or bypasses the NAT gateways. Fixes upgrades failing with `Coder did not answer on the port-forward` when the new coderd pod lands on a node Auto Mode has just launched (`tls: internal error` from its kubelet): the job restarts the port-forward for up to 5 minutes. The job refuses to downgrade Coder | Stack update. The deployment job moves the cluster to the private subnets; nodes launched before keep their public IPs until they're replaced |
| `1.0.5` | Audit logs and the API record the viewer's IP address from CloudFront's `X-Forwarded-For` instead of a VPC address. New `DatabaseHighAvailability` parameter (default `false`) adds an Aurora reader in the other Availability Zone as a failover target | Stack update. coderd restarts with the new settings. Turning on `DatabaseHighAvailability` adds the reader without downtime |
| `1.0.6` | Base workspace egress policy: network policy enforcement on, `coder-ws` pods can reach the internet but not VPC addresses (coderd, the NLB, Aurora, nodes, other workspaces) or instance metadata, and `hostNetwork` pods are rejected in `coder-ws`. The `coder-workspaces` node pool drops `m7a.large` and `m6a.large`, so every workspace node supports EC2 Nitro Sandboxes | Stack update. The policy applies to running workspaces right away; no restart. Existing `large` workspace nodes no longer match the node pool: Auto Mode replaces them, which restarts the workspaces on them (their volumes are kept) |

- **The template is the trust anchor.** `Mappings.Release.Assets` in `coder-ce-cloudformation.yaml` holds the release `Version` and a SHA-256 for each of the other three files. The CodeBuild job downloads them from `<AssetsPrefix>v<Version>/` and checks every hash with `sha256sum --check --strict` before running anything. A missing or changed file fails the deployment, or the stack deletion, and nothing is executed. `coder-ce-deploy.sh` only reads those verified copies and downloads no assets itself.
- **The version is part of the template, not a parameter.** `AssetsPrefix` is only the root (`community-edition/`). A stack update that keeps the previous parameter values still runs the new template's files, and no parameter can pair a template with files from another release.
- **Published releases are immutable.** `sync_ce_assets.sh` uploads with a conditional write (`If-None-Match: *`). It skips a file that is already published and identical, and fails if the contents differ. The bucket policy denies unconditional writes and deletes under `community-edition/v*`. Changing any of the four files therefore means a new version, and so a new template URL in the listing.
- **Coder releases change only `CoderVersion`.** Each Marketplace version launches the current asset release's template with `param_CoderVersion` set, and is titled `Coder vX.Y.Z (CE <asset version>)`. The template's own `CoderVersion` default is frozen at the version that was current when the asset release was made, and only affects direct launches.
- **Updating a stack to a newer asset release** re-runs the deployment job, because `AssetsVersion` is one of the deploy trigger's properties. The `AssetsVersion` stack output and the `coder:assets-version` EKS cluster tag show which release a stack was created with. The deployment job fails, and so the stack update rolls back, when that tag's major version differs from the new release's.
- **Versioning:** bump the major version when existing stacks must be recreated or a stack update is unsafe, the minor version for new parameters or behaviour that is safe on update, and the patch version for fixes.

### Changing an asset

1. Edit the files and bump `Mappings.Release.Assets.Version` in `coder-ce-cloudformation.yaml`.
2. Run `./.github/workflows/aws/ce_assets.sh stamp` to write the new SHA-256s into the template, and commit both.
3. The `lint-aws-eks` workflow runs `ce_assets.sh check`. It fails if a hash doesn't match its file, or if the version is already published with different contents.
4. After merging, run the [`aws-eks-assets-release`](../.github/workflows/aws-eks-assets-release.yaml) workflow on `main`. It:
   1. checks the assets again;
   2. publishes the deployment image for the template's default `CoderVersion`;
   3. uploads the release, template last, and verifies the published copies;
   4. tags the commit `aws-eks/v<version>`;
   5. unless turned off, lists the default `CoderVersion` on AWS Marketplace with the new release.

   Re-running it for a published, identical release only finishes whatever steps are left.

## Release flow

On a stable Coder release, `coder/coder` dispatches `coder-release` to [`machine_images.yaml`](../.github/workflows/machine_images.yaml), which:

1. Builds [`codebuild-image/`](./codebuild-image/) and pushes it to ECR Public as `public.ecr.aws/v1u7c9b4/coder-codebuild:X.Y.Z` with [`publish_ce_image.sh`](../.github/workflows/aws/publish_ce_image.sh). The template's CodeBuild job runs `<DeployImageRepository>:<CoderVersion>`, so every Coder version a stack can launch needs its own tag. Tags are immutable: an existing tag is left alone, and `latest` is never written (other projects consume it).
2. Runs [`submit_ce.sh`](../.github/workflows/aws/submit_ce.sh). It uploads no assets. It checks that:
   - the current asset release is published and byte-identical to `aws-eks/`;
   - the deployment image for the release exists;
   - the new Coder Helm chart renders with the release's Helm values. If it doesn't, publish a new asset release first.

   Then it pushes `ghcr.io/coder/coder:vX.Y.Z` to the Marketplace ECR repository, unless an earlier listing already pushed it, and submits an `AddDeliveryOptions` change set. The launch link is a CloudFormation quick-create URL for `community-edition/v<asset version>/coder-ce-cloudformation.yaml` with `CoderVersion` set. If the listing already has the version title, it does nothing.

Both workflows run with the `publish` environment's OIDC role. That role needs:

- `s3:PutObject` on `arn:aws:s3:::codermktplc-assets/community-edition/v*/coder-ce-*` and `arn:aws:s3:::codermktplc-assets/community-edition/test/*`.
- `aws-marketplace:DescribeEntity` on the CE product, used to skip version titles that already exist, in addition to the existing change set permissions.
- `ecr-public:GetAuthorizationToken` and `sts:GetServiceBearerToken` on `*`.
- `ecr-public:BatchCheckLayerAvailability`, `InitiateLayerUpload`, `UploadLayerPart`, `CompleteLayerUpload`, `PutImage` and `DescribeImages` on the `coder-codebuild` repository in the account that owns the `v1u7c9b4` registry alias. If that is a different account, the role must be able to reach it.

The bucket policy for `codermktplc-assets` needs:

- public `s3:GetObject` on `community-edition/v*/coder-ce-*` and `community-edition/test/*`;
- a `Deny` of `s3:PutObject` on `community-edition/v*` unless `s3:if-none-match` is `*`;
- a `Deny` of `s3:DeleteObject` and `s3:DeleteObjectVersion` on `community-edition/v*`.

**Updating defaults:** `CoderVersion` and `KubernetesVersion` in `coder-ce-cloudformation.yaml` default to the latest stable Coder release and the latest EKS Kubernetes version when an asset release is made. Marketplace launches pass `CoderVersion` explicitly, so the default only affects direct launches, and changing it is an asset change (a new release). Tool versions live in [`codebuild-image/Dockerfile`](./codebuild-image/Dockerfile); changes ship with the next Coder version's image.

## Manual publishing

Run these from the repository root with seller-account credentials, for example in AWS CloudShell in `us-east-1`:

```bash
# Build and push the deployment image for a Coder version (needs docker)
VERSION=2.39.6 ./.github/workflows/aws/publish_ce_image.sh

# Check, preview, then upload the asset release
./.github/workflows/aws/ce_assets.sh check
DRY_RUN=1 ./.github/workflows/aws/sync_ce_assets.sh
./.github/workflows/aws/sync_ce_assets.sh

# Publish a Marketplace version (needs docker and helm)
VERSION=2.39.6 \
PRODUCT_IDENTIFIER=<marketplace-product-id> \
ECR_ACCOUNT=<ecr-account-id> \
ECR_REPO=coder/coder-mktplc-ce \
AWS_DEFAULT_REGION=us-east-1 \
  ./.github/workflows/aws/submit_ce.sh
```

## Testing a change

Stamp the hashes (`ce_assets.sh stamp`), then upload to a test root. Test roots under `community-edition/test/` are overwritten on every upload rather than kept immutable:

```bash
CE_ASSETS_ROOT=community-edition/test/<name>/ ./.github/workflows/aws/sync_ce_assets.sh
```

Then launch <https://console.aws.amazon.com/cloudformation/home?region=us-east-1#/stacks/new?stackName=coder-ce-test&templateURL=https://codermktplc-assets.s3.us-east-1.amazonaws.com/community-edition/test/<name>/v<version>/coder-ce-cloudformation.yaml> with `AssetsPrefix` set to `community-edition/test/<name>/`. The hash check still applies, so a test stack only runs the files its template was stamped with.

Test both stack creation and stack deletion. Also test outside `us-east-1`: the template hard-codes no Availability Zones. Use a new stack: an existing stack can't be updated to the internal NLB.

## Seller account setup (one time)

Deploy the change set notification stack in `us-east-1`:

```bash
aws cloudformation deploy \
  --region us-east-1 \
  --template-file aws-eks/seller/marketplace-notifications.yaml \
  --stack-name marketplace-changeset-notifications \
  --parameter-overrides NotificationEmail=<email>
```
