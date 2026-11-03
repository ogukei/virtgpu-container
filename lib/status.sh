# shellcheck shell=bash
# ggml-virt status: what is running, where the API is, published ports, shares, pins.
cmd_status() {
  echo "bundle : $VIRTGPU_BUNDLE"
  echo "state  : $STATE"
  local p; for p in krunkit gvproxy forwarder helper; do
    if pid_alive "$p"; then echo "proc   : $p running (pid $(pid_of "$p"))"; else echo "proc   : $p stopped"; fi
  done
  echo "api    : $(cmd_socket)$([[ -S "$PODMAN_SOCK" ]] || echo '  (not available: ggml-virt up)')"
  if [[ -S "$GV_API_SOCK" ]]; then
    echo "ports  : $(/usr/bin/curl -s --unix-socket "$GV_API_SOCK" http://gvproxy/services/forwarder/all 2>/dev/null | grep -o '"local":"[^"]*","remote":"[^"]*"' | sed 's/"local":"//; s/","remote":"/ -> /; s/"$//' | tr '\n' ' ')"
  fi
  local n d; while read -r n d; do echo "share  : /mnt/$n <- $d (ro)"; done < <(read_shares)
  echo "pins   : llama.cpp ${LLAMA_CPP_COMMIT:0:8}  virgl ${VIRGL_COMMIT:0:8}  libkrun ${LIBKRUN_TAG:-?}  krunkit ${KRUNKIT_TAG:-?}  FCOS ${FCOS_RELEASE:-?}"
  echo "sandbox: kit.sb per process (profiles in $PROFILES_OUT)"
}
