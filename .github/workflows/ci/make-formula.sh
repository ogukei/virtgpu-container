#!/usr/bin/env bash
# Render .github/workflows/ci/brew/virtgpu-container.rb.tmpl for a release: needs the bundle and guest-image sha256 files
# in $OUT (assemble-bundle.sh and the Linux job produce them). Output: $OUT/virtgpu-container.rb
source "$(dirname "$0")/common.sh"
TAG="${BUNDLE_TAG:-${GITHUB_REF_NAME:-dev}}"
BUNDLE_TAR="$OUT/virtgpu-container-macos-arm64-$TAG.tar.gz"
[[ -f "$BUNDLE_TAR.sha256" ]] || die "missing $BUNDLE_TAR.sha256"
GUEST="$(ls "$OUT"/guest-image-*.oci.tar.sha256 2>/dev/null | head -1)"
[[ -n "$GUEST" ]] || die "missing guest-image sha256 in $OUT"
GUEST_FILE="$(basename "${GUEST%.sha256}")"
sed -e "s|@TAG@|$TAG|g" -e "s|@VERSION@|${TAG#v}|g" \
    -e "s|@BUNDLE_SHA256@|$(cut -d' ' -f1 "$BUNDLE_TAR.sha256")|g" \
    -e "s|@GUEST_IMAGE_FILE@|$GUEST_FILE|g" -e "s|@GUEST_IMAGE_SHA256@|$(cut -d' ' -f1 "$GUEST")|g" \
    -e "s|@GUEST_TAG@|${LLAMA_CPP_COMMIT:0:8}|g" \
    -e "s|@FCOS_RAW_GZ_URL@|$FCOS_RAW_GZ_URL|g" -e "s|@FCOS_RAW_GZ_SHA256@|$FCOS_RAW_GZ_SHA256|g" -e "s|@FCOS_RELEASE@|$FCOS_RELEASE|g" \
    "$ROOT/.github/workflows/ci/brew/virtgpu-container.rb.tmpl" > "$OUT/virtgpu-container.rb"
log "formula: $OUT/virtgpu-container.rb"
