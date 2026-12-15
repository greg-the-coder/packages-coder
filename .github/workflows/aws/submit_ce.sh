#!/bin/bash
# ---------------------------------------------------------------------------
# Publish a new version of the Coder Community Edition container product
# to AWS Marketplace using the Catalog API (StartChangeSet).
#
# Pushes ghcr.io/coder/coder:v<VERSION> to the Marketplace ECR repository,
# then adds a delivery option that launches aws-eks/coder-ce-cloudformation.yaml
# from S3 (uploaded by sync_ce_assets.sh).
#
# Environment:
#   VERSION             Coder version, with or without a leading "v" (required)
#   PRODUCT_IDENTIFIER  Marketplace container product ID (required)
#   ECR_ACCOUNT         Account ID of the Marketplace ECR registry (required)
#   ECR_REPO            Marketplace ECR repository name (required)
#   AWS_DEFAULT_REGION  Region for ECR and the Catalog API (default: us-east-1)
#   CFN_TEMPLATE_URL    CloudFormation template URL (default: the S3 URL below)
#   DELIVERY_TITLE      Delivery option title (default: derived from VERSION)
#   CE_IMAGE_REPOSITORY ECR Public repository of the deployment image
#                       (default: see ce_common.sh)
# ---------------------------------------------------------------------------
set -euo pipefail

# shellcheck source=SCRIPTDIR/ce_common.sh
source "$(dirname "${BASH_SOURCE[0]}")/ce_common.sh"

VERSION="${VERSION:-}"
PRODUCT_IDENTIFIER="${PRODUCT_IDENTIFIER:-}"

if [ -z "$VERSION" ]; then
  echo "\$VERSION not specified."
  exit 1
fi

SAFE_VERSION="${VERSION/v/""}"

if [ -z "$PRODUCT_IDENTIFIER" ]; then
  echo "\$PRODUCT_IDENTIFIER not specified."
  exit 1
fi

CODER_VERSION="${SAFE_VERSION}"
PRODUCT_ID="${PRODUCT_IDENTIFIER}"
DELIVERY_TITLE="${DELIVERY_TITLE:-Coder v${CODER_VERSION} - EKS Container Deployment}"

# --- Configuration ---
ECR_REGION="${AWS_DEFAULT_REGION:-us-east-1}"
ECR_HOST="${ECR_ACCOUNT}.dkr.ecr.${ECR_REGION}.amazonaws.com"
IMAGE_TAG="v${CODER_VERSION}"
IMAGE_URI="${ECR_HOST}/${ECR_REPO}:${IMAGE_TAG}"
CFN_TEMPLATE_URL="${CFN_TEMPLATE_URL:-https://codermktplc-assets.s3.us-east-1.amazonaws.com/community-edition/coder-ce-cloudformation.yaml}"
QUICKCREATE_URL="https://console.aws.amazon.com/cloudformation/home?region=us-east-1#/stacks/quickcreate?stackName=coder-community-edition&templateURL=${CFN_TEMPLATE_URL}&param_CoderVersion=${CODER_VERSION}"

echo "=== Marketplace Version Publisher ==="
echo "Coder Version:  ${CODER_VERSION}"
echo "Product ID:     ${PRODUCT_ID}"
echo "Image URI:      ${IMAGE_URI}"
echo "Template URL:   ${CFN_TEMPLATE_URL}"
echo ""

# --- Make sure the launch template is reachable before publishing a link to it ---
if ! curl -fsSI "${CFN_TEMPLATE_URL}" > /dev/null; then
  echo "ERROR: CloudFormation template ${CFN_TEMPLATE_URL} is not publicly readable. Run sync_ce_assets.sh first."
  exit 1
fi

# --- The template's CodeBuild project runs <repository>:<CoderVersion> ---
DEPLOY_IMAGE="${CE_IMAGE_REPOSITORY:-${CE_IMAGE_REPOSITORY_DEFAULT}}:${CODER_VERSION}"
if ! public_image_exists "${DEPLOY_IMAGE}"; then
  echo "ERROR: deployment image ${DEPLOY_IMAGE} was not found. Run publish_ce_image.sh first."
  exit 1
fi

# --- Skip if already published ---
if aws ecr describe-images \
    --registry-id "${ECR_ACCOUNT}" \
    --repository-name "${ECR_REPO}" \
    --image-ids imageTag="${IMAGE_TAG}" \
    --region "${ECR_REGION}" \
    --output text > /dev/null 2>&1; then
  echo "Image ${IMAGE_TAG} already exists in ECR; assuming this version was already published. Skipping."
  exit 0
