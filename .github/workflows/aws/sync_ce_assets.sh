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
# Before uploading, the deployment image pinned by the template's
# DeployImageUri default must already exist in ECR Public.
#
# Environment:
#   CE_ASSETS_BUCKET   S3 bucket (default: codermktplc-assets)
#   CE_ASSETS_PREFIX   S3 key prefix, with trailing slash (default: community-edition/)
#   AWS_DEFAULT_REGION Region of the bucket (default: us-east-1)
#   DRY_RUN            If non-empty, print the uploads without running them
#                      (the image check is skipped)
# ---------------------------------------------------------------------------
set -euo pipefail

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

# Print the Default of the DeployImageUri parameter in the template.
deploy_image() {
  awk '
    /^  DeployImageUri:/ { in_param = 1; next }
    in_param && /^  [A-Za-z]/ { exit }
    in_param && /^    Default:/ { sub(/^    Default:[[:space:]]*/, ""); gsub(/["'\'']/, ""); print; exit }
  ' "${ASSETS_DIR}/${TEMPLATE}"
}

# Succeed if a public.ecr.aws/<alias>/<repo>:<tag> image exists.
public_image_exists() {
  local image="$1" path repo tag token
  path="${image#public.ecr.aws/}"
  if [ "$path" = "$image" ] || [[ "$path" != *:* ]]; then
    echo "ERROR: ${image} is not a public.ecr.aws/<alias>/<repo>:<tag> image." >&2
    return 1
  fi
  repo="${path%:*}"
  tag="${path##*:}"
  token="$(curl -fsS "https://public.ecr.aws/token/?scope=repository:${repo}:pull" | jq -r .token)"
  curl -fsS -o /dev/null -I \
    -H "Authorization: Bearer ${token}" \
    -H "Accept: application/vnd.oci.image.index.v1+json,application/vnd.oci.image.manifest.v1+json,application/vnd.docker.distribution.manifest.list.v2+json,application/vnd.docker.distribution.manifest.v2+json" \
    "https://public.ecr.aws/v2/${repo}/manifests/${tag}"
}

for asset in "${ASSETS[@]}"; do
  if [ ! -f "${ASSETS_DIR}/${asset}" ]; then
    echo "ERROR: ${ASSETS_DIR}/${asset} not found."
    exit 1
  fi
done

IMAGE="$(deploy_image)"
if [ -z "${IMAGE}" ]; then
  echo "ERROR: could not read the DeployImageUri default from ${TEMPLATE}."
  exit 1
fi
if [ -n "${DRY_RUN}" ]; then
  echo "[dry-run] skipping the check that ${IMAGE} exists"
elif ! public_image_exists "${IMAGE}"; then
  echo "ERROR: deployment image ${IMAGE} was not found. Publish it (aws-eks/codebuild-image/README.md) before syncing."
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
