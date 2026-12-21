# Releasing the AWS Marketplace CE assets

How the `aws-eks/` assets are versioned, published to S3 and listed on AWS Marketplace. For what the stack does, see the [README](./README.md).

## Asset releases

`coder-ce-cloudformation.yaml`, `coder-ce-deploy.sh`, `coder-ce-helm-values.yaml` and `coder-ce-storageclass.yaml` are versioned together as an **asset release**, separately from Coder releases. Each release is published to `s3://codermktplc-assets/community-edition/v<version>/`. The release history is in the [README](./README.md#asset-releases).

- **The template is the trust anchor.** `Mappings.Release.Assets` in the template holds the release `Version` and a SHA-256 for each of the other three files. The CodeBuild job downloads them from `<AssetsPrefix>v<Version>/` and checks every hash with `sha256sum --check --strict` before running anything, on deploy and on teardown. `coder-ce-deploy.sh` reads only those verified copies.
- **The version is part of the template, not a parameter.** `AssetsPrefix` is only the root (`community-edition/`), so no parameter can pair a template with another release's files. A stack update to a newer template re-runs the deployment job, because `AssetsVersion` is one of the deploy trigger's properties.
- **Published releases are immutable.** `sync_ce_assets.sh` uploads with `If-None-Match: *`: it skips identical files and fails if the contents differ. The bucket policy denies unconditional writes and deletes under `community-edition/v*`. Any change to the four files needs a new version, and so a new template URL in the listing.
- **Coder releases change only `CoderVersion`.** Each Marketplace version launches the current asset release's template with `param_CoderVersion` set, titled `Coder vX.Y.Z (CE <asset version>)`. The template's own `CoderVersion` default only affects direct launches.
- **Versioning:** bump the patch version for each release. The `coder:assets-version` EKS cluster tag records the release a stack was created with, and the deployment job refuses to update a stack across major versions, so bump the major version only when existing stacks must be recreated.
- **Legacy objects:** Marketplace versions published before these files existed launch `community-edition/eks-cluster.yaml`, which downloads `coder-core-values-v2.yaml` and `storageclass.yaml` from the same prefix. Those objects are frozen; nothing here writes to them.

## Changing an asset

1. Edit the files, bump `Mappings.Release.Assets.Version` and add a row to the README's release table.
2. Run `./.github/workflows/aws/ce_assets.sh stamp` to write the new SHA-256s into the template, and commit.
3. The `lint-aws-eks` workflow runs `ce_assets.sh check`, which fails if a hash doesn't match or the version is already published with different contents.
4. After merging, run the [`aws-eks-assets-release`](../.github/workflows/aws-eks-assets-release.yaml) workflow on `main`. It checks the assets again, publishes the deployment image for the template's default `CoderVersion`, uploads the release (template last) and verifies it, tags the commit `aws-eks/v<version>`, and, unless turned off, lists the default `CoderVersion` on Marketplace with the new release. Re-running it for a published release finishes any steps left.

`CoderVersion` and `KubernetesVersion` default to the latest stable Coder release and EKS Kubernetes version at the time of the asset release. Tool versions live in [`codebuild-image/Dockerfile`](./codebuild-image/Dockerfile) and ship with the next Coder version's image.

## Release flow

On a stable Coder release, `coder/coder` dispatches `coder-release` to [`machine_images.yaml`](../.github/workflows/machine_images.yaml), which:

1. Builds [`codebuild-image/`](./codebuild-image/) and pushes `public.ecr.aws/v1u7c9b4/coder-codebuild:X.Y.Z` with [`publish_ce_image.sh`](../.github/workflows/aws/publish_ce_image.sh). The stack's CodeBuild job runs `<DeployImageRepository>:<CoderVersion>`, so every Coder version needs its own tag. Tags are immutable, and `latest` is never written (other projects consume it).
2. Runs [`submit_ce.sh`](../.github/workflows/aws/submit_ce.sh), which uploads no assets. It checks that the current asset release is published and identical to `aws-eks/`, that the deployment image exists, and that the new Coder Helm chart renders with the release's values (if not, publish a new asset release first). It then pushes `ghcr.io/coder/coder:vX.Y.Z` to the Marketplace ECR repository and submits an `AddDeliveryOptions` change set whose launch link is a CloudFormation quick-create URL with `CoderVersion` set. If the listing already has the version title, it does nothing.

### Permissions

The `publish` environment's OIDC role, used by both workflows, needs:

- `s3:PutObject` on `arn:aws:s3:::codermktplc-assets/community-edition/v*/coder-ce-*` and `.../community-edition/test/*`;
- `aws-marketplace:DescribeEntity` on the CE product, in addition to the change set permissions;
- `ecr-public:GetAuthorizationToken` and `sts:GetServiceBearerToken` on `*`;
- `ecr-public:BatchCheckLayerAvailability`, `InitiateLayerUpload`, `UploadLayerPart`, `CompleteLayerUpload`, `PutImage` and `DescribeImages` on the `coder-codebuild` repository of the `v1u7c9b4` registry alias's account.

The `codermktplc-assets` bucket policy needs public `s3:GetObject` on `community-edition/v*/coder-ce-*` and `community-edition/test/*`, a `Deny` of `s3:PutObject` on `community-edition/v*` unless `s3:if-none-match` is `*`, and a `Deny` of `s3:DeleteObject` and `s3:DeleteObjectVersion` on `community-edition/v*`.

## Manual publishing

From the repository root with seller-account credentials, for example in AWS CloudShell in `us-east-1`:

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

Stamp the hashes (`ce_assets.sh stamp`), then upload to a test root. Test roots under `community-edition/test/` are overwritten on every upload:

```bash
CE_ASSETS_ROOT=community-edition/test/<name>/ ./.github/workflows/aws/sync_ce_assets.sh
```

Launch <https://console.aws.amazon.com/cloudformation/home?region=us-east-1#/stacks/new?stackName=coder-ce-test&templateURL=https://codermktplc-assets.s3.us-east-1.amazonaws.com/community-edition/test/<name>/v<version>/coder-ce-cloudformation.yaml> with `AssetsPrefix` set to `community-edition/test/<name>/`. The hash check still applies. Test stack creation, a stack update from the previous release, and stack deletion, including outside `us-east-1`.

## Seller account setup (one time)

Deploy the change set notification stack in `us-east-1`:

```bash
aws cloudformation deploy \
  --region us-east-1 \
  --template-file aws-eks/seller/marketplace-notifications.yaml \
  --stack-name marketplace-changeset-notifications \
  --parameter-overrides NotificationEmail=<email>
```
