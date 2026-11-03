# shellcheck shell=bash
# virtgpu status: the few checks that save time when something is wrong.
cmd_status() {
  echo "bundle : $VIRTGPU_BUNDLE"
  echo "state  : $STATE"
  local p; for p in krunkit gvproxy forwarder helper; do
    if pid_alive "$p"; then echo "proc   : $p running (pid $(pid_of "$p"))"; else echo "proc   : $p stopped"; fi
  done
  for s in "$PODMAN_SOCK" "$NET_SOCK" "$GV_API_SOCK" "$KRUN_SOCK"; do
    printf 'socket : %-60s %s (len %d)\n' "$s" "$([[ -S "$s" ]] && echo present || echo absent)" "${#s}"
  done
  echo "ssh    : 127.0.0.1:$(ssh_port)"
  if [[ -S "$GV_API_SOCK" ]]; then
    echo "ports  : $(curl -s --unix-socket "$GV_API_SOCK" http://gvproxy/services/forwarder/all 2>/dev/null | grep -o '"local":"[^"]*","remote":"[^"]*"' | sed 's/"local":"//; s/","remote":"/ -> /; s/"$//' | tr '\n' ' ')"
  fi
  while read -r n d; do echo "share  : /mnt/$n <- $d (ro)"; done < <(read_shares)
  echo "sandbox: $(if [[ "${VIRTGPU_NO_SANDBOX:-}" == 1 ]]; then echo "DISABLED (VIRTGPU_NO_SANDBOX=1)"; elif [[ "${VIRTGPU_SANDBOX:-}" == dev ]] && in_sandbox; then echo "development envelope (kit processes inherit it)"; else echo "kit.sb per process"; fi)"
  echo "pins   : llama.cpp ${LLAMA_CPP_COMMIT:0:8}  virgl ${VIRGL_COMMIT:0:8}  libkrun ${LIBKRUN_TAG:-?}  krunkit ${KRUNKIT_TAG:-?}  FCOS ${FCOS_RELEASE:-?}"
  if [[ -n "${FCOS_RELEASE:-}" ]]; then
    local d="${FCOS_RELEASE%%.*}.$(echo "$FCOS_RELEASE" | cut -d. -f2)"; local ymd="${d#*.}"
    echo "fcos   : build date ${ymd:0:4}-${ymd:4:2}-${ymd:6:2} (Zincati disabled; bump the pin regularly)"
  fi
  if [[ -f "$VIRTGPU_BUNDLE/manifest.json" ]]; then
    local bad=0 rel want got
    while IFS= read -r line; do
      rel="$(echo "$line" | sed -n 's/^ *"\([^"]*\)": "\([0-9a-f]\{64\}\)".*/\1/p')"; want="$(echo "$line" | sed -n 's/^ *"[^"]*": "\([0-9a-f]\{64\}\)".*/\1/p')"
      [[ -n "$rel" && -f "$VIRTGPU_BUNDLE/$rel" ]] || continue
      got="$(sha256_of "$VIRTGPU_BUNDLE/$rel")"; [[ "$got" == "$want" ]] || { echo "manif  : MISMATCH $rel"; bad=1; }
    done < "$VIRTGPU_BUNDLE/manifest.json"
    [[ $bad -eq 0 ]] && echo "manif  : all files match manifest.json"
  else
    echo "manif  : no manifest.json (repo checkout?)"
  fi
  if command -v podman >/dev/null && [[ -S "$PODMAN_SOCK" ]]; then
    echo "podman : client $(podman --version | awk '{print $3}')  server $(CONTAINER_HOST=unix://$PODMAN_SOCK podman version --format '{{.Server.Version}}' 2>/dev/null || echo '?')"
  fi
}
