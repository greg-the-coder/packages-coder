# Coder deployment image (`coder-codebuild`)

Container image for the CodeBuild job in [`coder-ce-cloudformation.yaml`](../coder-ce-cloudformation.yaml), which runs [`coder-ce-deploy.sh`](../coder-ce-deploy.sh) to deploy and tear down Coder on EKS. It is also a general-purpose image for customers and partners who write their own Coder deployment automation, for example in CodeBuild, CodePipeline or another CI system.

Each tag is built for one Coder version and contains that version's Coder CLI and the Terraform version it uses:

```text
public.ecr.aws/v1u7c9b4/coder-codebuild:2.39.6
```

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
| Coder CLI | The image tag, for example 2.39.6 | Release checksum file signed with the current Coder release key, fingerprint `0F68 5EFE 0AE5 A818 2A47 3DD8 6E3A 8E56 1370 7520` ([`coder-release-key.asc`](./coder-release-key.asc), from [`coder/coder` `release.key`](https://github.com/coder/coder/blob/main/release.key); see [Verify Coder releases](https://coder.com/docs/admin/security/verify-releases)) |
| Terraform | The `TerraformVersion` that Coder version installs for its provisioners (`provisioner/terraform/install.go`; 1.17.2 for Coder 2.39.6) | HashiCorp's `SHA256SUMS`, signed with key fingerprint `C874 011F 0AB4 0511 0D02 1055 3436 5D94 72D7 468F` ([`hashicorp-public-key.asc`](./hashicorp-public-key.asc), from <https://www.hashicorp.com/.well-known/pgp-key.txt>) |
| git, curl, jq, tar, gzip, unzip | Amazon Linux 2023 packages | dnf |

Versions and checksums are build args at the top of the [`Dockerfile`](./Dockerfile). The Coder CLI and Terraform versions follow the required `CODER_VERSION` build arg. A signature counts only if gpg reports `VALIDSIG` for the expected primary key fingerprint, so a signature from the Coder key revoked on 2026-12-14 fails the build. Coder releases without a `checksums.txt.v2.asc` file can't be built.

When you bump a tool, update its checksum from the upstream release. The change ships in the image for the next Coder version; existing tags are not rebuilt.

## Using the image in your own automation

Pick the tag that matches the Coder version you deploy, so `coder` and `terraform` match the server. In CodeBuild, set the project's environment image to the tag:

```yaml
Environment:
  Type: LINUX_CONTAINER
  ComputeType: BUILD_GENERAL1_SMALL
  Image: public.ecr.aws/v1u7c9b4/coder-codebuild:2.39.6
```

Anywhere else, run it as a regular container:

```bash
docker run --rm public.ecr.aws/v1u7c9b4/coder-codebuild:2.39.6 bash -c 'coder version && terraform version'
```

The image is `linux/amd64` only.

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
