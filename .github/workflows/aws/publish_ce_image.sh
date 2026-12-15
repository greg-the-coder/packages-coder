#!/bin/bash
# ---------------------------------------------------------------------------
# Build aws-eks/codebuild-image for a Coder version (it bundles that version's
# Coder CLI and Terraform) and push it to ECR Public as
# <CE_IMAGE_REPOSITORY>:<VERSION>, the deployment image that
# coder-ce-cloudformation.yaml runs for that Coder version.
#
# Tags are immutable: if the tag already exists the script does nothing.
# It never writes the "latest" tag, which other projects consume.
#
# Prerequisites: docker, and AWS credentials that can push to the ECR Public
# repository (ecr-public:GetAuthorizationToken, sts:GetServiceBearerToken,
# and the layer/image push actions on the repository).
#
# Environment:
#   VERSION              Coder version, with or without a leading "v" (required)
#   CE_IMAGE_REPOSITORY  ECR Public repository (default: public.ecr.aws/v1u7c9b4/coder-codebuild)
#   DRY_RUN              If non-empty, build but do not push
# ---------------------------------------------------------------------------
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=SCRIPTDIR/ce_common.sh
. "${SCRIPT_DIR}/ce_common.sh"

VERSION="${VERSION:-}"
if [ -z "$VERSION" ]; then
  echo "\$VERSION not specified."
  exit 1
fi
TAG="${VERSION#v}"
if ! [[ "$TAG" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "ERROR: unexpected version '${VERSION}'."
  exit 1
fi

REPOSITORY="${CE_IMAGE_REPOSITORY:-${CE_IMAGE_REPOSITORY_DEFAULT}}"
IMAGE="${REPOSITORY}:${TAG}"
CONTEXT="$(cd "${SCRIPT_DIR}/../../.." && pwd)/aws-eks/codebuild-image"
DRY_RUN="${DRY_RUN:-}"

if public_image_exists "$IMAGE"; then
  echo "${IMAGE} already exists; not rebuilding it."
  exit 0
fi

echo ">>> Building ${IMAGE}"
docker build --pull --build-arg CODER_VERSION="$TAG" -t "$IMAGE" "$CONTEXT"

if [ -n "$DRY_RUN" ]; then
  echo "[dry-run] not pushing ${IMAGE}"
  exit 0
fi

echo ">>> Pushing ${IMAGE}"
aws ecr-public get-login-password --region us-east-1 |
  docker login --username AWS --password-stdin public.ecr.aws
docker push "$IMAGE"
