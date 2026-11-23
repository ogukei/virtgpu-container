#!/usr/bin/env bash
# Render what a release puts into the Homebrew tap, from .github/workflows/ci/brew/**/*.rb.tmpl.
#
# The tap has two casks, each with a formula for the Fedora CoreOS image it depends on:
#   Casks/virtgpu-container.rb          Formula/virtgpu-container-fcos.rb
#   Casks/virtgpu-container@dev.rb      Formula/virtgpu-container-dev-fcos.rb
# A formula is named after its cask: <cask>-fcos, with a `-` for the `@`, which a formula's name
# cannot have. That is how virtgpu-container finds the image of the cask it was installed by
# (src/kit/paths.rs).
# The first pair is what users install. It is rendered for a release only (a tag that is exactly
# v1.2.3), so a development build (v1.2.3-dev.4) does not reach them. The second pair is
# rendered for every tag: whoever installs it gets the development builds and then the release
# they lead to.
#
# A cask needs the bundle's .sha256 in $WORK/release (the tap job downloads it from the Release)
# and BUNDLE_ASSET_ID, the ID the Release gave the tarball. A formula is the pin in VERSIONS
# alone. Output: the files in $WORK/release, under the directories they have in the tap.
source "$(dirname "$0")/common.sh"
RELEASE="$WORK/release"
TAG="${BUNDLE_TAG:-${GITHUB_REF_NAME:-dev}}"
BUNDLE_TAR="$RELEASE/virtgpu-container-macos-arm64-$TAG.tar.gz"
[[ -f "$BUNDLE_TAR.sha256" ]] || die "missing $BUNDLE_TAR.sha256"
[[ "${BUNDLE_ASSET_ID:-}" =~ ^[0-9]+$ ]] || die "BUNDLE_ASSET_ID is not a release asset ID: '${BUNDLE_ASSET_ID:-}'"
TMPL="$ROOT/.github/workflows/ci/brew"
mkdir -p "$RELEASE/Casks" "$RELEASE/Formula"

# render CASK OTHER_CASK
render() {
  local cask="$1" other="$2" formula="${1//@/-}-fcos" class="" part f
  # the class Homebrew looks for in a formula's file: virtgpu-container-fcos -> VirtgpuContainerFcos
  for part in ${formula//-/ }; do class+="${part^}"; done
  sed -e "s|@TAG@|$TAG|g" -e "s|@VERSION@|${TAG#v}|g" \
      -e "s|@BUNDLE_SHA256@|$(cut -d' ' -f1 "$BUNDLE_TAR.sha256")|g" \
      -e "s|@BUNDLE_ASSET_ID@|$BUNDLE_ASSET_ID|g" \
      -e "s|@CASK@|$cask|g" -e "s|@OTHER_CASK@|$other|g" -e "s|@FCOS_FORMULA@|$formula|g" \
      "$TMPL/Casks/virtgpu-container.rb.tmpl" > "$RELEASE/Casks/$cask.rb"
  sed -e "s|@FCOS_RAW_GZ_URL@|$FCOS_RAW_GZ_URL|g" -e "s|@FCOS_RAW_GZ_SHA256@|$FCOS_RAW_GZ_SHA256|g" \
      -e "s|@FCOS_RELEASE@|$FCOS_RELEASE|g" \
      -e "s|@FCOS_FORMULA@|$formula|g" -e "s|@FCOS_CLASS@|$class|g" \
      "$TMPL/Formula/virtgpu-container-fcos.rb.tmpl" > "$RELEASE/Formula/$formula.rb"
  for f in "$RELEASE/Casks/$cask.rb" "$RELEASE/Formula/$formula.rb"; do
    ! grep -q '@[A-Z0-9_]*@' "$f" || die "placeholder left in $f"
    log "tap file: $f"
  done
}

render "virtgpu-container@dev" virtgpu-container
if [[ "$TAG" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  render virtgpu-container "virtgpu-container@dev"
fi
