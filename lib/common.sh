# shellcheck shell=bash
# Shared definitions for the ggml-virt CLI (state layout, pid files, shares, logs). Sourced by
# bin/ggml-virt together with lib/sandbox.sh; do not execute.
set -euo pipefail

: "${VIRTGPU_BUNDLE:?}" "${VIRTGPU_CLI:?}"
[[ $EUID -ne 0 ]] || { echo "[ggml-virt] refusing to run as root" >&2; exit 1; }

log()  { printf '\033[1;34m[ggml-virt]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[ggml-virt]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[ggml-virt]\033[0m %s\n' "$*" >&2; exit 1; }

# --- state directory ------------------------------------------------------------------------
# normal account: ~/Library/Application Support/ggml-virt      (VIRTGPU_STATE overrides)
# development Mac (VIRTGPU_SANDBOX=dev set by sb-login, HOME=/Users/agent/virtgpu): $HOME/state
if [[ -n "${VIRTGPU_STATE:-}" ]]; then STATE="$VIRTGPU_STATE"
elif [[ "${VIRTGPU_SANDBOX:-}" == "dev" ]]; then STATE="$HOME/state"
else STATE="$HOME/Library/Application Support/ggml-virt"; fi
[[ "$STATE" == /* ]] || die "state directory must be an absolute path: $STATE"
case "$STATE" in /|"$HOME"|/Users|/Users/*/|/private/*|/tmp|/tmp/*) die "refusing to use $STATE as the state directory";; esac
[[ "$(echo "$STATE" | tr -cd / | wc -c)" -ge 3 ]] || die "state directory is too close to the root: $STATE"
# Inside a sandboxed re-entry (`ggml-virt --run`, VIRTGPU_INNER=1) the tree already exists and the
# parents are not writable: never try to create or chmod anything there.
[[ -n "${VIRTGPU_INNER:-}" || -d "$STATE" ]] || mkdir -p "$STATE"
STATE="$(cd "$STATE" && pwd -P)"

# Trust boundary inside the state directory (see profiles/kit.sb):
#   written only by this CLI (unsandboxed)  : machine/ secrets/ models/
#   writable by the sandboxed kit processes  : run/ log/ disk/ tmp/
MACHINE="$STATE/machine"; SECRETS="$STATE/secrets"; MODELS="$STATE/models"
RUN="$STATE/run"; LOGS="$STATE/log"; DISK="$STATE/disk"; TMPD="$STATE/tmp"
PROFILES_OUT="$MACHINE/profiles"
if [[ -z "${VIRTGPU_INNER:-}" ]]; then
  for d in "$MACHINE" "$SECRETS" "$MODELS" "$RUN" "$LOGS" "$DISK" "$TMPD" "$PROFILES_OUT"; do [[ -d "$d" ]] || mkdir -p "$d"; done
  chmod 700 "$STATE" "$MACHINE" "$SECRETS" "$RUN" 2>/dev/null || true
fi

# bundle contents
BIN="$VIRTGPU_BUNDLE/bin"; LIB="$VIRTGPU_BUNDLE/lib"; SHARE="$VIRTGPU_BUNDLE/share"; PROFILES="$VIRTGPU_BUNDLE/profiles"
[[ -f "$VIRTGPU_BUNDLE/VERSIONS" ]] && source "$VIRTGPU_BUNDLE/VERSIONS"

# machine files (CLI-owned)
IGN="$MACHINE/ignition.json"; SSH_KEY="$SECRETS/id_ed25519"; KNOWN_HOSTS="$MACHINE/known_hosts"
SHARES_FILE="$MACHINE/shares"; FIRSTBOOT_MARK="$MACHINE/.ignition-pending"
GV_TOKEN="$SECRETS/gvproxy-token"
# kit-writable files
FCOS_RAW="$DISK/fcos.raw"
IGN_SOCK="$RUN/ignition.sock"; SSH_VSOCK="$RUN/ssh-vsock.sock"; NET_SOCK="$RUN/net.sock"; GV_API_SOCK="$RUN/gvproxy.sock"
PODMAN_SOCK="$RUN/podman.sock"; KRUN_SOCK="$RUN/krunkit.sock"
VM_MAC="5a:94:ef:e4:0c:ee"       # gvproxy's static DHCP lease -> 192.168.127.2 (cmd/gvproxy/config.go)
VM_IP="192.168.127.2"

sha256_of() { /usr/bin/shasum -a 256 "$1" | cut -d' ' -f1; }
# guest-controlled text never reaches the terminal raw
sanitize() { LC_ALL=C tr -cd '\11\12\15\40-\176'; }

# --- pid files: a unit counts as alive only if (1) machine/<unit>.pid ("<pid> <boot time>", the
# $! recorded by the CLI at launch) names the current boot (a pid left over from before a reboot
# is never mistaken for a live unit), (2) run/<unit>.pid (the pid the unit wrote itself inside its
# sandbox) is the same pid, and (3) the pid still exists. No `ps`: it cannot run in a sandbox.
boot_time() { /usr/sbin/sysctl -n kern.boottime 2>/dev/null | sed -n 's/.*{ sec = \([0-9]*\),.*/\1/p'; }
pid_of() { cut -d' ' -f1 "$MACHINE/$1.pid" 2>/dev/null; }
pid_alive() { # <unit> ; unit = krunkit | gvproxy | helper | forwarder
  local pid boot inner
  [[ -f "$MACHINE/$1.pid" ]] || return 1
  read -r pid boot < "$MACHINE/$1.pid" || return 1
  [[ -n "$pid" && "$boot" == "$(boot_time)" ]] || return 1
  inner="$(cat "$RUN/$1.pid" 2>/dev/null)"; [[ "$inner" == "$pid" ]] || return 1
  kill -0 "$pid" 2>/dev/null
}
kill_pid() { # <unit> [signal]
  local pid; pid_alive "$1" || { rm -f "${MACHINE:?}/$1.pid"; return 0; }
  pid="$(pid_of "$1")"; kill "-${2:-TERM}" "$pid" 2>/dev/null || true
}

# ---- shares (CLI-owned file; validated on every read) ---------------------------------------
valid_share_name() { [[ "$1" =~ ^[A-Za-z0-9_.-]+$ && "$1" != "models" ]]; }
valid_share_dir() { [[ "$1" == /* && "$1" != *'"'* && "$1" != *,* && "$1" != *:* && -d "$1" ]]; }
read_shares() { # prints validated "<name> <dir>" lines
  [[ -f "$SHARES_FILE" ]] || return 0
  local name dir; while read -r name dir; do
    valid_share_name "$name" && valid_share_dir "$dir" && echo "$name $dir"
  done < "$SHARES_FILE"
}
share_profile_lines() { local name dir; while read -r name dir; do printf '(allow file-read* file-read-metadata (subpath "%s"))\n' "$dir"; done < <(read_shares); }

cmd_socket() { echo "unix://$PODMAN_SOCK"; }

cmd_logs() {
  local name="${1:-console}" f
  case "$name" in
    console|apir-virgl|apir-ggml|gvproxy|krunkit|krunkit.stderr|helper|forwarder) f="$LOGS/$name.log";;
    *) die "logs: one of console apir-virgl apir-ggml gvproxy krunkit krunkit.stderr helper forwarder";;
  esac
  [[ -f "$f" ]] || die "no such log yet: $f"
  tail -n "${LINES_:-50}" "$f" | sanitize
}
