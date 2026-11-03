# shellcheck shell=bash
# virtgpu up / down / reset / ssh. Starts gvproxy, the Ignition helper (first boot) and krunkit
# directly (no podman machine). Reference for the Ignition content: podman's
# pkg/machine/ignition (linger + user podman.socket, Zincati off, virtiofs with nfs_t context).

require_bundle() {
  for b in krunkit gvproxy virtgpu-helper; do [[ -x "$BIN/$b" ]] || die "bundle incomplete: $BIN/$b (ggml-virt fetch <tag>)"; done
  [[ -f "$SHARE/krunkit/KRUN_EFI.silent.fd" ]] || die "firmware missing: $SHARE/krunkit/KRUN_EFI.silent.fd"
  [[ -f "$LIB/libggml-virtgpu-backend.dylib" && -f "$LIB/libggml-metal.dylib" ]] || die "ggml dylibs missing in $LIB"
}

# libkrun's unixgram backend derives a second socket name from net.sock; keep well under the
# 104-byte sun_path limit (issue #689 used to kill the vCPU thread silently).
check_socket_paths() {
  local p
  for p in "$NET_SOCK" "$GV_API_SOCK" "$PODMAN_SOCK" "$KRUN_SOCK" "$IGN_SOCK"; do
    (( ${#p} < 90 )) || die "socket path too long (${#p} >= 90): $p — move the state dir to a shorter path"
  done
}

ensure_identity() {
  if [[ ! -f "$SSH_KEY" ]]; then
    ssh-keygen -q -t ed25519 -N '' -C "virtgpu-machine" -f "$SSH_KEY"
    chmod 600 "$SSH_KEY"
  fi
  if [[ ! -f "$GV_TOKEN" ]]; then
    (umask 077; head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n' > "$GV_TOKEN")
  fi
  [[ -f "$SSH_PORT_FILE" ]] || echo "${VIRTGPU_SSH_PORT:-2222}" > "$SSH_PORT_FILE"
}

write_ignition() {
  local pub; pub="$(cat "$SSH_KEY.pub")"
  local mount_unit="[Unit]\nDescription=models (virtiofs, read-only)\n[Mount]\nWhat=models\nWhere=/var/mnt/models\nType=virtiofs\nOptions=ro,context=\\\"system_u:object_r:nfs_t:s0\\\"\n[Install]\nWantedBy=local-fs.target\n"
  cat > "$IGN" <<JSON
{
  "ignition": {"version": "3.4.0"},
  "passwd": {"users": [{"name": "core", "sshAuthorizedKeys": ["$pub"]}]},
  "storage": {
    "files": [
      {"path": "/etc/hostname", "mode": 420, "overwrite": true, "contents": {"source": "data:,ggml-virt"}},
      {"path": "/var/lib/systemd/linger/core", "mode": 420, "overwrite": true, "contents": {"source": "data:,"}}
    ],
    "links": [
      {"path": "/etc/systemd/user/sockets.target.wants/podman.socket", "target": "/usr/lib/systemd/user/podman.socket", "overwrite": true, "hard": false}
    ]
  },
  "systemd": {"units": [
    {"name": "zincati.service", "enabled": false},
    {"name": "var-mnt-models.mount", "enabled": true, "contents": "$mount_unit"}
  ]}
}
JSON
  chmod 600 "$IGN"
}

FIRSTBOOT_MARK="$MACHINE/.ignition-pending"   # exists from disk preparation until the first successful boot
SHARES_FILE="$MACHINE/shares"                  # "<name> <dir>" per line; shown in the VM at /mnt/<name> (read-only)

# `virtgpu up --share DIR[:NAME]` adds a read-only virtiofs share of DIR, visible in the VM at
# /mnt/NAME (FCOS's root is immutable, so the Mac path cannot be mirrored). Persisted across ups.
add_share() { # DIR[:NAME]
  local spec="$1" dir name
  dir="${spec%%:*}"; name="${spec#*:}"; [[ "$name" == "$spec" ]] && name="$(basename "$dir")"
  dir="$(cd "$dir" 2>/dev/null && pwd -P)" || die "share: not a directory: ${spec%%:*}"
  [[ "$name" =~ ^[A-Za-z0-9_.-]+$ ]] || die "share: bad name '$name' (use letters, digits, . _ -)"
  [[ "$name" != "models" ]] || die "share: 'models' is the kit's own share"
  touch "$SHARES_FILE"; grep -v "^$name " "$SHARES_FILE" > "$SHARES_FILE.tmp" || true
  echo "$name $dir" >> "$SHARES_FILE.tmp"; mv "$SHARES_FILE.tmp" "$SHARES_FILE"
  log "share: /mnt/$name -> $dir (read-only)"
}
share_devices() { # prints --device args for the extra shares
  [[ -f "$SHARES_FILE" ]] || return 0
  local name dir; while read -r name dir; do [[ -d "$dir" ]] && printf -- '--device\nvirtio-fs,sharedDir=%s,mountTag=share-%s\n' "$dir" "$name"; done < "$SHARES_FILE"
}
share_profile_lines() { # read-only access for krunkit to the shared directories
  [[ -f "$SHARES_FILE" ]] || return 0
  local name dir; while read -r name dir; do [[ -d "$dir" ]] && printf '(allow file-read* file-read-metadata (subpath "%s"))\n' "$dir"; done < "$SHARES_FILE"
}
guest_mount_shares() {
  [[ -f "$SHARES_FILE" ]] || return 0
  local name dir; while read -r name dir; do
    [[ -d "$dir" ]] || { warn "share $name: $dir is gone, skipped"; continue; }
    vm_ssh "sudo mkdir -p /var/mnt/$name && sudo mount -t virtiofs -o ro,context=\"system_u:object_r:nfs_t:s0\" share-$name /var/mnt/$name" >/dev/null 2>&1 \
      && log "guest: /mnt/$name <- $dir (read-only)" || warn "guest: could not mount share $name"
  done < "$SHARES_FILE"
}

prepare_disk() {
  local gz="$MACHINE/fcos-$FCOS_RELEASE.raw.gz"
  [[ -f "$gz" ]] || die "FCOS image missing: $gz (ggml-virt fetch <tag>)"
  log "expanding FCOS $FCOS_RELEASE to $FCOS_RAW (${MACHINE_DISK_GIB} GiB sparse)"
  gzip -dc "$gz" > "$FCOS_RAW.part"
  dd if=/dev/null of="$FCOS_RAW.part" bs=1 count=0 seek=$(( MACHINE_DISK_GIB * 1024 * 1024 * 1024 )) 2>/dev/null
  mv "$FCOS_RAW.part" "$FCOS_RAW"
  : > "$FIRSTBOOT_MARK"
}

start_gvproxy() {
  rm -f "${NET_SOCK:?}" "${GV_API_SOCK:?}" "${PODMAN_SOCK:?}"
  sandboxed gvproxy.sb "$BIN/gvproxy" \
    --listen "unix://$GV_API_SOCK" \
    --listen-vfkit "unixgram://$NET_SOCK" \
    --pid-file "$MACHINE/gvproxy.real.pid" \
    --api-token-file "$GV_TOKEN" \
    --ssh-port "$(ssh_port)" \
    --forward-sock "$PODMAN_SOCK" --forward-dest /run/user/1000/podman/podman.sock \
    --forward-user core --forward-identity "$SSH_KEY" \
    >> "$LOGS/gvproxy.log" 2>&1 &
  echo $! > "$MACHINE/gvproxy.pid"
  local i; for i in $(seq 1 50); do [[ -S "$NET_SOCK" ]] && break; sleep 0.1; done
  [[ -S "$NET_SOCK" ]] || { tail -5 "$LOGS/gvproxy.log" >&2; die "gvproxy did not create $NET_SOCK"; }
  chmod 600 "$GV_API_SOCK" 2>/dev/null || true
}

start_helper() {
  ( exec >> "$LOGS/helper.log" 2>&1; sandboxed helper.sb "$BIN/virtgpu-helper" serve-ignition "$IGN_SOCK" "$IGN" ) &
  echo $! > "$MACHINE/helper.pid"
  local i; for i in $(seq 1 50); do [[ -S "$IGN_SOCK" ]] && break; sleep 0.1; done
  [[ -S "$IGN_SOCK" ]] || die "helper did not create $IGN_SOCK"
}

start_krunkit() { # <first-boot:0|1>
  local first="$1" extra=()
  [[ "$first" == 1 ]] && extra=(--device "virtio-vsock,port=1024,socketURL=$IGN_SOCK")
  local d; while IFS= read -r d; do [[ -n "$d" ]] && extra+=("$d"); done < <(share_devices)
  export VIRTGPU_SB_EXTRA="$(share_profile_lines)"   # appended to krunkit's combined profile
  rm -f "${KRUN_SOCK:?}"
  # APIR environment read by virglrenderer and libggml-virtgpu-backend inside krunkit
  # (llama.cpp docs/backend/VirtGPU/configuration.md). Transition mode: Venus capset -> APIR.
  (
    export VIRGL_APIR_BACKEND_LIBRARY="$LIB/libggml-virtgpu-backend.dylib"
    export VIRGL_ROUTE_VENUS_TO_APIR=1
    export APIR_LLAMA_CPP_GGML_LIBRARY_PATH="$LIB/libggml-metal.dylib"
    export APIR_LLAMA_CPP_GGML_LIBRARY_REG=ggml_backend_metal_reg
    export VIRGL_APIR_LOG_TO_FILE="$LOGS/apir-virgl.log"
    export APIR_LLAMA_CPP_LOG_TO_FILE="$LOGS/apir-ggml.log"
    exec >> "$LOGS/krunkit.stderr.log" 2>&1
    sandboxed krunkit.sb "$BIN/krunkit" \
      --cpus "$MACHINE_CPUS" --memory "$MACHINE_MEMORY_MIB" \
      --firmware-path "$SHARE/krunkit/KRUN_EFI.silent.fd" \
      --device "virtio-blk,path=$FCOS_RAW,format=raw" \
      --device "virtio-net,type=unixgram,path=$NET_SOCK,mac=$VM_MAC,offloading=on,vfkitMagic=on" \
      --device "virtio-fs,sharedDir=$MODELS,mountTag=models" \
      --device "virtio-serial,logFilePath=$LOGS/console.log" \
      ${extra[@]+"${extra[@]}"} \
      --restful-uri "unix://$KRUN_SOCK" \
      --log-file "$LOGS/krunkit.log" \
      --pidfile "$MACHINE/krunkit.pid"
  ) &
  echo $! > "$MACHINE/krunkit.wrapper.pid"
  unset VIRTGPU_SB_EXTRA
}

start_forwarder() {
  ( exec >> "$LOGS/forwarder.log" 2>&1; sandboxed forwarder.sb "$BIN/virtgpu-helper" port-forwarder "$PODMAN_SOCK" "$GV_API_SOCK" "$VM_IP" ) &
  echo $! > "$MACHINE/forwarder.pid"
}

# Load the release's guest image into the VM with whatever CLI the user has (no-op without one).
autoload_guest_image() {
  local archive="$VIRTGPU_BUNDLE/guest-image.oci.tar" cli tag="${GUEST_IMAGE_TAG:-}"
  [[ -f "$archive" && -n "$tag" ]] || return 0
  if command -v docker >/dev/null; then cli=docker; elif command -v podman >/dev/null; then cli=podman; else return 0; fi
  # already loaded from this release? (same commit tag, but a newer build carries a newer label)
  local want have; want="$(sed -n 's/.*"tag": *"\([^"]*\)".*/\1/p' "$VIRTGPU_BUNDLE/manifest.json" 2>/dev/null | head -1)"
  have="$(DOCKER_HOST="unix://$PODMAN_SOCK" CONTAINER_HOST="unix://$PODMAN_SOCK" "$cli" image inspect "$tag" --format '{{index .Config.Labels "org.ggml-virt.release"}}' 2>/dev/null || true)"
  if [[ -n "$have" && "$have" == "$want" ]]; then return 0; fi
  log "loading guest image $tag ($want) into the VM ($cli load)"
  DOCKER_HOST="unix://$PODMAN_SOCK" CONTAINER_HOST="unix://$PODMAN_SOCK" "$cli" load -i "$archive" >/dev/null 2>&1 || warn "could not load the guest image"
}

ssh_opts() { echo -i "$SSH_KEY" -o "UserKnownHostsFile=$KNOWN_HOSTS" -o StrictHostKeyChecking=accept-new -o IdentitiesOnly=yes -o ConnectTimeout=5 -o LogLevel=ERROR -p "$(ssh_port)"; }
vm_ssh() { ssh $(ssh_opts) "core@127.0.0.1" "$@"; }

wait_for_vm() {
  local i
  log "waiting for ssh on 127.0.0.1:$(ssh_port) (up to 240 s; console: ggml-virt logs console)"
  for i in $(seq 1 120); do
    if vm_ssh true 2>/dev/null; then log "VM is up"; return 0; fi
    if ! pid_alive "$MACHINE/krunkit.wrapper.pid"; then
      local f; for f in krunkit.stderr.log krunkit.log console.log; do [[ -f "$LOGS/$f" ]] && { echo "== $f"; tail -20 "$LOGS/$f"; } >&2; done
      cmd_down; die "krunkit exited"
    fi
    sleep 2
  done
  cmd_down; die "VM did not answer on ssh"
}

rotate_logs() { local l; for l in gvproxy krunkit krunkit.stderr helper forwarder console; do [[ -s "$LOGS/$l.log" ]] && mv -f "$LOGS/$l.log" "$LOGS/$l.log.1"; done; :; }

# The VM reaches the Internet through gvproxy's NAT, which also makes the Mac's own LAN addresses
# reachable (services bound to 0.0.0.0, e.g. sshd). Seatbelt cannot express "the host's IPs", so
# an nftables output filter in the guest drops them. Rootless containers cannot change it.
guest_block_host_ips() {
  local ips; ips="$(ifconfig 2>/dev/null | awk '/inet / && $2 != "127.0.0.1" && $2 !~ /^127\./ {print $2}' | paste -sd, -)"
  [[ -n "$ips" ]] || return 0
  vm_ssh "sudo nft -f - <<'NFT'
table inet virtgpu
delete table inet virtgpu
table inet virtgpu {
  chain output { type filter hook output priority 0; policy accept;
    ip daddr { $ips } counter drop
  }
}
NFT" >/dev/null 2>&1 && log "guest: host addresses blocked ($ips)" || warn "guest: could not install the nftables host-address filter"
}

cmd_up() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --share) [[ -n "${2:-}" ]] || die "--share needs DIR[:NAME]"; add_share "$2"; shift 2;;
      --share=*) add_share "${1#--share=}"; shift;;
      -h|--help) echo "usage: ggml-virt up [--share DIR[:NAME]]..."; return;;
      *) die "up: unknown option $1";;
    esac
  done
  require_bundle; check_socket_paths; ensure_identity
  if pid_alive "$MACHINE/krunkit.wrapper.pid"; then log "already running"; return; fi
  rotate_logs
  local first=0
  if [[ ! -f "$FCOS_RAW" ]]; then write_ignition; prepare_disk; rm -f "${KNOWN_HOSTS:?}"; fi
  [[ -f "$FIRSTBOOT_MARK" ]] && first=1   # disk prepared but never booted: serve Ignition (again)
  start_gvproxy
  [[ "$first" == 1 ]] && start_helper
  start_krunkit "$first"
  wait_for_vm
  guest_block_host_ips
  guest_mount_shares
  if [[ "$first" == 1 ]]; then stop_helper; rm -f "$FIRSTBOOT_MARK"; fi
  log "guest: $(vm_ssh 'echo "$(uname -r) $(ls /dev/dri 2>/dev/null | tr "\n" " ")"; ls -l /var/mnt/models | head -3; systemctl --user is-active podman.socket' 2>&1 | tr '\n' ' ')"
  local i; for i in $(seq 1 30); do [[ -S "$PODMAN_SOCK" ]] && break; sleep 1; done
  [[ -S "$PODMAN_SOCK" ]] || warn "podman.sock not forwarded yet (gvproxy log)"
  start_forwarder
  autoload_guest_image
  log "API: $(cmd_socket)"
  log "next: export DOCKER_HOST=\$(ggml-virt socket)   (or: docker context create ggml-virt --docker \"host=\$(ggml-virt socket)\")"
}

# the helper runs under a subshell (and, unsandboxed, under sandbox-exec): kill the whole group
stop_helper() {
  [[ -f "$MACHINE/helper.pid" ]] || return 0
  pkill -TERM -P "$(cat "$MACHINE/helper.pid")" 2>/dev/null || true
  kill "$(cat "$MACHINE/helper.pid")" 2>/dev/null || true
  pkill -TERM -u "$(id -u)" -f "virtgpu-helper serve-ignition $IGN_SOCK" 2>/dev/null || true
  rm -f "${MACHINE:?}/helper.pid"
}

# Ask the guest to power off cleanly before anything is killed: the VM's filesystem (and the
# rootless podman storage on it) must not see a dirty shutdown on every `down`.
guest_poweroff() {
  pid_alive "$MACHINE/krunkit.wrapper.pid" || return 0
  if vm_ssh -o ConnectTimeout=3 'sudo systemctl poweroff' >/dev/null 2>&1; then
    local i; for i in $(seq 1 30); do pid_alive "$MACHINE/krunkit.wrapper.pid" || { log "guest powered off"; return 0; }; sleep 1; done
    warn "guest did not power off within 30 s; stopping krunkit"
  fi
}

cmd_down() {
  local p
  guest_poweroff
  stop_helper
  for p in forwarder krunkit.wrapper gvproxy; do
    if pid_alive "$MACHINE/$p.pid"; then kill "$(cat "$MACHINE/$p.pid")" 2>/dev/null || true; fi
    rm -f "${MACHINE:?}/${p:?}.pid"
  done
  [[ -f "$MACHINE/krunkit.pid" ]] && { kill "$(cat "$MACHINE/krunkit.pid")" 2>/dev/null || true; rm -f "${MACHINE:?}/krunkit.pid"; }
  # fallback: anything of ours still attached to this machine's sockets (orphans from older runs)
  pkill -TERM -u "$(id -u)" -f "path=$NET_SOCK" 2>/dev/null || true
  pkill -TERM -u "$(id -u)" -f "listen-vfkit unixgram://$NET_SOCK" 2>/dev/null || true
  local i; for i in 1 2 3 4 5; do pgrep -u "$(id -u)" -f "$NET_SOCK" >/dev/null 2>&1 || break; sleep 1; done
  pkill -KILL -u "$(id -u)" -f "$NET_SOCK" 2>/dev/null || true
  rm -f "${NET_SOCK:?}" "${GV_API_SOCK:?}" "${PODMAN_SOCK:?}" "${KRUN_SOCK:?}" "${IGN_SOCK:?}"
  log "stopped"
}

cmd_reset() {
  cmd_down
  rm -f "${FCOS_RAW:?}" "${IGN:?}" "${KNOWN_HOSTS:?}" "$FIRSTBOOT_MARK"
  log "machine wiped (FCOS download, ssh key and gvproxy token kept); next 'ggml-virt up' re-runs Ignition"
}

cmd_ssh() { require_bundle >/dev/null 2>&1 || true; vm_ssh "$@"; }
