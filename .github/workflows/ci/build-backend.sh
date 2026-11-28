#!/usr/bin/env bash
# LINUX job (arm64). llama.cpp's GGML-VirtGPU frontend at the pinned commit, as a library
# (guest/backend.Containerfile). The release puts it into the bundle, `up` into the VM, and the
# VM hands it to every container, where the llama.cpp project's images load it.
#
# Those images are not built here. This script takes the one of the pinned release from the
# llama.cpp project's registry and checks that it loads the library: that is also the check that
# the image a release tells its users to run exists.
source "$(dirname "$0")/common.sh"
command -v podman >/dev/null || die "podman missing"
[[ "$(uname -m)" == "aarch64" ]] || die "the frontend must be built on arm64"
install -d "$OUT"

BACKEND="$BUILD/backend"
rm -rf "${BACKEND:?}"
podman build \
  --file "$ROOT/guest/backend.Containerfile" \
  --build-context patches="$ROOT/.github/workflows/ci/patches/llama.cpp" \
  --build-arg BACKEND_BASE_IMAGE="$BACKEND_BASE_IMAGE" \
  --build-arg LLAMA_CPP_REPO="$LLAMA_CPP_REPO" \
  --build-arg LLAMA_CPP_COMMIT="$LLAMA_CPP_COMMIT" \
  --build-arg JOBS="$JOBS" \
  --build-arg VENUS_HW_H_SHA256="$VENUS_HW_H_SHA256" \
  --output "type=local,dest=$BACKEND" \
  "$ROOT/guest"
for f in libggml-virtgpu.so virglrenderer-venus_hw.h.txt; do
  [[ -s "$BACKEND/$f" ]] || die "the build did not produce $f"
  cp "$BACKEND/$f" "$OUT/$f"
done

# The image must be the pinned commit and must load the library the way the VM hands it over.
# There is no GPU here: the frontend says so (lines that start with "ggml-virtgpu") and llama.cpp
# goes on without one.
IMAGE="ghcr.io/ggml-org/llama.cpp:server-$LLAMA_CPP_IMAGE_TAG"
podman pull --quiet "$IMAGE" >/dev/null || die "cannot pull $IMAGE (the llama.cpp project's image of the pinned release)"
version="$(podman run --rm "$IMAGE" --version 2>&1)"
grep -q "commit ${LLAMA_CPP_COMMIT:0:7}" <<<"$version" || die "$IMAGE is not the pinned commit ${LLAMA_CPP_COMMIT:0:7}: $version"
podman run --rm \
  -v "$OUT/libggml-virtgpu.so:/opt/virtgpu-container/libggml-virtgpu.so:ro" \
  -e GGML_BACKEND_PATH=/opt/virtgpu-container/libggml-virtgpu.so \
  "$IMAGE" --list-devices 2>&1 | tee "$BACKEND/list-devices.txt" | sed 's/^/    /' || true
grep -q 'ggml-virtgpu' "$BACKEND/list-devices.txt" || die "$IMAGE did not load libggml-virtgpu.so"
log "backend: $OUT/libggml-virtgpu.so ($(sha256_of "$OUT/libggml-virtgpu.so")), loaded by $IMAGE"
