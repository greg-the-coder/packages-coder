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

# --- Versioned deployment assets ---------------------------------------------
#
# An asset release is the CloudFormation template plus the files its CodeBuild
# job runs, published together and immutably under
# s3://<bucket>/<root prefix>v<version>/. The template's Mappings.Release.Assets
# block holds the version and a SHA-256 for every file in CE_ASSET_FILES; the
# job checks them before running anything.

# Default bucket and root prefix of the asset releases.
CE_ASSETS_BUCKET_DEFAULT="codermktplc-assets"
CE_ASSETS_ROOT_DEFAULT="community-edition/"

# The CloudFormation template, relative to aws-eks/.
CE_TEMPLATE="coder-ce-cloudformation.yaml"

# The files the template runs, and the Mappings.Release.Assets key holding
# each one's SHA-256. Keep in sync with the buildspec in the template.
CE_ASSET_FILES=(
  coder-ce-deploy.sh
  coder-ce-helm-values.yaml
  coder-ce-storageclass.yaml
)
ce_asset_hash_key() {
  case "$1" in
    coder-ce-deploy.sh) echo DeployScriptSha256 ;;
    coder-ce-helm-values.yaml) echo HelmValuesSha256 ;;
    coder-ce-storageclass.yaml) echo StorageClassSha256 ;;
    *)
      echo "ERROR: unknown asset $1" >&2
      return 1
      ;;
  esac
}

# Print a value from the template's Mappings.Release.Assets block.
template_release_value() {
  local template="$1" key="$2"
  awk -v key="$key" '
    /^Mappings:/ { in_mappings = 1; next }
    in_mappings && /^[A-Za-z]/ { exit }
    in_mappings && $0 == "  Release:" { in_release = 1; next }
    in_release && /^  [A-Za-z]/ { exit }
    in_release && $0 == "    Assets:" { in_assets = 1; next }
    in_assets && /^    [A-Za-z]/ { exit }
    in_assets && $1 == key ":" { gsub(/["'\'']/, "", $2); print $2; exit }
  ' "$template"
}

sha256_of() {
  sha256sum "$1" | cut -d' ' -f1
}

# HTTPS URL of an object in the (public) assets bucket.
ce_object_url() {
  local bucket="$1" key="$2"
  echo "https://${bucket}.s3.us-east-1.amazonaws.com/${key}"
}

# Download a public URL to a file. Returns 2 if the object doesn't exist and 1
# on any other error.
ce_fetch() {
  local url="$1" out="$2" status
  status="$(curl -sS --retry 3 -o "$out" -w '%{http_code}' "$url")" || return 1
  case "$status" in
    200) return 0 ;;
    403 | 404) return 2 ;;
    *)
      echo "ERROR: GET ${url} returned HTTP ${status}." >&2
      return 1
      ;;
  esac
}
