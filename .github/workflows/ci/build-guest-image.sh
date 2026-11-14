#!/usr/bin/env bash
# LINUX job (arm64). The guest image at the pinned llama.cpp commit, exported as an OCI archive for
# the GitHub Release (the Mac loads it with `podman load`).
#
# The image is built only when the local store does not already have it under its tag: the workflow
# first pulls an earlier build of the same identity from GHCR and tags it. Built or pulled, the
# image is checked against its identity and the pinned commit, and exported.
source "$(dirname "$0")/common.sh"
command -v podman >/dev/null || die "podman missing"
[[ "$(uname -m)" == "aarch64" ]] || die "guest image must be built on arm64"
install -d "$OUT"
ID="$(guest_image_id)"
if podman image exists "$GUEST_IMAGE_TAG"; then
  log "guest image $ID is already here; not building"
else
  podman build \
    --file "$ROOT/guest/Containerfile" \
    --build-arg GUEST_BASE_IMAGE="$GUEST_BASE_IMAGE" \
    --build-arg LLAMA_CPP_REPO="$LLAMA_CPP_REPO" \
    --build-arg LLAMA_CPP_COMMIT="$LLAMA_CPP_COMMIT" \
    --build-arg JOBS="$JOBS" \
    --build-arg VENUS_HW_H_SHA256="$VENUS_HW_H_SHA256" \
    --build-arg LLAMA_UI_VERSION="$LLAMA_UI_VERSION" \
    --build-arg LLAMA_UI_SHA256="$LLAMA_UI_SHA256" \
    --build-arg GUEST_IMAGE_ID="$ID" \
    --tag "$GUEST_IMAGE_TAG" \
    "$ROOT/guest"
fi
IN_IMAGE="$(podman image inspect --format '{{index .Config.Labels "org.virtgpu-container.guest-image"}}' "$GUEST_IMAGE_TAG")"
[[ "$IN_IMAGE" == "$ID" ]] || die "image identity '$IN_IMAGE' != $ID"
IN_IMAGE="$(podman run --rm --entrypoint cat "$GUEST_IMAGE_TAG" /opt/llama.cpp/COMMIT)"
[[ "$IN_IMAGE" == "$LLAMA_CPP_COMMIT" ]] || die "image commit $IN_IMAGE != pinned $LLAMA_CPP_COMMIT"
podman run --rm --entrypoint llama-bench "$GUEST_IMAGE_TAG" --list-devices 2>&1 | sed 's/^/    /' || true
ARCHIVE="$OUT/guest-image-${LLAMA_CPP_COMMIT:0:8}.oci.tar"
podman save --format oci-archive -o "$ARCHIVE" "$GUEST_IMAGE_TAG"
sha256_of "$ARCHIVE" > "$ARCHIVE.sha256"
log "guest image $ID exported: $ARCHIVE ($(du -h "$ARCHIVE" | cut -f1)) tag $GUEST_IMAGE_TAG"
