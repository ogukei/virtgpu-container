# shellcheck shell=bash
# Shared definitions for the virtgpu CLI. Sourced by bin/virtgpu; do not execute.
set -euo pipefail

: "${VIRTGPU_BUNDLE:?}"
# --- state directory ------------------------------------------------------------------------
# dev Mac (sb-login sets HOME=/Users/agent/virtgpu, VIRTGPU_SANDBOX=dev): $HOME/state
# otherwise: ~/Library/Application Support/ggml-virt (phase 2). VIRTGPU_STATE overrides.
if [[ -n "${VIRTGPU_STATE:-}" ]]; then STATE="$(cd "$VIRTGPU_STATE" && pwd -P)"
elif [[ "${VIRTGPU_SANDBOX:-}" == "dev" ]]; then STATE="$HOME/state"
else STATE="$HOME/Library/Application Support/ggml-virt"; fi
KITDIR="$(dirname "$STATE")"              # /Users/agent/virtgpu on the dev Mac
RELEASES="${VIRTGPU_RELEASES:-$KITDIR/releases}"
MACHINE="$STATE/machine"; MODELS="$STATE/models"; SECRETS="$STATE/secrets"; LOGS="$STATE/log"; TMPD="$STATE/tmp"
mkdir -p "$MACHINE" "$MODELS" "$SECRETS" "$LOGS" "$TMPD"; chmod 700 "$STATE" "$MACHINE" "$SECRETS" 2>/dev/null || true
export TMPDIR="$TMPD"

GH_REPO="${VIRTGPU_GH_REPO:-ogukei/ggml-virt}"
PAT_FILE="$SECRETS/github-pat"

# bundle contents
BIN="$VIRTGPU_BUNDLE/bin"; LIB="$VIRTGPU_BUNDLE/lib"; SHARE="$VIRTGPU_BUNDLE/share"; PROFILES="$VIRTGPU_BUNDLE/profiles"
[[ -f "$VIRTGPU_BUNDLE/VERSIONS" ]] && source "$VIRTGPU_BUNDLE/VERSIONS"

# machine files
FCOS_RAW="$MACHINE/fcos.raw"; IGN="$MACHINE/ignition.json"; IGN_SOCK="$MACHINE/ignition.sock"
NET_SOCK="$MACHINE/net.sock"; GV_API_SOCK="$MACHINE/gvproxy.sock"; PODMAN_SOCK="$MACHINE/podman.sock"; KRUN_SOCK="$MACHINE/krunkit.sock"
SSH_KEY="$MACHINE/id_ed25519"; KNOWN_HOSTS="$MACHINE/known_hosts"; SSH_PORT_FILE="$MACHINE/ssh-port"
GV_TOKEN="$SECRETS/gvproxy-token"
VM_MAC="5a:94:ef:e4:0c:ee"       # gvproxy static DHCP lease -> 192.168.127.2 (cmd/gvproxy/config.go)
VM_IP="192.168.127.2"

log()  { printf '\033[1;34m[virtgpu]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[virtgpu]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[virtgpu]\033[0m %s\n' "$*" >&2; exit 1; }
sha256_of() { shasum -a 256 "$1" | cut -d' ' -f1; }
ssh_port() { cat "$SSH_PORT_FILE" 2>/dev/null || echo "${VIRTGPU_SSH_PORT:-2222}"; }
pid_alive() { [[ -f "$1" ]] && kill -0 "$(cat "$1")" 2>/dev/null; }

