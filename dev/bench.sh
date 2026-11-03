#!/usr/bin/env bash
# dev/bench.sh <model.gguf> — developer tool, not part of the user CLI. Native llama-bench (host
# Metal) vs. the guest container through VirtGPU, same model, same llama.cpp commit; prints the
# ratio (awk, no python on a stock Mac). Needs the "devtools" overlay (llama-bench + libllama)
# extracted over the bundle: `ggml-virt fetch <tag>` does that on the development Mac.
#   VIRTGPU_BUNDLE=<bundle dir> dev/bench.sh <model.gguf>     (default: <kit>/current)
set -euo pipefail
VIRTGPU_BUNDLE="${VIRTGPU_BUNDLE:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../../current" 2>/dev/null && pwd -P || true)}"
[[ -d "${VIRTGPU_BUNDLE:-}" ]] || VIRTGPU_BUNDLE="${HOME}/current"
[[ -f "$VIRTGPU_BUNDLE/libexec/common.sh" ]] || { echo "bench: bundle not found (set VIRTGPU_BUNDLE)" >&2; exit 1; }
VIRTGPU_BUNDLE="$(cd "$VIRTGPU_BUNDLE" && pwd -P)"   # Seatbelt matches resolved paths: never pass the `current` symlink
export VIRTGPU_BUNDLE VIRTGPU_LIB="$VIRTGPU_BUNDLE/libexec" VIRTGPU_CLI="$VIRTGPU_BUNDLE/bin/ggml-virt"
source "$VIRTGPU_LIB/common.sh"
source "$VIRTGPU_LIB/sandbox.sh"
source "$VIRTGPU_LIB/machine.sh"
[[ -x "$BIN/llama-bench" ]] || die "devtools overlay missing: $BIN/llama-bench (ggml-virt fetch <tag> on the dev Mac)"
container_cli() {
  if command -v podman >/dev/null; then echo podman; elif command -v docker >/dev/null; then echo docker; else die "need podman or docker in PATH"; fi
}

ensure_guest_image() {
  local cli="$1" tag="${GUEST_IMAGE_TAG:-localhost/llama-cpp-virtgpu:latest}"
  if "$cli" image exists "$tag" 2>/dev/null || "$cli" image inspect "$tag" >/dev/null 2>&1; then return; fi
  local archive="$VIRTGPU_BUNDLE/guest-image.oci.tar"
  [[ -f "$archive" ]] || die "guest image archive missing: $archive (virtgpu fetch <tag>)"
  log "loading guest image into the VM ($cli load)"
  "$cli" load -i "$archive" >/dev/null
}

# Map a Mac path to where the VM sees it: the kit's models directory is /mnt/models, every
# `--share DIR[:NAME]` is /mnt/NAME.
vm_path_of() { # <mac-path>
  local p; p="$(cd "$(dirname "$1")" && pwd -P)/$(basename "$1")"
  if [[ "$p" == "$MODELS"/* ]]; then echo "/mnt/models/${p#"$MODELS"/}"; return; fi
  local name dir; while read -r name dir; do
    [[ "$p" == "$dir"/* ]] && { echo "/mnt/$name/${p#"$dir"/}"; return; }
  done < <(cat "$MACHINE/shares" 2>/dev/null)
  return 1
}

bench() {
  local gguf="${1:-}"; [[ -n "$gguf" ]] || gguf="$(ls "$MODELS"/*.gguf 2>/dev/null | head -1)"
  [[ -f "$gguf" ]] || die "usage: dev/bench.sh <model.gguf>  (under $MODELS or a --share directory)"
  local vm_gguf; vm_gguf="$(vm_path_of "$gguf")" || die "model must be under $MODELS or a directory given to 'virtgpu up --share'"
  local cli; cli="$(container_cli)"
  export CONTAINER_HOST="unix://$PODMAN_SOCK" DOCKER_HOST="unix://$PODMAN_SOCK"
  ensure_guest_image "$cli"
  local PP="${PP:-512}" TG="${TG:-128}" REPS="${REPS:-3}" out; out="$LOGS/bench-$(date +%Y%m%d-%H%M%S)"; mkdir -p "$out"
  local common=(-p "$PP" -n "$TG" -r "$REPS" -ngl 99 -o json)
  log "[1/2] native Metal: $BIN/llama-bench"
  # the native run under kit.sb + the llama-bench fragment (developer tool: sandbox-exec written out here)
  /usr/bin/sandbox-exec -f "$(profile_for llama-bench.sb)" -D "BUNDLE=$VIRTGPU_BUNDLE" -D "STATE=$STATE" -D "MODELS=$MODELS" \
    "$BIN/llama-bench" -m "$gguf" "${common[@]}" > "$out/native.json" 2> "$out/native.err" \
    || { tail -5 "$out/native.err" >&2; die "native bench failed (run from an unsandboxed shell: Seatbelt cannot be nested)"; }
  log "[2/2] VirtGPU (container -> host Metal) via $cli"
  "$cli" run --rm --device /dev/dri -v "$(dirname "$vm_gguf")":/models:ro --entrypoint llama-bench "${GUEST_IMAGE_TAG:-localhost/llama-cpp-virtgpu:latest}" \
    -m "/models/$(basename "$gguf")" "${common[@]}" > "$out/virtgpu.json" 2> "$out/virtgpu.err" || { tail -20 "$out/virtgpu.err" >&2; die "container bench failed"; }
  # crude but dependency-free: pull "avg_ts" values in order (pp then tg) from both files
  local nat vg; nat=($(grep -o '"avg_ts": *[0-9.]*' "$out/native.json" | awk '{print $2}')); vg=($(grep -o '"avg_ts": *[0-9.]*' "$out/virtgpu.json" | awk '{print $2}'))
  [[ ${#nat[@]} -gt 0 ]] || die "no native results in $out/native.json"
  printf '%-8s %14s %14s %8s\n' test native virtgpu ratio
  local i; for i in "${!nat[@]}"; do
    printf '%-8s %14.2f %14.2f %8.2f\n' "$([[ $i -eq 0 ]] && echo "pp$PP" || echo "tg$TG")" "${nat[$i]}" "${vg[$i]:-0}" "$(awk -v a="${nat[$i]}" -v b="${vg[$i]:-0}" 'BEGIN{printf "%.3f", (a>0)?b/a:0}')"
  done
  log "raw results: $out/"
}

bench "$@"
