#!/bin/bash
# ---------------------------------------------------------------------------
# Publish an asset release of the Coder Community Edition (AWS Marketplace,
# EKS) deployment assets: upload aws-eks/ to
#   s3://<bucket>/<root>v<version>/
# where <version> is Mappings.Release.Assets.Version in the template.
#
# A published release is immutable. Files go up with a conditional write
# (If-None-Match: *); a file that is already there is skipped if it's
# identical and is an error if it differs. The template goes last, so a
# release counts as published (ce_assets.sh status) only once all of its
# files are in place, and an interrupted upload can simply be re-run. Test
# uploads (a root under community-edition/test/) are overwritten instead.
#
# Before uploading, the template's hashes must match the files
# (ce_assets.sh check), and the deployment image the template uses by
# default, <DeployImageRepository default>:<CoderVersion default>, must exist
# in ECR Public (publish_ce_image.sh publishes it). Afterwards every
# published file is downloaded again and compared.
#
# The legacy objects used by earlier Marketplace versions (eks-cluster.yaml,
# coder-core-values-v2.yaml, storageclass.yaml) are never modified.
#
# Environment:
#   CE_ASSETS_BUCKET   S3 bucket (default: codermktplc-assets)
#   CE_ASSETS_ROOT     Root key prefix, with trailing slash (default: community-edition/)
#   AWS_DEFAULT_REGION Region of the bucket (default: us-east-1)
#   DRY_RUN            If non-empty, print the uploads without running them
#                      (the image check and the S3 comparison are skipped)
# ---------------------------------------------------------------------------
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=SCRIPTDIR/ce_common.sh
source "${SCRIPT_DIR}/ce_common.sh"

BUCKET="${CE_ASSETS_BUCKET:-${CE_ASSETS_BUCKET_DEFAULT}}"
ROOT="${CE_ASSETS_ROOT:-${CE_ASSETS_ROOT_DEFAULT}}"
REGION="${AWS_DEFAULT_REGION:-us-east-1}"
DRY_RUN="${DRY_RUN:-}"

REPO_ROOT="$(cd "${SCRIPT_DIR}/../../.." && pwd)"
ASSETS_DIR="${REPO_ROOT}/aws-eks"
TEMPLATE_PATH="${ASSETS_DIR}/${CE_TEMPLATE}"
# The template goes last.
FILES=("${CE_ASSET_FILES[@]}" "${CE_TEMPLATE}")

case "$ROOT" in
  */) ;;
  *)
    echo "ERROR: CE_ASSETS_ROOT must end with a slash."
    exit 1
    ;;
esac
MUTABLE=""
case "$ROOT" in
  "${CE_ASSETS_ROOT_DEFAULT}test/"*) MUTABLE=1 ;;
esac

for file in "${FILES[@]}"; do
  if [ ! -f "${ASSETS_DIR}/${file}" ]; then
    echo "ERROR: ${ASSETS_DIR}/${file} not found."
    exit 1
  fi
done

VERSION="$("${SCRIPT_DIR}/ce_assets.sh" version)"
PREFIX="${ROOT}v${VERSION}/"
CE_ASSETS_OFFLINE=1 "${SCRIPT_DIR}/ce_assets.sh" check

IMAGE_REPOSITORY="$(template_parameter_default "$TEMPLATE_PATH" DeployImageRepository)"
CODER_VERSION="$(template_parameter_default "$TEMPLATE_PATH" CoderVersion)"
if [ -z "${IMAGE_REPOSITORY}" ] || [ -z "${CODER_VERSION}" ]; then
  echo "ERROR: could not read the DeployImageRepository and CoderVersion defaults from ${CE_TEMPLATE}."
  exit 1
fi
IMAGE="${IMAGE_REPOSITORY}:${CODER_VERSION}"
if [ -n "${DRY_RUN}" ]; then
  echo "[dry-run] skipping the check that ${IMAGE} exists"
elif ! public_image_exists "${IMAGE}"; then
  echo "ERROR: deployment image ${IMAGE} was not found. Publish it first: VERSION=${CODER_VERSION} .github/workflows/aws/publish_ce_image.sh"
  exit 1
fi

content_type() {
  case "$1" in
    *.sh) echo "text/x-shellscript" ;;
    *) echo "application/yaml" ;;
  esac
}

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

echo ">>> Asset release ${VERSION} -> s3://${BUCKET}/${PREFIX}${MUTABLE:+ (test prefix, overwritten)}"
for file in "${FILES[@]}"; do
  src="${ASSETS_DIR}/${file}"
  key="${PREFIX}${file}"
  if [ -n "${DRY_RUN}" ]; then
    echo "[dry-run] ${src} -> s3://${BUCKET}/${key}"
    continue
  fi
  if [ -n "$MUTABLE" ]; then
    echo ">>> ${src} -> s3://${BUCKET}/${key}"
    aws s3api put-object --region "$REGION" --bucket "$BUCKET" --key "$key" \
      --body "$src" --content-type "$(content_type "$file")" > /dev/null
    continue
  fi
  rc=0
  ce_fetch "$(ce_object_url "$BUCKET" "$key")" "${TMP}/${file}" || rc=$?
  if [ "$rc" -eq 0 ]; then
    if cmp -s "$src" "${TMP}/${file}"; then
      echo ">>> s3://${BUCKET}/${key} is already published and identical; skipping"
      continue
    fi
    echo "ERROR: s3://${BUCKET}/${key} is already published with different contents. Asset releases are immutable: bump Mappings.Release.Assets.Version."
    exit 1
  elif [ "$rc" -ne 2 ]; then
    exit 1
  fi
  echo ">>> ${src} -> s3://${BUCKET}/${key}"
  aws s3api put-object --region "$REGION" --bucket "$BUCKET" --key "$key" \
    --body "$src" --content-type "$(content_type "$file")" --if-none-match '*' > /dev/null
done

[ -n "${DRY_RUN}" ] && exit 0

echo ">>> Verifying the published files"
for file in "${FILES[@]}"; do
  ce_fetch "$(ce_object_url "$BUCKET" "${PREFIX}${file}")" "${TMP}/${file}.published"
  if ! cmp -s "${ASSETS_DIR}/${file}" "${TMP}/${file}.published"; then
    echo "ERROR: s3://${BUCKET}/${PREFIX}${file} does not match aws-eks/${file}."
    exit 1
  fi
done
echo ">>> Asset release ${VERSION} is published: $(ce_object_url "$BUCKET" "${PREFIX}${CE_TEMPLATE}")"
