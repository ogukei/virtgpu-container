#!/usr/bin/env bash
# Build the HOST side of llama.cpp:
#   - libggml-virtgpu-backend.dylib  (loaded by virglrenderer inside the krunkit process)
#   - libggml-metal.dylib            (loaded by the above; does the real work on the GPU)
#   - llama-bench / llama-server     (native, for the bare-metal baseline)
# Pinned to $LLAMA_CPP_COMMIT so it matches the guest image byte-for-byte.
source "$(dirname "$0")/../lib/env.sh"
require_macos

checkout_ref "$LLAMA_SRC" "$LLAMA_CPP_REPO" "master" "$LLAMA_CPP_COMMIT"

# Notes on flags:
#  GGML_VIRTGPU=ON + GGML_VIRTGPU_BACKEND=ONLY  -> build only the host-side APIR backend, not the guest frontend
#  GGML_METAL=ON                                -> the backend the host will load
#  GGML_METAL_EMBED_LIBRARY=ON (default w/ Metal) -> metallib embedded in the dylib. Important: inside krunkit
#                                                  there is no llama.cpp executable next to which to find
#                                                  default.metallib, so it must be embedded.
#  GGML_NATIVE=OFF                              -> reproducible, per upstream docs
#  BUILD_SHARED_LIBS=ON                         -> each backend is its own dylib (needed for dlopen by path)
cmake -S "$LLAMA_SRC" -B "$LLAMA_MAC_BUILD" \
  -DCMAKE_BUILD_TYPE=Release \
  -DBUILD_SHARED_LIBS=ON \
  -DGGML_NATIVE=OFF \
  -DGGML_METAL=ON \
  -DGGML_METAL_EMBED_LIBRARY=ON \
  -DGGML_VIRTGPU=ON \
  -DGGML_VIRTGPU_BACKEND=ONLY \
  -DLLAMA_CURL=ON \
  -DLLAMA_BUILD_TESTS=OFF \
  -DLLAMA_BUILD_EXAMPLES=OFF \
  -DLLAMA_BUILD_TOOLS=ON \
  -DLLAMA_BUILD_SERVER=ON \
  2>&1 | tee "$KIT_LOG/llama-host-configure.log"

cmake --build "$LLAMA_MAC_BUILD" --parallel "$(sysctl -n hw.ncpu)" \
  --target ggml-virtgpu-backend ggml-metal llama-bench llama-server llama-cli \
  2>&1 | tee "$KIT_LOG/llama-host-build.log"

BACKEND_DYLIB="$LLAMA_MAC_BUILD/bin/libggml-virtgpu-backend.dylib"
METAL_DYLIB="$LLAMA_MAC_BUILD/bin/libggml-metal.dylib"
for f in "$BACKEND_DYLIB" "$METAL_DYLIB" "$LLAMA_MAC_BUILD/bin/llama-bench"; do
  [[ -e "$f" ]] || die "expected build output missing: $f"
done

# Ad-hoc sign so the hardened krunkit process accepts them (library validation is disabled
# in krunkit's entitlements, but unsigned Mach-O can still be refused by dyld on recent macOS).
codesign --force -s - "$BACKEND_DYLIB" "$METAL_DYLIB" "$LLAMA_MAC_BUILD"/bin/libggml*.dylib "$LLAMA_MAC_BUILD"/bin/libllama*.dylib 2>/dev/null || true

log "host build OK"
log "  backend: $BACKEND_DYLIB"
log "  metal:   $METAL_DYLIB"
otool -L "$METAL_DYLIB" | sed 's/^/    /' | head -8
