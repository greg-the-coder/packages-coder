# Coder Community Edition on AWS Marketplace (Amazon EKS)

Assets for the [Coder Community Edition](https://aws.amazon.com/marketplace/pp/prodview-34vmflqoi3zo4) AWS Marketplace container product. Customers launch a CloudFormation stack that creates a VPC, Aurora PostgreSQL Serverless v2, CloudFront and an EKS Auto Mode cluster. A CodeBuild job then installs Coder with Helm and creates the first admin.

Customer documentation: [Install Coder on AWS](https://coder.com/docs/install/server/cloud/aws-marketplace).

## Files

| File | Purpose | Published to S3 |
| --- | --- | --- |
| `coder-ce-cloudformation.yaml` | CloudFormation stack launched from the Marketplace listing | `community-edition/coder-ce-cloudformation.yaml` |
| `coder-ce-deploy.sh` | Deploy and teardown logic run by the stack's CodeBuild job | `community-edition/coder-ce-deploy.sh` |
| `coder-ce-helm-values.yaml` | Helm values for Coder | `community-edition/coder-ce-helm-values.yaml` |
| `coder-ce-storageclass.yaml` | Default gp3 EBS StorageClass (EKS Auto Mode) | `community-edition/coder-ce-storageclass.yaml` |
| `codebuild-image/` | Verified image the CodeBuild job runs in, with the AWS CLI, kubectl, eksctl, Helm, and the matching Coder CLI and Terraform. Also usable for custom Coder deployment automation ([README](./codebuild-image/README.md)) | No, published to ECR Public |
| `seller/marketplace-notifications.yaml` | One-time stack in the seller account: emails on Marketplace change set success, failure or cancellation | No |

All S3 objects live in `s3://codermktplc-assets/`.

### Legacy objects

Marketplace versions published before these files existed launch `community-edition/eks-cluster.yaml`, which downloads `community-edition/coder-core-values-v2.yaml` and `community-edition/storageclass.yaml`. Those objects are frozen. Nothing in this repository writes to them, so existing versions keep deploying as they did when published.

## What the stack does

1. **CloudFormation** creates the VPC, Aurora (IAM authentication enabled, RDS-managed master password), CloudFront, a KMS key, the admin password secret, three IAM roles, and the CodeBuild job.
2. **`coder-ce-deploy.sh deploy`** (CodeBuild) runs these steps:
   1. Creates the EKS Auto Mode cluster with eksctl.
   2. Creates the `coder` and `coder-ws` namespaces and the `coder-ws` service account, applies the `coder-ws` admission policies, creates the two Coder node pools, and links both pod roles with EKS Pod Identity.
   3. Creates the passwordless `coder_iam` database role from an in-cluster Job.
   4. Installs Coder with Helm.
   5. Restricts the NLB to CloudFront's origin-facing IP ranges.
   6. Creates the first admin over a port-forward, before the deployment is reachable.
   7. Configures the Coder Agents providers and models that `EnableBedrockAnthropic` and `EnableBedrockOpenAI` turn on.
   8. Creates a CloudFront VPC origin for the NLB and points CloudFront at it.
   9. Checks `/api/v2/buildinfo` through CloudFront.
   10. Signals the stack. Any failure signals the stack immediately.
3. **Stack deletion** runs `coder-ce-deploy.sh teardown` before the network is deleted:
   1. Points CloudFront back at its placeholder origin.
   2. Uninstalls Coder and deletes the load balancer, both namespaces and their volumes, and the Coder node pools.
   3. Deletes the EKS cluster, the CloudFront VPC origin and leftover security groups.
   4. Answers CloudFormation's Delete request.

   Aurora is kept as a final snapshot. The CloudFront log bucket is retained, and its logs expire after 90 days.

### Network

- The Coder NLB is internal. It sits in the two private subnets and has no public IP addresses. CloudFront reaches it through a [CloudFront VPC origin](https://docs.aws.amazon.com/AmazonCloudFront/latest/DeveloperGuide/private-content-vpc-origins.html) named `<cluster>-<region>`, so the NLB can't be reached directly from the internet.
- The NLB's security group allows only the `com.amazonaws.global.cloudfront.origin-facing` ranges, which is the rule CloudFront documents for VPC origins. The deployment job copies the ranges into `loadBalancerSourceRanges`, so a re-run picks up changes to the list.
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

### Node pools

The deployment job creates two EKS Auto Mode node pools on the built-in `default` NodeClass. Both are on-demand AMD-based M-family instances (no burstable T-family), and both are tainted, so other pods stay on Auto Mode's built-in `general-purpose` pool:

| Node pool | Runs | Instance types | Taint |
| --- | --- | --- | --- |
| `coder-control-plane` | coderd (Helm `nodeSelector` and `tolerations`) | `m7a.xlarge`, `m6a.xlarge` (4 vCPU, 16 GiB) | `coder.com/node-pool=coder-control-plane:NoSchedule` |
| `coder-workspaces` | Workspace pods in `coder-ws` (`coder-ws-node-pool` policy) | `m7a` and `m6a`, `large` to `4xlarge` (2 to 16 vCPU, 8 to 64 GiB) | `coder.com/node-pool=coder-workspaces:NoSchedule` |

- The previous template used `t3.large` (2 vCPU, 8 GiB). `m7a.large` and `m6a.large` are the non-burstable AMD equivalents. coderd requests 2 vCPU and 4 GiB, which doesn't fit on a `large` node after system reservations, so the control plane pool uses `xlarge`.
- Auto Mode launches the cheapest listed type that fits the pending pods and is offered in the Region. That is usually `m6a`, which costs less than `m7a`. To use only `m7a`, edit the node pool's `node.kubernetes.io/instance-type` requirement.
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
| `CoderDeployRole` | CodeBuild job | eksctl's [documented minimum](https://eksctl.io/usage/minimum-iam-policies/), scoped to `eksctl-<cluster>-*` stacks and roles and this cluster, plus this stack's secrets, KMS key, CloudFront distribution, CloudFront VPC origins tagged `coder:stack=<stack name>`, `/coder-ce/<cluster>/*` SSM parameters, and passing the two pod roles |
| `CoderServerRole` | coderd pod (EKS Pod Identity, `coder/coder` service account only) | `rds-db:connect` as `coder_iam` on this Aurora cluster. When enabled, invoking the Coder Agents models above on Bedrock and subscribing to their Marketplace products |
| `CoderWorkspaceRole` | Workspace pods (EKS Pod Identity, `coder-ws/coder-ws` service account only) | None. Attach policies to the `CoderWorkspaceRoleArn` output to give workspaces AWS access |
| `CoderDeployTriggerRole` | Trigger Lambda | Start, stop and list builds of this CodeBuild project |
| `AvailabilityZoneSelectorRole` | Availability Zone selector Lambda | `ec2:DescribeAvailabilityZones` |

### Operating a stack

- **Admin login**: the `CoderAdminUsername` output, with the password in the `CoderAdminPasswordSecretArn` secret.
- **Re-run a failed deployment**: start the `<cluster>-deploy` CodeBuild project again. Every step is idempotent.
- **Upgrade Coder**: update the stack with a new `CoderVersion`. This re-runs the deployment job. The Kubernetes version is not upgraded automatically.
- **kubectl access**: set `ClusterAdminPrincipalArn` to your IAM role or user.

## Release flow

On a stable Coder release, `coder/coder` dispatches `coder-release` to [`machine_images.yaml`](../.github/workflows/machine_images.yaml), which:

1. Builds [`codebuild-image/`](./codebuild-image/) and pushes it to ECR Public as `public.ecr.aws/v1u7c9b4/coder-codebuild:X.Y.Z` with [`publish_ce_image.sh`](../.github/workflows/aws/publish_ce_image.sh). The template's CodeBuild job runs `<DeployImageRepository>:<CoderVersion>`, so every Coder version a stack can launch needs its own tag. Tags are immutable: an existing tag is left alone, and `latest` is never written (other projects consume it).
2. Uploads the four files above to S3 with [`sync_ce_assets.sh`](../.github/workflows/aws/sync_ce_assets.sh). The template is uploaded last, and only if the image for its default `CoderVersion` exists.
3. Runs [`submit_ce.sh`](../.github/workflows/aws/submit_ce.sh). It checks that the template is publicly readable and that the deployment image for the release exists, pushes `ghcr.io/coder/coder:vX.Y.Z` to the Marketplace ECR repository, and submits an `AddDeliveryOptions` change set. The new version's launch link is a CloudFormation quick-create URL for `coder-ce-cloudformation.yaml` with `CoderVersion` set.

All three steps run with the `publish` environment's OIDC role. That role needs:

- `s3:PutObject` on `arn:aws:s3:::codermktplc-assets/community-edition/coder-ce-*`.
- `ecr-public:GetAuthorizationToken` and `sts:GetServiceBearerToken` on `*`.
- `ecr-public:BatchCheckLayerAvailability`, `InitiateLayerUpload`, `UploadLayerPart`, `CompleteLayerUpload`, `PutImage` and `DescribeImages` on the `coder-codebuild` repository in the account that owns the `v1u7c9b4` registry alias. If that is a different account, the role must be able to reach it.

**Updating defaults:** `CoderVersion` and `KubernetesVersion` in `coder-ce-cloudformation.yaml` default to the latest stable Coder release and the latest EKS Kubernetes version. Marketplace launches pass `CoderVersion` explicitly, so the default only affects direct launches. Before changing the default, publish the deployment image for that version. Tool versions live in [`codebuild-image/Dockerfile`](./codebuild-image/Dockerfile); changes ship with the next Coder version's image.

## Manual publishing

Run these from the repository root with seller-account credentials, for example in AWS CloudShell in `us-east-1`:

```bash
# Build and push the deployment image for a Coder version (needs docker)
VERSION=2.39.6 ./.github/workflows/aws/publish_ce_image.sh

# Preview, then upload the assets
DRY_RUN=1 ./.github/workflows/aws/sync_ce_assets.sh
./.github/workflows/aws/sync_ce_assets.sh

# Publish a Marketplace version
VERSION=2.39.6 \
PRODUCT_IDENTIFIER=<marketplace-product-id> \
ECR_ACCOUNT=<ecr-account-id> \
ECR_REPO=coder/coder-mktplc-ce \
AWS_DEFAULT_REGION=us-east-1 \
  ./.github/workflows/aws/submit_ce.sh
```

## Testing a change

Upload to a test prefix and launch the template from there:

```bash
CE_ASSETS_PREFIX=community-edition/test/ ./.github/workflows/aws/sync_ce_assets.sh
```

Then launch <https://console.aws.amazon.com/cloudformation/home?region=us-east-1#/stacks/new?stackName=coder-ce-test&templateURL=https://codermktplc-assets.s3.us-east-1.amazonaws.com/community-edition/test/coder-ce-cloudformation.yaml> with `AssetsPrefix` set to `community-edition/test/`.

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
