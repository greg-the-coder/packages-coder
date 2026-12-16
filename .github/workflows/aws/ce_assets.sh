#!/bin/bash
# ---------------------------------------------------------------------------
# Manage the version and SHA-256 hashes of the Coder Community Edition
# (AWS Marketplace, EKS) deployment assets in aws-eks/.
#
#   ce_assets.sh stamp    Write the SHA-256 of each asset into the template's
#                         Mappings.Release.Assets block. Run it after changing
#                         an asset, together with a version bump.
#   ce_assets.sh check    Fail if the template's hashes don't match the files,
#                         if the version isn't X.Y.Z, or if that version is
#                         already published with different contents (an
#                         asset change needs a new version). Needs no AWS
#                         credentials.
#   ce_assets.sh status   Print "published" if the version's template is in
#                         S3, otherwise "unpublished".
#   ce_assets.sh version  Print the asset release version.
#
# Environment:
#   CE_ASSETS_BUCKET   S3 bucket (default: codermktplc-assets)
#   CE_ASSETS_ROOT     Root key prefix, with trailing slash (default: community-edition/)
#   CE_ASSETS_OFFLINE  If non-empty, "check" skips the comparison with S3
# ---------------------------------------------------------------------------
set -euo pipefail

# shellcheck source=SCRIPTDIR/ce_common.sh
source "$(dirname "${BASH_SOURCE[0]}")/ce_common.sh"

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
ASSETS_DIR="${REPO_ROOT}/aws-eks"
TEMPLATE_PATH="${ASSETS_DIR}/${CE_TEMPLATE}"
BUCKET="${CE_ASSETS_BUCKET:-${CE_ASSETS_BUCKET_DEFAULT}}"
ROOT="${CE_ASSETS_ROOT:-${CE_ASSETS_ROOT_DEFAULT}}"

version() {
  local v
  v="$(template_release_value "$TEMPLATE_PATH" Version)"
  if ! [[ "$v" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "ERROR: Mappings.Release.Assets.Version in ${CE_TEMPLATE} is '${v}', not X.Y.Z." >&2
    return 1
  fi
  echo "$v"
}

stamp() {
  local asset key hash
  for asset in "${CE_ASSET_FILES[@]}"; do
    key="$(ce_asset_hash_key "$asset")"
    hash="$(sha256_of "${ASSETS_DIR}/${asset}")"
    if [ -z "$(template_release_value "$TEMPLATE_PATH" "$key")" ]; then
      echo "ERROR: ${key} is missing from Mappings.Release.Assets in ${CE_TEMPLATE}." >&2
      return 1
    fi
    sed -i -E "s/^(      ${key}:[[:space:]]*).*/\1\"${hash}\"/" "$TEMPLATE_PATH"
    echo "${key}: ${hash}  (${asset})"
  done
}

check_hashes() {
  local asset key want have failed=0
  for asset in "${CE_ASSET_FILES[@]}"; do
    key="$(ce_asset_hash_key "$asset")"
    want="$(template_release_value "$TEMPLATE_PATH" "$key")"
    have="$(sha256_of "${ASSETS_DIR}/${asset}")"
    if [ "$want" != "$have" ]; then
      echo "ERROR: ${asset} has SHA-256 ${have}, but the template pins ${key}: ${want:-<missing>}." >&2
      failed=1
    fi
  done
  if [ "$failed" -ne 0 ]; then
    echo "Run .github/workflows/aws/ce_assets.sh stamp and bump Mappings.Release.Assets.Version." >&2
    return 1
  fi
}

# Compare the local files with a published release of the same version.
check_published() {
  local v="$1" tmp file rc failed=0
  tmp="$(mktemp -d)"
  # shellcheck disable=SC2064 # expand tmp now
  trap "rm -rf '${tmp}'" RETURN
  rc=0
  ce_fetch "$(ce_object_url "$BUCKET" "${ROOT}v${v}/${CE_TEMPLATE}")" "${tmp}/${CE_TEMPLATE}" || rc=$?
  if [ "$rc" -eq 2 ]; then
    echo "Asset release ${v} is not published yet."
    return 0
  elif [ "$rc" -ne 0 ]; then
    return 1
  fi
  for file in "${CE_ASSET_FILES[@]}" "$CE_TEMPLATE"; do
    if [ "$file" != "$CE_TEMPLATE" ]; then
      ce_fetch "$(ce_object_url "$BUCKET" "${ROOT}v${v}/${file}")" "${tmp}/${file}" || {
        echo "ERROR: published asset release ${v} has no ${file}." >&2
        failed=1
        continue
      }
    fi
    if ! cmp -s "${tmp}/${file}" "${ASSETS_DIR}/${file}"; then
      echo "ERROR: aws-eks/${file} differs from the published asset release ${v}." >&2
      failed=1
    fi
  done
  if [ "$failed" -ne 0 ]; then
    echo "Published asset releases are immutable: bump Mappings.Release.Assets.Version in ${CE_TEMPLATE}." >&2
    return 1
  fi
  echo "Asset release ${v} is published and matches aws-eks/."
}

check() {
  local v
  v="$(version)"
  check_hashes
  echo "Template hashes match aws-eks/ (asset release ${v})."
  if [ -n "${CE_ASSETS_OFFLINE:-}" ]; then
    echo "CE_ASSETS_OFFLINE is set; skipping the comparison with s3://${BUCKET}/${ROOT}v${v}/."
    return 0
  fi
  check_published "$v"
}

status() {
  local v tmp rc=0
  v="$(version)"
  tmp="$(mktemp)"
  ce_fetch "$(ce_object_url "$BUCKET" "${ROOT}v${v}/${CE_TEMPLATE}")" "$tmp" || rc=$?
  rm -f "$tmp"
  case "$rc" in
    0) echo published ;;
    2) echo unpublished ;;
    *) return 1 ;;
  esac
}

case "${1:-}" in
  stamp) stamp ;;
  check) check ;;
  status) status ;;
  version) version ;;
  *)
    echo "Usage: $0 stamp|check|status|version" >&2
    exit 2
    ;;
esac
