#!/usr/bin/env bash
# LINUX job (arm64). Build the guest image at the pinned llama.cpp commit and export it as an
# OCI archive for the GitHub Release (the Mac loads it with `podman load` / `docker load`).
source "$(dirname "$0")/common.sh"
command -v podman >/dev/null || die "podman missing"
[[ "$(uname -m)" == "aarch64" ]] || die "guest image must be built on arm64"
example="$ROOT/examples/llama-chat/compose.yaml"
grep -qF ":-$GUEST_IMAGE_TAG}" "$example" || die "$example: default image is not $GUEST_IMAGE_TAG"
install -d "$OUT"
podman build \
  --file "$ROOT/guest/Containerfile" \
  --build-arg GUEST_BASE_IMAGE="$GUEST_BASE_IMAGE" \
  --build-arg LLAMA_CPP_REPO="$LLAMA_CPP_REPO" \
  --build-arg LLAMA_CPP_COMMIT="$LLAMA_CPP_COMMIT" \
  --build-arg JOBS="$JOBS" \
  --build-arg VENUS_HW_H_SHA256="$VENUS_HW_H_SHA256" \
  --build-arg RELEASE_TAG="${GITHUB_REF_NAME:-dev}" \
  --tag "$GUEST_IMAGE_TAG" \
  "$ROOT/guest"
IN_IMAGE="$(podman run --rm --entrypoint cat "$GUEST_IMAGE_TAG" /opt/llama.cpp/COMMIT)"
[[ "$IN_IMAGE" == "$LLAMA_CPP_COMMIT" ]] || die "image commit $IN_IMAGE != pinned $LLAMA_CPP_COMMIT"
podman run --rm --entrypoint llama-bench "$GUEST_IMAGE_TAG" --list-devices 2>&1 | sed 's/^/    /' || true
ARCHIVE="$OUT/guest-image-${LLAMA_CPP_COMMIT:0:8}.oci.tar"
podman save --format oci-archive -o "$ARCHIVE" "$GUEST_IMAGE_TAG"
sha256_of "$ARCHIVE" > "$ARCHIVE.sha256"
log "guest image exported: $ARCHIVE ($(du -h "$ARCHIVE" | cut -f1)) tag $GUEST_IMAGE_TAG"
