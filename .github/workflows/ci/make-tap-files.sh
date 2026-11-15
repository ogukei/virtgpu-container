#!/usr/bin/env bash
# Render what a release puts into the Homebrew tap, from .github/workflows/ci/brew/**/*.rb.tmpl:
#   Casks/virtgpu-container.rb          needs the bundle's .sha256 in $WORK/release (the tap job
#                                       downloads it from the Release) and BUNDLE_ASSET_ID, the
#                                       ID the Release gave the tarball
#   Formula/virtgpu-container-fcos.rb   the Fedora CoreOS image, from the pin in VERSIONS alone
# Output: both files in $WORK/release, under the directories they have in the tap.
source "$(dirname "$0")/common.sh"
RELEASE="$WORK/release"
TAG="${BUNDLE_TAG:-${GITHUB_REF_NAME:-dev}}"
BUNDLE_TAR="$RELEASE/virtgpu-container-macos-arm64-$TAG.tar.gz"
[[ -f "$BUNDLE_TAR.sha256" ]] || die "missing $BUNDLE_TAR.sha256"
[[ "${BUNDLE_ASSET_ID:-}" =~ ^[0-9]+$ ]] || die "BUNDLE_ASSET_ID is not a release asset ID: '${BUNDLE_ASSET_ID:-}'"
TMPL="$ROOT/.github/workflows/ci/brew"
mkdir -p "$RELEASE/Casks" "$RELEASE/Formula"
sed -e "s|@TAG@|$TAG|g" -e "s|@VERSION@|${TAG#v}|g" \
    -e "s|@BUNDLE_SHA256@|$(cut -d' ' -f1 "$BUNDLE_TAR.sha256")|g" \
    -e "s|@BUNDLE_ASSET_ID@|$BUNDLE_ASSET_ID|g" \
    "$TMPL/Casks/virtgpu-container.rb.tmpl" > "$RELEASE/Casks/virtgpu-container.rb"
sed -e "s|@FCOS_RAW_GZ_URL@|$FCOS_RAW_GZ_URL|g" -e "s|@FCOS_RAW_GZ_SHA256@|$FCOS_RAW_GZ_SHA256|g" \
    -e "s|@FCOS_RELEASE@|$FCOS_RELEASE|g" \
    "$TMPL/Formula/virtgpu-container-fcos.rb.tmpl" > "$RELEASE/Formula/virtgpu-container-fcos.rb"
for f in "$RELEASE/Casks/virtgpu-container.rb" "$RELEASE/Formula/virtgpu-container-fcos.rb"; do
  ! grep -q '@[A-Z0-9_]*@' "$f" || die "placeholder left in $f"
  log "tap file: $f"
done
