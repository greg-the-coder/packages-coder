# Coder Community Edition deployment image

Container image for the CodeBuild job in [`coder-ce-cloudformation.yaml`](../coder-ce-cloudformation.yaml), which runs [`coder-ce-deploy.sh`](../coder-ce-deploy.sh) to deploy and tear down Coder on EKS.

The template pins it with the `DeployImageUri` parameter, default `public.ecr.aws/coder/coder-ce-codebuild:1.0.0`. **Publish that tag before syncing a template that references it.** `sync_ce_assets.sh` refuses to upload the template while the image is missing.

## Contents

Base: `public.ecr.aws/amazonlinux/amazonlinux:2023`, pinned by digest.

| Tool | Version | Verification |
| --- | --- | --- |
| AWS CLI v2 | 2.44.0 | PGP signature, key fingerprint `FB5D B77F D5C1 18B8 0511 ADA8 A631 0ACC 4672 475C` ([`awscli-public-key.asc`](./awscli-public-key.asc), from the [AWS CLI install guide](https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html), valid until 2027-07-01) |
| kubectl | 1.37.4 | SHA-256 |
| eksctl | 0.234.0 | SHA-256 |
| Helm | 3.22.2 | SHA-256 |
| git, curl, jq, tar, gzip, unzip | Amazon Linux 2023 packages | dnf |

Versions and checksums are build args at the top of the [`Dockerfile`](./Dockerfile). When you bump a tool, update its checksum from the upstream release and publish a new `ImageVersion`.

## Publishing a version

Run this in the AWS account that owns the `coder` ECR Public registry alias.

1. Zip this directory and upload it to S3:

   ```bash
   cd aws-eks
   zip -r codebuild-image-source.zip codebuild-image/
   aws s3 cp codebuild-image-source.zip s3://YOUR_BUCKET/codebuild-image-source.zip
   ```

2. Deploy or update the pipeline stack. The ECR Public repository and alias are discovered automatically:

   ```bash
   aws cloudformation deploy \
     --region us-east-1 \
     --template-file codebuild-image/codebuild-image-pipeline.yaml \
     --stack-name coder-ce-codebuild-image \
     --parameter-overrides SourceBucket=YOUR_BUCKET ImageVersion=1.0.0 \
     --capabilities CAPABILITY_IAM
   ```

3. Build and push the image:

   ```bash
   aws codebuild start-build --region us-east-1 --project-name coder-ce-codebuild-image-builder
   ```

Tags are immutable: the build fails if `ImageVersion` already exists. To ship a change, bump `ImageVersion`, then update the `DeployImageUri` default in `coder-ce-cloudformation.yaml` to match.
