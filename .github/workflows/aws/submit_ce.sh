#!/bin/bash
# ---------------------------------------------------------------------------
# Publish a new version of the Coder Community Edition container product
# to AWS Marketplace using the Catalog API (StartChangeSet).
#
# Pushes ghcr.io/coder/coder:v<VERSION> to the Marketplace ECR repository (if
# it isn't there yet), then adds a version whose delivery option launches the
# current asset release's template,
#   <root>v<asset version>/coder-ce-cloudformation.yaml
# (published by sync_ce_assets.sh), with CoderVersion set to VERSION. The
# version title names both, for example "Coder v2.39.6 (CE 1.0.0)", so a new
# asset release can be published for a Coder version that is already listed.
#
# Before submitting it checks that:
#   - the published asset release is byte-identical to aws-eks/ (ce_assets.sh check);
#   - the deployment image <CE_IMAGE_REPOSITORY>:<VERSION> exists;
#   - the Coder Helm chart for VERSION renders with the asset release's Helm values;
#   - the listing doesn't already have this version title (then it does nothing).
#
# Environment:
#   VERSION             Coder version, with or without a leading "v" (required)
#   PRODUCT_IDENTIFIER  Marketplace container product ID (required)
#   ECR_ACCOUNT         Account ID of the Marketplace ECR registry (required)
#   ECR_REPO            Marketplace ECR repository name (required)
#   AWS_DEFAULT_REGION  Region for ECR and the Catalog API (default: us-east-1)
#   CE_ASSETS_BUCKET    S3 bucket of the asset releases (default: codermktplc-assets)
#   CE_ASSETS_ROOT      Root key prefix of the asset releases (default: community-edition/)
#   DELIVERY_TITLE      Delivery option title (default: derived from VERSION)
#   CE_IMAGE_REPOSITORY ECR Public repository of the deployment image
#                       (default: see ce_common.sh)
# ---------------------------------------------------------------------------
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=SCRIPTDIR/ce_common.sh
source "${SCRIPT_DIR}/ce_common.sh"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../../.." && pwd)"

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
ASSETS_VERSION="$("${SCRIPT_DIR}/ce_assets.sh" version)"
VERSION_TITLE="Coder v${CODER_VERSION} (CE ${ASSETS_VERSION})"
DELIVERY_TITLE="${DELIVERY_TITLE:-Coder v${CODER_VERSION} - EKS Container Deployment (CE ${ASSETS_VERSION})}"

# --- Configuration ---
ECR_REGION="${AWS_DEFAULT_REGION:-us-east-1}"
ECR_HOST="${ECR_ACCOUNT}.dkr.ecr.${ECR_REGION}.amazonaws.com"
IMAGE_TAG="v${CODER_VERSION}"
IMAGE_URI="${ECR_HOST}/${ECR_REPO}:${IMAGE_TAG}"
ASSETS_BUCKET="${CE_ASSETS_BUCKET:-${CE_ASSETS_BUCKET_DEFAULT}}"
ASSETS_ROOT="${CE_ASSETS_ROOT:-${CE_ASSETS_ROOT_DEFAULT}}"
CFN_TEMPLATE_URL="$(ce_object_url "$ASSETS_BUCKET" "${ASSETS_ROOT}v${ASSETS_VERSION}/${CE_TEMPLATE}")"
QUICKCREATE_URL="https://console.aws.amazon.com/cloudformation/home?region=us-east-1#/stacks/quickcreate?stackName=coder-community-edition&templateURL=${CFN_TEMPLATE_URL}&param_CoderVersion=${CODER_VERSION}"

echo "=== Marketplace Version Publisher ==="
echo "Coder Version:  ${CODER_VERSION}"
echo "Asset release:  ${ASSETS_VERSION}"
echo "Version title:  ${VERSION_TITLE}"
echo "Product ID:     ${PRODUCT_ID}"
echo "Image URI:      ${IMAGE_URI}"
echo "Template URL:   ${CFN_TEMPLATE_URL}"
echo ""

# --- The launch template must be the published, unmodified asset release ---
if [ "$("${SCRIPT_DIR}/ce_assets.sh" status)" != "published" ]; then
  echo "ERROR: asset release ${ASSETS_VERSION} is not published (${CFN_TEMPLATE_URL}). Run the aws-eks-assets-release workflow first."
  exit 1
fi
"${SCRIPT_DIR}/ce_assets.sh" check

# --- The template's CodeBuild project runs <repository>:<CoderVersion> ---
DEPLOY_IMAGE="${CE_IMAGE_REPOSITORY:-${CE_IMAGE_REPOSITORY_DEFAULT}}:${CODER_VERSION}"
if ! public_image_exists "${DEPLOY_IMAGE}"; then
  echo "ERROR: deployment image ${DEPLOY_IMAGE} was not found. Run publish_ce_image.sh first."
  exit 1
fi

# --- The asset release's Helm values must still render with this chart ---
echo ">>> Rendering Coder Helm chart ${CODER_VERSION} with the asset release's values"
helm repo add coder-v2 https://helm.coder.com/v2 --force-update > /dev/null
if ! helm template coder coder-v2/coder --version "${CODER_VERSION}" --namespace coder \
    --values "${REPO_ROOT}/aws-eks/coder-ce-helm-values.yaml" > /dev/null; then
  echo "ERROR: Coder Helm chart ${CODER_VERSION} does not render with asset release ${ASSETS_VERSION}'s Helm values. Publish a new asset release first."
  exit 1
fi

# --- Skip if the listing already has this version ---
EXISTING_TITLES="$(aws marketplace-catalog describe-entity \
  --catalog AWSMarketplace \
  --entity-id "${PRODUCT_ID}" \
  --region "${ECR_REGION}" \
  --query 'DetailsDocument.Versions[].VersionTitle' \
  --output json)"
if jq -e --arg t "${VERSION_TITLE}" 'index($t) != null' <<< "${EXISTING_TITLES:-[]}" > /dev/null; then
  echo "The listing already has version \"${VERSION_TITLE}\". Skipping."
  exit 0
fi

# --- Step 1: Pull and push image to ECR (unless an earlier version pushed it) ---
if aws ecr describe-images \
    --registry-id "${ECR_ACCOUNT}" \
    --repository-name "${ECR_REPO}" \
    --image-ids imageTag="${IMAGE_TAG}" \
    --region "${ECR_REGION}" \
    --output text > /dev/null 2>&1; then
  echo ">>> Image ${IMAGE_TAG} is already in ECR; not pushing it again."
else
  echo ">>> Pulling and pushing image to ECR..."
  # Pull the docker image from the GitHub Container Registry
  docker pull "ghcr.io/coder/coder:v${CODER_VERSION}"
  # Tag and then Push the docker image to the registry
  docker tag "ghcr.io/coder/coder:v${CODER_VERSION}" "${IMAGE_URI}"
  aws ecr get-login-password --region "${ECR_REGION}" | docker login --username AWS --password-stdin "${ECR_HOST}"
  docker push "${IMAGE_URI}"
fi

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

# --- Step 3: Build the changeset JSON ---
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
          "VersionTitle": "${VERSION_TITLE}",
          "ReleaseNotes": "Coder v${CODER_VERSION} with Coder Community Edition deployment assets ${ASSETS_VERSION}. See https://github.com/coder/coder/releases/tag/v${CODER_VERSION} for the Coder release notes."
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

# --- Step 4: Submit the changeset ---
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