# Seatbelt wrapper for kit processes; always exec()s, so call it from a subshell or as the last
# command. VIRTGPU_NO_SANDBOX=1 disables (derivation / debugging).
# Per-process files (gvproxy.sb, krunkit.sb, ...) are fragments appended to kit.sb; SBPL's
# (import) only searches the system profile directory, so the combined profile is written to
# state/tmp at call time.
sandboxed() { # <profile-name> <command...>
  local name="$1"; shift
  local base="$PROFILES/kit.sb" frag="$PROFILES/$name" prof
  if [[ -n "${VIRTGPU_NO_SANDBOX:-}" || ! -f "$base" ]]; then exec "$@"; fi
  # Seatbelt cannot be nested (sandbox_apply: EPERM, measured on macOS 26.7). Inside the
  # development envelope (dev.sb, VIRTGPU_SANDBOX=dev) the envelope is the only sandbox and it
  # already contains everything kit.sb would grant; kit.sb is applied when virtgpu runs unsandboxed.
  cd "$STATE" || true   # kit processes must not depend on a cwd outside their profile
  if [[ "${VIRTGPU_SANDBOX:-}" == "dev" ]]; then exec "$@"; fi
  if [[ -f "$frag" || -n "${VIRTGPU_SB_EXTRA:-}" ]]; then
    prof="$TMPD/${name%.sb}.combined.sb"
    { cat "$base"; echo
      [[ -f "$frag" ]] && { echo ";; ---- fragment: $name"; grep -v '^(version\|^(import' "$frag"; }
      [[ -n "${VIRTGPU_SB_EXTRA:-}" ]] && { echo ";; ---- per-run additions (shares)"; echo "$VIRTGPU_SB_EXTRA"; }
    } > "$prof"
  else
    prof="$base"
  fi
  exec /usr/bin/sandbox-exec -f "$prof" -D "BUNDLE=$VIRTGPU_BUNDLE" -D "STATE=$STATE" -D "MODELS=$MODELS" "$@"
}

# Connecting the user's CLI. Nothing here is meant to be eval'ed in the user's shell: the kit
# either prints a path, runs the user's own CLI with DOCKER_HOST set, or asks the user's docker
# CLI to create a context (which docker writes into its own configuration).
cmd_socket() { echo "$PODMAN_SOCK"; }

user_cli() { # <docker|podman>
  command -v "$1" >/dev/null || die "$1 not found in PATH"
  echo "$1"
}
cmd_docker() { DOCKER_HOST="unix://$PODMAN_SOCK" CONTAINER_HOST="unix://$PODMAN_SOCK" "$(user_cli docker)" "$@"; }
cmd_podman() { CONTAINER_HOST="unix://$PODMAN_SOCK" DOCKER_HOST="unix://$PODMAN_SOCK" "$(user_cli podman)" "$@"; }

cmd_context() { # register the VM with the user's docker and/or podman CLI under the name ggml-virt
  local name="${1:-ggml-virt}" found=0
  if command -v docker >/dev/null; then
    found=1
    if docker context inspect "$name" >/dev/null 2>&1; then
      log "docker context '$name' exists: $(docker context inspect "$name" --format '{{.Endpoints.docker.Host}}')"
    else
      docker context create "$name" --description "ggml-virt VM (GPU via VirtGPU)" --docker "host=unix://$PODMAN_SOCK"
    fi
    log "docker: docker --context $name run --device /dev/dri ...   (or: docker context use $name)"
  fi
  if command -v podman >/dev/null; then
    found=1
    if podman system connection list --format '{{.Name}}' 2>/dev/null | grep -qx "$name"; then
      log "podman connection '$name' exists"
    else
      podman system connection add "$name" "unix://$PODMAN_SOCK"
    fi
    log "podman: podman --connection $name run --device /dev/dri ...   (or: podman system connection default $name)"
  fi
  [[ $found -eq 1 ]] || die "neither docker nor podman found in PATH"
}

cmd_logs() {
  local name="${1:-console}" f
  case "$name" in
    console) f="$LOGS/console.log";; apir-virgl) f="$LOGS/apir-virgl.log";; apir-ggml) f="$LOGS/apir-ggml.log";;
    gvproxy|krunkit|helper) f="$LOGS/$name.log";; *) f="$LOGS/$name";;
  esac
  [[ -f "$f" ]] || die "no such log: $f"
  tail -n "${LINES_:-50}" "$f"
}
