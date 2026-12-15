#!/bin/bash
# ---------------------------------------------------------------------------
# Upload the Coder Community Edition (AWS Marketplace, EKS) deployment assets
# from aws-eks/ to S3.
#
# The CloudFormation template downloads the deployment script, Helm values,
# and StorageClass from this location at deploy time, and the Marketplace
# versions published by submit_ce.sh link to the template here.
#
# Only the files listed in ASSETS are uploaded. The template goes last, after
# the files it depends on. The legacy objects used by earlier Marketplace
# versions (eks-cluster.yaml, coder-core-values-v2.yaml, storageclass.yaml)
# are never modified.
#
# Before uploading, the deployment image the template uses by default,
# <DeployImageRepository default>:<CoderVersion default>, must already exist
# in ECR Public (publish_ce_image.sh publishes it).
#
# Environment:
#   CE_ASSETS_BUCKET   S3 bucket (default: codermktplc-assets)
#   CE_ASSETS_PREFIX   S3 key prefix, with trailing slash (default: community-edition/)
#   AWS_DEFAULT_REGION Region of the bucket (default: us-east-1)
#   DRY_RUN            If non-empty, print the uploads without running them
#                      (the image check is skipped)
# ---------------------------------------------------------------------------
set -euo pipefail

# shellcheck source=SCRIPTDIR/ce_common.sh
source "$(dirname "${BASH_SOURCE[0]}")/ce_common.sh"

BUCKET="${CE_ASSETS_BUCKET:-codermktplc-assets}"
PREFIX="${CE_ASSETS_PREFIX:-community-edition/}"
REGION="${AWS_DEFAULT_REGION:-us-east-1}"
DRY_RUN="${DRY_RUN:-}"

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
ASSETS_DIR="${REPO_ROOT}/aws-eks"
TEMPLATE="coder-ce-cloudformation.yaml"
ASSETS=(
  coder-ce-deploy.sh
  coder-ce-helm-values.yaml
  coder-ce-storageclass.yaml
  "${TEMPLATE}"
)

content_type() {
  case "$1" in
    *.sh) echo "text/x-shellscript" ;;
    *) echo "application/yaml" ;;
  esac
}

for asset in "${ASSETS[@]}"; do
  if [ ! -f "${ASSETS_DIR}/${asset}" ]; then
    echo "ERROR: ${ASSETS_DIR}/${asset} not found."
    exit 1
  fi
done

IMAGE_REPOSITORY="$(template_parameter_default "${ASSETS_DIR}/${TEMPLATE}" DeployImageRepository)"
CODER_VERSION="$(template_parameter_default "${ASSETS_DIR}/${TEMPLATE}" CoderVersion)"
if [ -z "${IMAGE_REPOSITORY}" ] || [ -z "${CODER_VERSION}" ]; then
  echo "ERROR: could not read the DeployImageRepository and CoderVersion defaults from ${TEMPLATE}."
  exit 1
fi
IMAGE="${IMAGE_REPOSITORY}:${CODER_VERSION}"
if [ -n "${DRY_RUN}" ]; then
  echo "[dry-run] skipping the check that ${IMAGE} exists"
elif ! public_image_exists "${IMAGE}"; then
  echo "ERROR: deployment image ${IMAGE} was not found. Publish it first: VERSION=${CODER_VERSION} .github/workflows/aws/publish_ce_image.sh"
  exit 1
fi

for asset in "${ASSETS[@]}"; do
  src="${ASSETS_DIR}/${asset}"
  dst="s3://${BUCKET}/${PREFIX}${asset}"
  if [ -n "${DRY_RUN}" ]; then
    echo "[dry-run] ${src} -> ${dst}"
  else
    echo ">>> ${src} -> ${dst}"
    aws s3 cp "${src}" "${dst}" --region "${REGION}" --content-type "$(content_type "${asset}")"
  fi
done
