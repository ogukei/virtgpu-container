# shellcheck shell=bash
# Shared definitions for the ggml-virt CLI. Sourced by bin/ggml-virt; do not execute.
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
#   written only by this CLI (unsandboxed)  : machine/ secrets/ releases/ models/ current
#   writable by the sandboxed kit processes  : run/ log/ disk/ tmp/
MACHINE="$STATE/machine"; SECRETS="$STATE/secrets"; MODELS="$STATE/models"
RUN="$STATE/run"; LOGS="$STATE/log"; DISK="$STATE/disk"; TMPD="$STATE/tmp"
PROFILES_OUT="$MACHINE/profiles"
if [[ "${VIRTGPU_SANDBOX:-}" == "dev" ]]; then RELEASES="${VIRTGPU_RELEASES:-$HOME/releases}"; CURRENT="$HOME/current"
else RELEASES="${VIRTGPU_RELEASES:-$STATE/releases}"; CURRENT="$STATE/current"; fi
if [[ -z "${VIRTGPU_INNER:-}" ]]; then
  for d in "$MACHINE" "$SECRETS" "$MODELS" "$RUN" "$LOGS" "$DISK" "$TMPD" "$PROFILES_OUT"; do [[ -d "$d" ]] || mkdir -p "$d"; done
  chmod 700 "$STATE" "$MACHINE" "$SECRETS" "$RUN" 2>/dev/null || true
fi

GH_REPO="${VIRTGPU_GH_REPO:-ogukei/ggml-virt}"
PAT_FILE="$SECRETS/github-pat"

# bundle contents
BIN="$VIRTGPU_BUNDLE/bin"; LIB="$VIRTGPU_BUNDLE/lib"; SHARE="$VIRTGPU_BUNDLE/share"; PROFILES="$VIRTGPU_BUNDLE/profiles"
[[ -f "$VIRTGPU_BUNDLE/VERSIONS" ]] && source "$VIRTGPU_BUNDLE/VERSIONS"

# machine files (CLI-owned)
IGN="$MACHINE/ignition.json"; SSH_KEY="$SECRETS/id_ed25519"; KNOWN_HOSTS="$MACHINE/known_hosts"
SSH_PORT_FILE="$MACHINE/ssh-port"; SHARES_FILE="$MACHINE/shares"; FIRSTBOOT_MARK="$MACHINE/.ignition-pending"
GV_TOKEN="$SECRETS/gvproxy-token"
# kit-writable files
FCOS_RAW="$DISK/fcos.raw"
IGN_SOCK="$RUN/ignition.sock"; NET_SOCK="$RUN/net.sock"; GV_API_SOCK="$RUN/gvproxy.sock"
PODMAN_SOCK="$RUN/podman.sock"; KRUN_SOCK="$RUN/krunkit.sock"
VM_MAC="5a:94:ef:e4:0c:ee"       # gvproxy's static DHCP lease -> 192.168.127.2 (cmd/gvproxy/config.go)
VM_IP="192.168.127.2"

sha256_of() { /usr/bin/shasum -a 256 "$1" | cut -d' ' -f1; }
ssh_port() { cat "$SSH_PORT_FILE" 2>/dev/null || echo "${VIRTGPU_SSH_PORT:-2222}"; }
# guest-controlled text never reaches the terminal raw
sanitize() { LC_ALL=C tr -cd '\11\12\15\40-\176'; }

# --- pid files (CLI-owned): a pid counts only if it still runs the expected kit binary -------
pid_of() { cat "$MACHINE/$1.pid" 2>/dev/null; }
pid_alive() { # <name> ; name = krunkit | gvproxy | helper | forwarder
  local pid bin; pid="$(pid_of "$1")"; [[ -n "$pid" ]] || return 1
  case "$1" in helper|forwarder) bin="$BIN/virtgpu-helper";; *) bin="$BIN/$1";; esac
  kill -0 "$pid" 2>/dev/null || return 1
  # inside the development envelope `ps` cannot run (and the pid files are the CLI's own anyway)
  if in_sandbox; then return 0; fi
  ps -o command= -p "$pid" 2>/dev/null | grep -qF "$bin"
}
kill_pid() { # <name> [signal]
  local pid; pid_alive "$1" || { rm -f "${MACHINE:?}/$1.pid"; return 0; }
  pid="$(pid_of "$1")"; kill "-${2:-TERM}" "$pid" 2>/dev/null || true
}

