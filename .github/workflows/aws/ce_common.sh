#!/bin/bash
# Shared helpers for the Coder Community Edition (AWS Marketplace) release
# scripts. Source this file; it defines functions only.

# Default ECR Public repository for the CE deployment image
# (aws-eks/codebuild-image). Tags are Coder versions, for example 2.39.6.
# shellcheck disable=SC2034 # used by the scripts that source this file
CE_IMAGE_REPOSITORY_DEFAULT="public.ecr.aws/v1u7c9b4/coder-codebuild"

# Succeed if public.ecr.aws/<alias>/<repo>:<tag> exists.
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
    "https://public.ecr.aws/v2/${repo}/manifests/${tag}" 2> /dev/null
}

# Print the Default of a top-level CloudFormation parameter.
template_parameter_default() {
  local template="$1" name="$2"
  awk -v name="$name" '
    $0 == "  " name ":" { in_param = 1; next }
    in_param && /^  [A-Za-z]/ { exit }
    in_param && /^    Default:/ { sub(/^    Default:[[:space:]]*/, ""); gsub(/["'\'']/, ""); print; exit }
  ' "$template"
}
