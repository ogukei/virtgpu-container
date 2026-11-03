#!/usr/bin/env bash
# Run llama-server (Qwen3.8-27B) in the VirtGPU container, OpenAI-compatible API on :8080.
#   ./serve.sh            start (detached)
#   ./serve.sh --fg       start in foreground (see logs live)
#   ./serve.sh --stop
#   ./serve.sh --logs
#   VISION=1 ./serve.sh   also load the mmproj projector (images/video)
source "$(dirname "$0")/../host/env.sh"
export CONTAINERS_MACHINE_PROVIDER=libkrun

NAME="qwen38"
PORT="${PORT:-8080}"
CTX="${CTX:-32768}"
MODEL_ENV="$MODELS_DIR/qwen3.8-27b/kit.env"

case "${1:-}" in
  --stop) podman rm -f "$NAME" >/dev/null 2>&1 && log "stopped" || warn "not running"; exit 0;;
  --logs) exec podman logs -f "$NAME";;
esac

[[ -f "$MODEL_ENV" ]] || die "no model: run models/get-qwen3.8-27b.sh first"
source "$MODEL_ENV"
[[ -f "$MODEL_GGUF" ]] || die "model file missing: $MODEL_GGUF"

ARGS=(
  -m "$MODEL_GGUF"
  --ctx-size "$CTX"
  --n-gpu-layers 99
  --jinja                 # Qwen3.8 needs its chat template applied
  --cache-type-k q8_0     # halves KV; Qwen3.8's hybrid layers already keep KV small
  --host 0.0.0.0 --port "$PORT"
  --threads "$MACHINE_CPUS"
  --metrics
)
if [[ "${VISION:-0}" == "1" ]]; then
  [[ -f "$MMPROJ_GGUF" ]] || die "mmproj missing"
  ARGS+=(--mmproj "$MMPROJ_GGUF")
fi

# --device /dev/dri        : the virtio-gpu render node the frontend talks to
# --security-opt label=disable, --cgroupns host, --user root : per upstream VirtGPU test recipe
# the models dir is bind-mounted from the host through the machine (same path both sides)
PODMAN_ARGS=(
  --name "$NAME" --rm
  --device /dev/dri
  --security-opt label=disable
  --cgroupns host
  --user root:root
  -v "$MODELS_DIR:$MODELS_DIR:ro"
  -p "$PORT:$PORT"
)

podman rm -f "$NAME" >/dev/null 2>&1 || true
if [[ "${1:-}" == "--fg" ]]; then
  exec podman run -it "${PODMAN_ARGS[@]}" "$GUEST_IMAGE_TAG" "${ARGS[@]}"
fi

podman run -d "${PODMAN_ARGS[@]}" "$GUEST_IMAGE_TAG" "${ARGS[@]}" >/dev/null
log "started '$NAME'. Waiting for the model to load..."
for _ in $(seq 1 120); do
  if curl -fs "http://127.0.0.1:$PORT/health" >/dev/null 2>&1; then
    log "ready: http://127.0.0.1:$PORT/v1   (podman logs -f $NAME)"
    log "from your laptop:  ssh -N -L $PORT:127.0.0.1:$PORT <mac-mini>   then point clients at http://127.0.0.1:$PORT/v1"
    exit 0
  fi
  sleep 2
done
warn "server not healthy after 240s; showing logs:"
podman logs --tail 40 "$NAME"
