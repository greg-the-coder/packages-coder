# Coder Community Edition on AWS Marketplace (Amazon EKS)

Assets for the [Coder Community Edition](https://aws.amazon.com/marketplace/pp/prodview-34vmflqoi3zo4) AWS Marketplace container product. Customers launch a CloudFormation stack that creates a VPC, Aurora PostgreSQL, CloudFront and an EKS Auto Mode cluster, then installs Coder with Helm from a CodeBuild job.

Customer documentation: [Install Coder on AWS](https://coder.com/docs/install/server/cloud/aws-marketplace).

## Files

| File | Purpose | Published to S3 |
| --- | --- | --- |
| `coder-ce-cloudformation.yaml` | CloudFormation stack launched from the Marketplace listing | `s3://codermktplc-assets/community-edition/coder-ce-cloudformation.yaml` |
| `coder-ce-helm-values.yaml` | Helm values the stack downloads at deploy time | `s3://codermktplc-assets/community-edition/coder-ce-helm-values.yaml` |
| `coder-ce-storageclass.yaml` | Default gp3 EBS StorageClass the stack applies | `s3://codermktplc-assets/community-edition/coder-ce-storageclass.yaml` |
| `seller/marketplace-notifications.yaml` | One-time stack in the seller account: emails on Marketplace change set success, failure or cancellation | No |
| `codebuild-image/` | Optional pipeline that builds a pre-baked CodeBuild image (see its [README](./codebuild-image/README.md)). Not used by the stack yet | No |

### Legacy objects

Marketplace versions published before these files existed launch `community-edition/eks-cluster.yaml`, which downloads `community-edition/coder-core-values-v2.yaml` and `community-edition/storageclass.yaml`. Those objects are frozen. Nothing in this repository writes to them, so existing versions keep deploying as they did when published.

## Release flow

On a stable Coder release, `coder/coder` dispatches `coder-release` to [`machine_images.yaml`](../.github/workflows/machine_images.yaml), which:

1. Uploads the three files above to S3 with [`sync_ce_assets.sh`](../.github/workflows/aws/sync_ce_assets.sh).
2. Runs [`submit_ce.sh`](../.github/workflows/aws/submit_ce.sh). It checks that the template is publicly readable, pushes `ghcr.io/coder/coder:vX.Y.Z` to the Marketplace ECR repository, and submits an `AddDeliveryOptions` change set. The new version's launch link is a CloudFormation quick-create URL for `coder-ce-cloudformation.yaml` with `CoderVersion` set.

Both steps run with the `publish` environment's OIDC role. That role needs `s3:PutObject` on `arn:aws:s3:::codermktplc-assets/community-edition/coder-ce-*`.

## Manual publishing

Run these from the repository root with seller-account credentials, for example in AWS CloudShell in `us-east-1`:

```bash
# Preview, then upload the assets
DRY_RUN=1 ./.github/workflows/aws/sync_ce_assets.sh
./.github/workflows/aws/sync_ce_assets.sh

# Publish a Marketplace version
VERSION=2.31.0 \
PRODUCT_IDENTIFIER=<marketplace-product-id> \
ECR_ACCOUNT=<ecr-account-id> \
ECR_REPO=coder/coder-mktplc-ce \
AWS_DEFAULT_REGION=us-east-1 \
  ./.github/workflows/aws/submit_ce.sh
```

## Testing a template change

Launch the template directly:

- Console: <https://console.aws.amazon.com/cloudformation/home?region=us-east-1#/stacks/new?stackName=coder-community-edition&templateURL=https://codermktplc-assets.s3.us-east-1.amazonaws.com/community-edition/coder-ce-cloudformation.yaml>
- Quick create with a version: <https://console.aws.amazon.com/cloudformation/home?region=us-east-1#/stacks/quickcreate?stackName=coder-community-edition&templateURL=https://codermktplc-assets.s3.us-east-1.amazonaws.com/community-edition/coder-ce-cloudformation.yaml&param_CoderVersion=2.31.0>

To test unpublished changes, upload to a different prefix and point the stack at it:

```bash
CE_ASSETS_PREFIX=community-edition/test/ ./.github/workflows/aws/sync_ce_assets.sh
```

Then launch `community-edition/test/coder-ce-cloudformation.yaml` with the `CoderMktplcS3Prefix` parameter set to `community-edition/test/`.

## Seller account setup (one time)

Deploy the change set notification stack in `us-east-1`:

```bash
aws cloudformation deploy \
  --region us-east-1 \
  --template-file aws-eks/seller/marketplace-notifications.yaml \
  --stack-name marketplace-changeset-notifications \
  --parameter-overrides NotificationEmail=<email>
```
