#!/usr/bin/env bash
# Render what a release puts into the Homebrew tap, from .github/workflows/ci/brew/**/*.rb.tmpl.
#
# The tap has two casks, and a formula for the Fedora CoreOS image that a cask depends on:
#   Casks/virtgpu-container.rb
#   Casks/virtgpu-container@dev.rb
#   Formula/virtgpu-container-fcos@<FCOS release>.rb
# The first cask is what users install. It is rendered for a release only (a tag that is exactly
# v1.2.3), so a development build (v1.2.3-dev.4) does not reach it. The second is rendered for
# every tag: whoever installs it gets the development builds and then the release they lead to.
# The formula is the image of the FCOS release this tag pins, with the release in its name
# (the template says why), and virtgpu-container finds the image by that name
# (src/kit/paths.rs). A formula of an earlier release stays in the tap for the cask that still
# pins it; the tap job of build.yml deletes it when no cask does.
#
# A cask needs the bundle's .sha256 in $WORK/release (the tap job downloads it from the Release)
# and BUNDLE_ASSET_ID, the ID the Release gave the tarball. The formula is the pin in VERSIONS
# alone. Output: the files in $WORK/release, under the directories they have in the tap.
source "$(dirname "$0")/common.sh"
RELEASE="$WORK/release"
TAG="${BUNDLE_TAG:-${GITHUB_REF_NAME:-dev}}"
BUNDLE_TAR="$RELEASE/virtgpu-container-macos-arm64-$TAG.tar.gz"
[[ -f "$BUNDLE_TAR.sha256" ]] || die "missing $BUNDLE_TAR.sha256"
[[ "${BUNDLE_ASSET_ID:-}" =~ ^[0-9]+$ ]] || die "BUNDLE_ASSET_ID is not a release asset ID: '${BUNDLE_ASSET_ID:-}'"
TMPL="$ROOT/.github/workflows/ci/brew"
mkdir -p "$RELEASE/Casks" "$RELEASE/Formula"

# The formula's name, and the class Homebrew looks for in its file (Formulary.class_s):
# virtgpu-container-fcos@45.20261030.3.1 -> VirtgpuContainerFcosAT452026103031
[[ "$FCOS_RELEASE" =~ ^[0-9]+(\.[0-9]+)+$ ]] || die "FCOS_RELEASE is not a release number: '$FCOS_RELEASE'"
FORMULA="virtgpu-container-fcos@$FCOS_RELEASE"
CLASS="VirtgpuContainerFcosAT${FCOS_RELEASE//./}"

placeholders_gone() {
  ! grep -q '@[A-Z0-9_]*@' "$1" || die "placeholder left in $1"
  log "tap file: $1"
}

# render_cask CASK OTHER_CASK
render_cask() {
  local cask="$1" other="$2"
  sed -e "s|@TAG@|$TAG|g" -e "s|@VERSION@|${TAG#v}|g" \
      -e "s|@BUNDLE_SHA256@|$(cut -d' ' -f1 "$BUNDLE_TAR.sha256")|g" \
      -e "s|@BUNDLE_ASSET_ID@|$BUNDLE_ASSET_ID|g" \
      -e "s|@CASK@|$cask|g" -e "s|@OTHER_CASK@|$other|g" -e "s|@FCOS_FORMULA@|$FORMULA|g" \
      "$TMPL/Casks/virtgpu-container.rb.tmpl" > "$RELEASE/Casks/$cask.rb"
  placeholders_gone "$RELEASE/Casks/$cask.rb"
}

sed -e "s|@FCOS_RAW_GZ_URL@|$FCOS_RAW_GZ_URL|g" -e "s|@FCOS_RAW_GZ_SHA256@|$FCOS_RAW_GZ_SHA256|g" \
    -e "s|@FCOS_RELEASE@|$FCOS_RELEASE|g" \
    -e "s|@FCOS_FORMULA@|$FORMULA|g" -e "s|@FCOS_CLASS@|$CLASS|g" \
    "$TMPL/Formula/virtgpu-container-fcos.rb.tmpl" > "$RELEASE/Formula/$FORMULA.rb"
placeholders_gone "$RELEASE/Formula/$FORMULA.rb"

render_cask "virtgpu-container@dev" virtgpu-container
if [[ "$TAG" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  render_cask virtgpu-container "virtgpu-container@dev"
fi