# --- sandbox -------------------------------------------------------------------------------
# Are we already inside a Seatbelt sandbox (the development envelope)? Nesting is impossible,
# so applying any profile fails with EPERM; that failure is the test.
in_sandbox() {
  if [[ -z "${IN_SANDBOX_CACHED:-}" ]]; then
    if /usr/bin/sandbox-exec -p '(version 1)(allow default)' /usr/bin/true 2>/dev/null; then IN_SANDBOX_CACHED=0; else IN_SANDBOX_CACHED=1; fi
  fi
  [[ "$IN_SANDBOX_CACHED" == 1 ]]
}

# Write the profile for <name>: kit.sb + the per-process fragment + lines computed per run
# (directory entries on the way to the state and bundle dirs, read-only shares for krunkit).
# Written into machine/profiles (CLI-owned), never under a kit-writable directory.
profile_for() { # <name> -> path
  local name="$1" out frag d
  out="$PROFILES_OUT/$name"; frag="$PROFILES/$name"
  [[ -f "$PROFILES/kit.sb" ]] || die "sandbox profile missing: $PROFILES/kit.sb"
  {
    cat "$PROFILES/kit.sb"
    echo; echo ";; ---- directory entries on the way to the state and bundle directories (names only)"
    for d in $(ancestors "$STATE") $(ancestors "$VIRTGPU_BUNDLE"); do printf '(allow file-read* file-read-metadata (literal "%s"))\n' "$d"; done
    if [[ -f "$frag" ]]; then echo; echo ";; ---- fragment: $name"; grep -v '^(version\|^(import' "$frag"; fi
    if [[ "$name" == krunkit.sb || "$name" == llama-bench.sb ]]; then echo; echo ";; ---- read-only shares"; share_profile_lines; fi
  } > "$out"
  echo "$out"
}
ancestors() { # print the ancestor directories of <path> below "/" (e.g. /Users /Users/me ...), never "/"
  local p="$1"; p="${p%/*}"
  while [[ -n "$p" && "$p" != "/" ]]; do echo "$p"; p="${p%/*}"; done
}

# sandboxed <profile-name> <function> [args...]
# Re-enter this CLI under sandbox-exec and run <function> there: the whole function body (its
# log redirection, helper commands and the final exec of the kit binary) lives inside the
# sandbox. Returns only if the sandbox cannot be applied.
sandboxed() {
  local name="$1"; shift
  export VIRTGPU_INNER=1
  if [[ -n "${VIRTGPU_NO_SANDBOX:-}" ]]; then
    warn "VIRTGPU_NO_SANDBOX set: starting $1 without a sandbox"
    exec "$VIRTGPU_CLI" --run "$@"
  fi
  if in_sandbox; then   # development envelope: this session is already sandboxed, nesting is impossible
    exec "$VIRTGPU_CLI" --run "$@"
  fi
  exec /usr/bin/sandbox-exec -f "$(profile_for "$name")" \
    -D "BUNDLE=$VIRTGPU_BUNDLE" -D "STATE=$STATE" -D "MODELS=$MODELS" \
    "$VIRTGPU_CLI" --run "$@"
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
    console|apir-virgl|apir-ggml|gvproxy|krunkit|krunkit.stderr|helper|forwarder|up) f="$LOGS/$name.log";;
    *) die "logs: one of console apir-virgl apir-ggml gvproxy krunkit krunkit.stderr helper forwarder up";;
  esac
  [[ -f "$f" ]] || die "no such log yet: $f"
  tail -n "${LINES_:-50}" "$f" | sanitize
}
