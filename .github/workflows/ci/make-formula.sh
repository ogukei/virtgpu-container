#!/usr/bin/env bash
# Render the two Homebrew formulae of a release from .github/workflows/ci/brew/*.rb.tmpl:
#   virtgpu-container.rb        needs the bundle's .sha256 in $WORK/release (the release job copies
#                               the signed bundle's artifact there)
#   virtgpu-container-fcos.rb   the Fedora CoreOS image, from the pin in VERSIONS alone
# Output: both files in $WORK/release
source "$(dirname "$0")/common.sh"
RELEASE="$WORK/release"
TAG="${BUNDLE_TAG:-${GITHUB_REF_NAME:-dev}}"
BUNDLE_TAR="$RELEASE/virtgpu-container-macos-arm64-$TAG.tar.gz"
[[ -f "$BUNDLE_TAR.sha256" ]] || die "missing $BUNDLE_TAR.sha256"
sed -e "s|@TAG@|$TAG|g" -e "s|@VERSION@|${TAG#v}|g" \
    -e "s|@BUNDLE_SHA256@|$(cut -d' ' -f1 "$BUNDLE_TAR.sha256")|g" \
    "$ROOT/.github/workflows/ci/brew/virtgpu-container.rb.tmpl" > "$RELEASE/virtgpu-container.rb"
sed -e "s|@FCOS_RAW_GZ_URL@|$FCOS_RAW_GZ_URL|g" -e "s|@FCOS_RAW_GZ_SHA256@|$FCOS_RAW_GZ_SHA256|g" \
    -e "s|@FCOS_RELEASE@|$FCOS_RELEASE|g" \
    "$ROOT/.github/workflows/ci/brew/virtgpu-container-fcos.rb.tmpl" > "$RELEASE/virtgpu-container-fcos.rb"
for f in "$RELEASE"/virtgpu-container.rb "$RELEASE"/virtgpu-container-fcos.rb; do
  ! grep -q '@[A-Z0-9_]*@' "$f" || die "placeholder left in $f"
  log "formula: $f"
done
