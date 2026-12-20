# Image generation on the GPU: stable-diffusion.cpp, built for the GPU backend of this release
# of virtgpu-container.
#
# The GPU backend that the VM gives to a container is made for the ggml of one llama.cpp release,
# and what it sends to the Mac is ggml's own structures. stable-diffusion.cpp ships a ggml of its
# own. So it is built here against the ggml of that llama.cpp release instead, with backends
# loaded at run time (GGML_BACKEND_DL), which is how the VM's backend gets in.
FROM debian:trixie-slim AS build

RUN apt-get update \
    && apt-get install -y --no-install-recommends build-essential cmake git ca-certificates \
    && rm -rf /var/lib/apt/lists/*

# The tag that `virtgpu-container image-tag` prints, such as server-v1.1.1. Its last part is the
# llama.cpp release that this release of virtgpu-container is built for, which is the ggml to
# build against.
ARG LLAMA_CPP_TAG
# stable-diffusion.cpp master-1104-5dcfa79, the commit this example was tried with
ARG SD_CPP_COMMIT=5dcfa79801213f23e27b3e83617350ebb8ea93aa
# Compilers running at once. Some files of stable-diffusion.cpp take well over 1 GB each to
# compile and one takes more than 3 GB: the build needs a VM of 8 GiB (examples/README.md).
ARG BUILD_JOBS=2

WORKDIR /src
# The last part has to be a release such as v1.1.1 and nothing more. A moving tag such as
# `server` has none, and a suffix such as `~5` names another commit: either would build against
# some other ggml without a word.
RUN release="${LLAMA_CPP_TAG##*-}" \
    && case "$release" in \
        v[0-9]*.[0-9]*.[0-9]*) ;; \
        *) release="" ;; \
    esac \
    && case "$release" in \
        "" | *[!v0-9.]*) \
            echo "LLAMA_CPP_TAG does not end in a release: pass the tag that virtgpu-container image-tag prints" >&2; exit 1 ;; \
    esac \
    && git clone --filter=blob:none https://github.com/ggml-org/llama.cpp \
    && git -C llama.cpp checkout --quiet "refs/tags/${release}"
# llama.cpp's copy of ggml is configured on its own here. It then asks for ggml.pc.in, a file
# that only the ggml repository has; an empty one is enough, since nothing here uses pkg-config.
RUN : > llama.cpp/ggml/ggml.pc.in \
    && cmake -S llama.cpp/ggml -B build-ggml -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX=/opt/sd \
        -DBUILD_SHARED_LIBS=ON -DGGML_BACKEND_DL=ON -DGGML_NATIVE=OFF \
        -DGGML_BUILD_TESTS=OFF -DGGML_BUILD_EXAMPLES=OFF \
    && cmake --build build-ggml -j "$BUILD_JOBS" \
    && cmake --install build-ggml

RUN git clone --filter=blob:none https://github.com/leejet/stable-diffusion.cpp \
    && git -C stable-diffusion.cpp checkout --quiet "$SD_CPP_COMMIT"
# Two changes to stable-diffusion.cpp, without which it does not build against this ggml. Each
# patch says what it changes and why. If the source has moved on and one no longer applies, the
# build stops here.
COPY patches /src/patches
RUN for patch in /src/patches/*.patch; do \
        git -C stable-diffusion.cpp apply "$patch" || exit 1; \
    done
RUN cmake -S stable-diffusion.cpp -B build-sd -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX=/opt/sd \
        -DCMAKE_PREFIX_PATH=/opt/sd \
        -DSD_USE_SYSTEM_GGML=ON -DSD_USE_UPSTREAM_GGML=ON -DSD_GGML_SOURCE_DIR=/src/llama.cpp/ggml \
        -DSD_WEBP=OFF -DSD_WEBM=OFF \
    && cmake --build build-sd -j "$BUILD_JOBS" \
    && cp build-sd/bin/sd-cli /opt/sd/bin/

FROM debian:trixie-slim
# libdrm2 is what the GPU backend needs from the image; curl is for models.sh
RUN apt-get update \
    && apt-get install -y --no-install-recommends libdrm2 libgomp1 ca-certificates curl \
    && rm -rf /var/lib/apt/lists/*
COPY --from=build /opt/sd /opt/sd
COPY --chmod=755 models.sh /usr/local/bin/models
COPY --chmod=755 generate.sh /usr/local/bin/generate
ENV LD_LIBRARY_PATH=/opt/sd/lib PATH=/opt/sd/bin:$PATH
ENTRYPOINT ["sd-cli"]
