#!/bin/sh
# Entrypoint of the guest image: a hint when the GPU device was not passed in, then llama-server.
if [ ! -e /dev/dri/renderD128 ]; then
  echo "ggml-virt: /dev/dri is not available in this container, so GGML will fall back to the CPU." >&2
  echo "ggml-virt: start the container with --device /dev/dri (docker/podman run --device /dev/dri ...)." >&2
fi
case "${1:-}" in
  llama-*|/opt/llama.cpp/bin/*) exec "$@";;
  *) exec llama-server "$@";;
esac
