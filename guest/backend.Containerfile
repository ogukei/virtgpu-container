# llama.cpp's GGML-VirtGPU frontend as a library of its own: libggml-virtgpu.so.
#
# llama.cpp built with GGML_BACKEND_DL loads its backends at run time, and loads the one named by
# GGML_BACKEND_PATH on top of those it ships. Given this library, it sees a "ggml-virtgpu" device
# and forwards every GGML operation over virtio-gpu to the host, where libggml-virtgpu-backend ->
# libggml-metal runs it on the Apple GPU. `virtgpu-container up` puts the library into the VM and
# has the VM's podman hand it to every container (src/cli/guest.rs), which is how the llama.cpp
# project's own images, unchanged, run on the GPU.
#
# It is built on the base the llama.cpp project builds its images on, so that it loads in them: a
# library built against a newer C library would not. At run time it needs libdrm, which those
# images have.
#
# Leave GGML_REMOTING_USE_APIR_CAPSET unset in containers: libkrun has no APIR capset routing yet,
# so the frontend must talk on the Venus capset and the host reroutes it
# (VIRGL_ROUTE_VENUS_TO_APIR=1). Once libkrun/krunkit ship APIR routing, set it and drop
# VIRGL_ROUTE_VENUS_TO_APIR on the host.
#
# Built by .github/workflows/ci/build-backend.sh, which passes the pins from ../VERSIONS. The
# pins have no defaults here: a build that was not given them stops instead of building some other
# llama.cpp with the check skipped.
ARG BACKEND_BASE_IMAGE
FROM ${BACKEND_BASE_IMAGE} AS build

ARG LLAMA_CPP_REPO
ARG LLAMA_CPP_COMMIT
ARG JOBS=4
# sha256 of venus_hw.h that the configure step downloads (no URL_HASH upstream)
ARG VENUS_HW_H_SHA256

RUN : "${LLAMA_CPP_REPO:?}" "${LLAMA_CPP_COMMIT:?}" "${VENUS_HW_H_SHA256:?}" \
 && apt-get update \
 && apt-get install -y --no-install-recommends \
      build-essential git cmake ninja-build pkg-config libdrm-dev ca-certificates \
 && rm -rf /var/lib/apt/lists/*

WORKDIR /opt/llama.cpp
RUN git clone --filter=blob:none "${LLAMA_CPP_REPO}" src \
 && git -C src fetch --quiet origin "${LLAMA_CPP_COMMIT}" \
 && git -C src checkout --quiet --detach "${LLAMA_CPP_COMMIT}"

# Changes to the frontend that are not upstream; see each patch's message. They come from
# .github/workflows/ci/patches/llama.cpp, which build-backend.sh hands over as the build context
# "patches". The host side (build-ggml.sh) is built without them.
COPY --from=patches . patches/
RUN for p in patches/*.patch; do git -C src apply "../$p" || exit 1; echo "llama.cpp patch: $(basename "$p")"; done

# Only the frontend is built. The configure step downloads venus_hw.h from gitlab.freedesktop.org
# (ExternalProject): network needed, and the header is checked against the pin. Its license text
# goes out with the library; llama.cpp's own is in the repository's licenses/.
RUN cmake -S src -B build -G Ninja \
      -DCMAKE_BUILD_TYPE=Release \
      -DGGML_NATIVE=OFF \
      -DGGML_BACKEND_DL=ON \
      -DGGML_VIRTGPU=ON \
      -DLLAMA_BUILD_TESTS=OFF \
      -DLLAMA_BUILD_EXAMPLES=OFF \
      -DLLAMA_BUILD_TOOLS=OFF \
      -DLLAMA_BUILD_SERVER=OFF \
 && cmake --build build --target ggml-virtgpu --parallel "${JOBS}" \
 && header="$(find src/ggml/src/ggml-virtgpu build -name venus_hw.h | head -1)" \
 && h="$(sha256sum "$header" | cut -d' ' -f1)" \
 && { [ "$h" = "${VENUS_HW_H_SHA256}" ] || { echo "venus_hw.h sha256 $h != ${VENUS_HW_H_SHA256}"; exit 1; }; } \
 && install -d /out \
 && cp "$(find build -name libggml-virtgpu.so | head -1)" /out/libggml-virtgpu.so \
 && sed -n '1,/\*\//p' "$header" > /out/virglrenderer-venus_hw.h.txt

# ---------------------------------------------------------------------------------------------
# `--output type=local` takes these two files out of the build.
FROM scratch
COPY --from=build /out/ /
