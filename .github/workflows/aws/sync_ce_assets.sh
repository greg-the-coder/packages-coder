#!/bin/bash
# ---------------------------------------------------------------------------
# Upload the Coder Community Edition (AWS Marketplace, EKS) deployment assets
# from aws-eks/ to S3.
#
# The CloudFormation template downloads the Helm values and StorageClass from
# this location at deploy time, and the Marketplace versions published by
# submit_ce.sh link to the template here.
#
# Only the files listed in ASSETS are uploaded. The legacy objects used by
# earlier Marketplace versions (eks-cluster.yaml, coder-core-values-v2.yaml,
# storageclass.yaml) are never modified.
#
# Environment:
#   CE_ASSETS_BUCKET   S3 bucket (default: codermktplc-assets)
#   CE_ASSETS_PREFIX   S3 key prefix, with trailing slash (default: community-edition/)
#   AWS_DEFAULT_REGION Region of the bucket (default: us-east-1)
#   DRY_RUN            If non-empty, print the uploads without running them
# ---------------------------------------------------------------------------
set -euo pipefail

BUCKET="${CE_ASSETS_BUCKET:-codermktplc-assets}"
PREFIX="${CE_ASSETS_PREFIX:-community-edition/}"
REGION="${AWS_DEFAULT_REGION:-us-east-1}"
DRY_RUN="${DRY_RUN:-}"

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
ASSETS_DIR="${REPO_ROOT}/aws-eks"
ASSETS=(
  coder-ce-cloudformation.yaml
  coder-ce-helm-values.yaml
  coder-ce-storageclass.yaml
)

for asset in "${ASSETS[@]}"; do
  if [ ! -f "${ASSETS_DIR}/${asset}" ]; then
    echo "ERROR: ${ASSETS_DIR}/${asset} not found."
    exit 1
  fi
done

for asset in "${ASSETS[@]}"; do
  src="${ASSETS_DIR}/${asset}"
  dst="s3://${BUCKET}/${PREFIX}${asset}"
  if [ -n "${DRY_RUN}" ]; then
    echo "[dry-run] ${src} -> ${dst}"
  else
    echo ">>> ${src} -> ${dst}"
    aws s3 cp "${src}" "${dst}" --region "${REGION}" --content-type "application/yaml"
  fi
done
