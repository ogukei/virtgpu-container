# shellcheck shell=bash
# virtgpu bench [gguf]: native llama-bench (host Metal) vs. the guest container through VirtGPU,
# same model, same llama.cpp commit. Prints both JSON results' paths; the ratio is computed from
# avg_ts with awk (no python on a stock Mac).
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

cmd_bench() {
  local gguf="${1:-}"; [[ -n "$gguf" ]] || gguf="$(ls "$MODELS"/*.gguf 2>/dev/null | head -1)"
  [[ -f "$gguf" ]] || die "usage: virtgpu bench <model.gguf>  (under $MODELS or a --share directory)"
  local vm_gguf; vm_gguf="$(vm_path_of "$gguf")" || die "model must be under $MODELS or a directory given to 'virtgpu up --share'"
  local cli; cli="$(container_cli)"
  export CONTAINER_HOST="unix://$PODMAN_SOCK" DOCKER_HOST="unix://$PODMAN_SOCK"
  ensure_guest_image "$cli"
  local PP="${PP:-512}" TG="${TG:-128}" REPS="${REPS:-3}" out; out="$LOGS/bench-$(date +%Y%m%d-%H%M%S)"; mkdir -p "$out"
  local common=(-p "$PP" -n "$TG" -r "$REPS" -ngl 99 -o json)
  log "[1/2] native Metal: $BIN/llama-bench"
  ( sandboxed llama-bench.sb "$BIN/llama-bench" -m "$gguf" "${common[@]}" ) > "$out/native.json" 2> "$out/native.err"
  log "[2/2] VirtGPU (container -> host Metal) via $cli"
  "$cli" run --rm --device /dev/dri -v "$(dirname "$vm_gguf")":/models:ro --entrypoint llama-bench "${GUEST_IMAGE_TAG:-localhost/llama-cpp-virtgpu:latest}" \
    -m "/models/$(basename "$gguf")" "${common[@]}" > "$out/virtgpu.json" 2> "$out/virtgpu.err" || { tail -20 "$out/virtgpu.err" >&2; die "container bench failed"; }
  # crude but dependency-free: pull "avg_ts" values in order (pp then tg) from both files
  local nat vg; nat=($(grep -o '"avg_ts": *[0-9.]*' "$out/native.json" | awk '{print $2}')); vg=($(grep -o '"avg_ts": *[0-9.]*' "$out/virtgpu.json" | awk '{print $2}'))
  printf '%-8s %14s %14s %8s\n' test native virtgpu ratio
  local i; for i in "${!nat[@]}"; do
    printf '%-8s %14.2f %14.2f %8.2f\n' "$([[ $i -eq 0 ]] && echo "pp$PP" || echo "tg$TG")" "${nat[$i]}" "${vg[$i]:-0}" "$(awk -v a="${nat[$i]}" -v b="${vg[$i]:-0}" 'BEGIN{printf "%.3f", (a>0)?b/a:0}')"
  done
  log "raw results: $out/"
}
