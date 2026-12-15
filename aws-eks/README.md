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
| `codebuild-image/` | Pinned, checksum-verified image the CodeBuild job runs in ([README](./codebuild-image/README.md)) | No, published to ECR Public |
| `seller/marketplace-notifications.yaml` | One-time stack in the seller account: emails on Marketplace change set success, failure or cancellation | No |

All S3 objects live in `s3://codermktplc-assets/`.

### Legacy objects

Marketplace versions published before these files existed launch `community-edition/eks-cluster.yaml`, which downloads `community-edition/coder-core-values-v2.yaml` and `community-edition/storageclass.yaml`. Those objects are frozen. Nothing in this repository writes to them, so existing versions keep deploying as they did when published.

## What the stack does

1. **CloudFormation** creates the VPC, Aurora (IAM authentication enabled, RDS-managed master password), CloudFront, a KMS key, the admin password secret, two IAM roles, and the CodeBuild job.
2. **`coder-ce-deploy.sh deploy`** (CodeBuild) runs these steps:
   1. Creates the EKS Auto Mode cluster with eksctl.
   2. Creates the passwordless `coder_iam` database role from an in-cluster Job.
   3. Installs Coder with Helm.
   4. Restricts the NLB to CloudFront's origin-facing IP ranges.
   5. Creates the first admin over a port-forward, before the deployment is reachable.
   6. Points CloudFront at the NLB.
   7. Checks `/api/v2/buildinfo` through CloudFront.
   8. Signals the stack. Any failure signals the stack immediately.
3. **Stack deletion** runs `coder-ce-deploy.sh teardown` before the network is deleted:
   1. Uninstalls Coder and deletes the load balancer and volumes.
   2. Deletes the EKS cluster and leftover security groups.
   3. Answers CloudFormation's Delete request.

   Aurora is kept as a final snapshot. The CloudFront log bucket is retained, and its logs expire after 90 days.

### IAM

| Role | Used by | Permissions |
| --- | --- | --- |
| `CoderDeployRole` | CodeBuild job | eksctl's [documented minimum](https://eksctl.io/usage/minimum-iam-policies/), scoped to `eksctl-<cluster>-*` stacks and roles and this cluster, plus this stack's secrets, KMS key, CloudFront distribution and `/coder-ce/<cluster>/*` SSM parameters |
| `CoderServerRole` | coderd pod (EKS Pod Identity, `coder/coder` service account only) | `rds-db:connect` as `coder_iam` on this Aurora cluster |
| `CoderDeployTriggerRole` | Trigger Lambda | Start, stop and list builds of this CodeBuild project |

### Operating a stack

- **Admin login**: the `CoderAdminUsername` output, with the password in the `CoderAdminPasswordSecretArn` secret.
- **Re-run a failed deployment**: start the `<cluster>-deploy` CodeBuild project again. Every step is idempotent.
- **Upgrade Coder**: update the stack with a new `CoderVersion`. This re-runs the deployment job. The Kubernetes version is not upgraded automatically.
- **kubectl access**: set `ClusterAdminPrincipalArn` to your IAM role or user.

## Release flow

On a stable Coder release, `coder/coder` dispatches `coder-release` to [`machine_images.yaml`](../.github/workflows/machine_images.yaml), which:

1. Uploads the four files above to S3 with [`sync_ce_assets.sh`](../.github/workflows/aws/sync_ce_assets.sh). The template is uploaded last, and only if the deployment image it pins (`DeployImageUri`) exists in ECR Public.
2. Runs [`submit_ce.sh`](../.github/workflows/aws/submit_ce.sh). It checks that the template is publicly readable, pushes `ghcr.io/coder/coder:vX.Y.Z` to the Marketplace ECR repository, and submits an `AddDeliveryOptions` change set. The new version's launch link is a CloudFormation quick-create URL for `coder-ce-cloudformation.yaml` with `CoderVersion` set.

Both steps run with the `publish` environment's OIDC role. That role needs `s3:PutObject` on `arn:aws:s3:::codermktplc-assets/community-edition/coder-ce-*`.

**Updating defaults:** `CoderVersion` and `KubernetesVersion` in `coder-ce-cloudformation.yaml` default to the latest stable Coder release and the latest EKS Kubernetes version. Marketplace launches pass `CoderVersion` explicitly, so the default only affects direct launches. Tool versions live in [`codebuild-image/Dockerfile`](./codebuild-image/Dockerfile).

## Manual publishing

Run these from the repository root with seller-account credentials, for example in AWS CloudShell in `us-east-1`:

```bash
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

Test both stack creation and stack deletion. Also test outside `us-east-1`: the template hard-codes no Availability Zones.

## Seller account setup (one time)

Deploy the change set notification stack in `us-east-1`:

```bash
aws cloudformation deploy \
  --region us-east-1 \
  --template-file aws-eks/seller/marketplace-notifications.yaml \
  --stack-name marketplace-changeset-notifications \
  --parameter-overrides NotificationEmail=<email>
```
