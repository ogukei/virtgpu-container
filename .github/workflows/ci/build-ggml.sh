#!/usr/bin/env bash
# Build the HOST side of llama.cpp at the pinned commit:
#   libggml-virtgpu-backend.dylib  loaded by virglrenderer (APIR) inside the krunkit process
#   libggml-metal.dylib            loaded by the backend; does the work on the GPU
source "$(dirname "$0")/common.sh"
require_macos

LLAMA_SRC="$SRC/llama.cpp"; LLAMA_BUILD="$BUILD/ggml"
# the cached checkout carries the previous run's patches: drop them before moving to the commit
[[ -d "$LLAMA_SRC/.git" ]] && git -C "$LLAMA_SRC" reset --quiet --hard
checkout_ref "$LLAMA_SRC" "$LLAMA_CPP_REPO" "master" "$LLAMA_CPP_COMMIT"
# .github/workflows/ci/patches/llama.cpp: changes not upstream; see each patch's message. The
# guest frontend is built from the same patched source (guest/backend.Containerfile).
for p in "$ROOT"/.github/workflows/ci/patches/llama.cpp/*.patch; do
  git -C "$LLAMA_SRC" apply "$p" || die "patch does not apply: $p"
  log "llama.cpp patch: $(basename "$p")"
done

# GGML_VIRTGPU=ON + GGML_VIRTGPU_BACKEND=ONLY -> host-side APIR backend only (no guest frontend)
# GGML_METAL_EMBED_LIBRARY=ON -> metallib embedded (inside krunkit there is no default.metallib nearby)
# GGML_NATIVE=OFF -> reproducible; BUILD_SHARED_LIBS=ON -> each backend is its own dylib (dlopen by path)
cmake -S "$LLAMA_SRC" -B "$LLAMA_BUILD" -G Ninja \
  -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_OSX_DEPLOYMENT_TARGET="$MACOS_MIN" \
  -DBUILD_SHARED_LIBS=ON \
  -DGGML_NATIVE=OFF \
  -DGGML_METAL=ON \
  -DGGML_METAL_EMBED_LIBRARY=ON \
  -DGGML_VIRTGPU=ON \
  -DGGML_VIRTGPU_BACKEND=ONLY \
  -DLLAMA_CURL=OFF \
  -DLLAMA_OPENSSL=OFF \
  -DLLAMA_BUILD_TESTS=OFF \
  -DLLAMA_BUILD_EXAMPLES=OFF \
  -DLLAMA_BUILD_TOOLS=ON \
  -DLLAMA_BUILD_SERVER=OFF

cmake --build "$LLAMA_BUILD" --parallel "$JOBS" --target ggml-virtgpu-backend ggml-metal

# venus_hw.h is only fetched for the guest frontend (not built here); that build checks its hash
# (guest/backend.Containerfile). If a backend-only build ever fetches it, check it too.
VENUS_HW="$(find "$LLAMA_SRC/ggml/src/ggml-virtgpu" "$LLAMA_BUILD" -name venus_hw.h -print -quit 2>/dev/null || true)"
[[ -z "$VENUS_HW" ]] || sha256_check "$VENUS_HW" "$VENUS_HW_H_SHA256"

for f in libggml-virtgpu-backend.dylib libggml-metal.dylib libggml-base.dylib; do
  [[ -e "$LLAMA_BUILD/bin/$f" ]] || die "expected build output missing: $LLAMA_BUILD/bin/$f"
done
install -d "$STAGING/lib"
cp "$LLAMA_BUILD"/bin/libggml*.dylib "$STAGING/lib/"
log "ggml host build OK"
otool -L "$STAGING/lib/libggml-metal.dylib" | sed 's/^/    /' | head -8