fi

# --- Step 1: Pull and push image to ECR ---
echo ">>> Pulling and pushing image to ECR..."
# Pull the docker image from the GitHub Container Registry
docker pull "ghcr.io/coder/coder:v${CODER_VERSION}"
# Tag and then Push the docker image to the registry
docker tag "ghcr.io/coder/coder:v${CODER_VERSION}" "${IMAGE_URI}"
aws ecr get-login-password --region "${ECR_REGION}" | docker login --username AWS --password-stdin "${ECR_HOST}"
docker push "${IMAGE_URI}"

# --- Step 2: Verify the image exists in ECR ---
echo ">>> Verifying image exists in ECR..."
if ! aws ecr describe-images \
    --registry-id "${ECR_ACCOUNT}" \
    --repository-name "${ECR_REPO}" \
    --image-ids imageTag="${IMAGE_TAG}" \
    --region "${ECR_REGION}" \
    --query 'imageDetails[0].imageTags' \
    --output text > /dev/null 2>&1; then
  echo "ERROR: Image ${IMAGE_URI} not found in ECR after push."
  exit 1
fi
echo "Image verified."

# --- Step 2: Build the changeset JSON ---
CHANGESET_FILE=$(mktemp /tmp/changeset-XXXXXX.json)

cat > "${CHANGESET_FILE}" <<EOF
{
  "Catalog": "AWSMarketplace",
  "ChangeSet": [
    {
      "ChangeType": "AddDeliveryOptions",
      "Entity": {
        "Identifier": "${PRODUCT_ID}",
        "Type": "ContainerProduct@1.0"
      },
      "DetailsDocument": {
        "Version": {
          "VersionTitle": "Coder v${CODER_VERSION}",
          "ReleaseNotes": "Coder v${CODER_VERSION} - See https://github.com/coder/coder/releases/tag/v${CODER_VERSION} for full release notes."
        },
        "DeliveryOptions": [
          {
            "DeliveryOptionTitle": "${DELIVERY_TITLE}",
            "Details": {
              "EcrDeliveryOptionDetails": {
                "ContainerImages": [
                  "${IMAGE_URI}"
                ],
                "DeploymentResources": [
                  {
                    "Name": "CloudFormation Template",
                    "Url": "${QUICKCREATE_URL}"
                  }
                ],
                "CompatibleServices": [
                  "EKS"
                ],
                "Description": "Deploy Coder v${CODER_VERSION} on Amazon EKS using the provided CloudFormation template. The template provisions a complete environment including VPC, Aurora PostgreSQL, EKS cluster with Auto Mode, and Coder with CloudFront.",
                "UsageInstructions": "Review the AWS Marketplace Coder Community Edition install documentation at https://coder.com/docs/install/server/cloud/aws-marketplace"
              }
            }
          }
        ]
      }
    }
  ]
}
EOF

echo ">>> Changeset payload:"
cat "${CHANGESET_FILE}" | python3 -m json.tool 2>/dev/null || cat "${CHANGESET_FILE}"
echo ""

# --- Step 3: Submit the changeset ---
echo ">>> Submitting changeset to Marketplace Catalog API..."
RESPONSE=$(aws marketplace-catalog start-change-set \
  --cli-input-json "file://${CHANGESET_FILE}" \
  --region "${ECR_REGION}" \
  --output json)

CHANGESET_ID=$(echo "${RESPONSE}" | python3 -c "import sys,json; print(json.load(sys.stdin)['ChangeSetId'])")
CHANGESET_ARN=$(echo "${RESPONSE}" | python3 -c "import sys,json; print(json.load(sys.stdin)['ChangeSetArn'])")

echo "Changeset submitted successfully."
echo "  ChangeSetId:  ${CHANGESET_ID}"
echo "  ChangeSetArn: ${CHANGESET_ARN}"
echo ""
echo "Changeset is now processing asynchronously."
echo "You will receive an email notification when it succeeds, fails, or is cancelled."
echo ""
echo "To check status manually:"
echo "  aws marketplace-catalog describe-change-set --catalog AWSMarketplace --change-set-id ${CHANGESET_ID} --region us-east-1"

rm -f "${CHANGESET_FILE}"
