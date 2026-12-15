# Coder Community Edition deployment image

Container image for the CodeBuild job in [`coder-ce-cloudformation.yaml`](../coder-ce-cloudformation.yaml), which runs [`coder-ce-deploy.sh`](../coder-ce-deploy.sh) to deploy and tear down Coder on EKS.

The template runs `<DeployImageRepository>:<CoderVersion>`, by default `public.ecr.aws/v1u7c9b4/coder-codebuild:<CoderVersion>`. Each Coder version has its own tag. Tags are immutable, and nothing here writes `latest`, which other projects consume.

`sync_ce_assets.sh` refuses to upload the template until the tag for its default `CoderVersion` exists, and `submit_ce.sh` refuses to publish a Marketplace version until that version's tag exists.

## Contents

Base: `public.ecr.aws/amazonlinux/amazonlinux:2023`, pinned by digest.

| Tool | Version | Verification |
| --- | --- | --- |
| AWS CLI v2 | 2.44.0 | PGP signature, key fingerprint `FB5D B77F D5C1 18B8 0511 ADA8 A631 0ACC 4672 475C` ([`awscli-public-key.asc`](./awscli-public-key.asc), from the [AWS CLI install guide](https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html), valid until 2027-07-01) |
| kubectl | 1.37.4 | SHA-256 |
| eksctl | 0.234.0 | SHA-256 |
| Helm | 3.22.2 | SHA-256 |
| git, curl, jq, tar, gzip, unzip | Amazon Linux 2023 packages | dnf |

Versions and checksums are build args at the top of the [`Dockerfile`](./Dockerfile). When you bump a tool, update its checksum from the upstream release. The change ships in the image for the next Coder version; existing tags are not rebuilt.

## Publishing a version

The release workflow runs [`publish_ce_image.sh`](../../.github/workflows/aws/publish_ce_image.sh) for every stable Coder release. To publish manually, with docker and credentials for the account that owns the `v1u7c9b4` ECR Public alias:

```bash
VERSION=2.39.6 ./.github/workflows/aws/publish_ce_image.sh
```

The script does nothing if the tag already exists.

### Building in CodeBuild instead

[`codebuild-image-pipeline.yaml`](./codebuild-image-pipeline.yaml) builds the same image in CodeBuild. It reuses the `coder-codebuild` repository if it exists and keeps it when the stack is deleted.

1. Zip this directory and upload it to S3:

   ```bash
   cd aws-eks
   zip -r codebuild-image-source.zip codebuild-image/
   aws s3 cp codebuild-image-source.zip s3://YOUR_BUCKET/codebuild-image-source.zip
   ```

2. Deploy or update the pipeline stack with the Coder version to tag:

   ```bash
   aws cloudformation deploy \
     --region us-east-1 \
     --template-file codebuild-image/codebuild-image-pipeline.yaml \
     --stack-name coder-ce-codebuild-image \
     --parameter-overrides SourceBucket=YOUR_BUCKET ImageVersion=2.39.6 \
     --capabilities CAPABILITY_IAM
   ```

3. Build and push the image:

   ```bash
   aws codebuild start-build --region us-east-1 --project-name coder-ce-codebuild-image-builder
   ```

The build fails if the tag already exists.
