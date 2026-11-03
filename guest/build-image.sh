#!/usr/bin/env bash
# Build the guest image inside the podman machine, pinned to the same llama.cpp commit as the host.
source "$(dirname "$0")/../host/env.sh"
export CONTAINERS_MACHINE_PROVIDER=libkrun

podman machine inspect "$MACHINE_NAME" --format '{{.State}}' 2>/dev/null | grep -q running \
  || die "machine $MACHINE_NAME is not running (host/40-podman-machine.sh)"

JOBS="${JOBS:-$MACHINE_CPUS}"
log "building $GUEST_IMAGE_TAG (llama.cpp @ ${LLAMA_CPP_COMMIT:0:8}, jobs=$JOBS) — ~10-20 min on 4 vCPU"
podman build \
  --file "$KIT_ROOT/guest/Containerfile" \
  --build-arg GUEST_BASE_IMAGE="$GUEST_BASE_IMAGE" \
  --build-arg LLAMA_CPP_REPO="$LLAMA_CPP_REPO" \
  --build-arg LLAMA_CPP_COMMIT="$LLAMA_CPP_COMMIT" \
  --build-arg JOBS="$JOBS" \
  --tag "$GUEST_IMAGE_TAG" \
  --tag "localhost/llama-cpp.virtgpu:latest" \
  "$KIT_ROOT/guest" 2>&1 | tee "$KIT_LOG/guest-build.log"

log "image built. Commit inside image: $(podman run --rm --entrypoint cat "$GUEST_IMAGE_TAG" /opt/llama.cpp/COMMIT)"
log "host commit:                      $(git -C "$LLAMA_SRC" rev-parse HEAD)"
log "smoke test (device list; expect a 'ggml-virtgpu' / APIR device, not only CPU):"
podman run --rm --device /dev/dri --security-opt label=disable --entrypoint llama-bench "$GUEST_IMAGE_TAG" --list-devices 2>&1 | sed 's/^/    /' || true
