# shellcheck shell=bash
# ggml-virt up / down / reset / ssh and the sandboxed process bodies (start_*).
#
# Structure: cmd_up orchestrates from the unsandboxed CLI; every kit process is started with
#   launch <unit>   ->   ggml-virt start <unit>   ->   sandboxed <profile> start_<unit>   (bin/ggml-virt)
# which re-enters the CLI under sandbox-exec and runs the start_<unit> function there. Those
# functions redirect their own log and end with `exec` of the kit binary, so nothing they do
# (log files, helper commands) happens outside the sandbox.

# ---- ssh to the guest over vsock (krunkit proxies $SSH_VSOCK to the guest's vsock port 22, where
# systemd's ssh generator makes sshd listen). Independent of gvproxy, so `down` can always ask the
# guest to power off cleanly. Fixed options, never the user's ~/.ssh/config or agent.
SSH_OPTS=(-F /dev/null -i "$SSH_KEY" -o "UserKnownHostsFile=\"$KNOWN_HOSTS\"" -o StrictHostKeyChecking=accept-new
          -o IdentitiesOnly=yes -o IdentityAgent=none -o ForwardAgent=no -o ClearAllForwardings=yes
          -o PermitLocalCommand=no -o BatchMode=yes -o ConnectTimeout=5 -o LogLevel=ERROR)
# ssh runs ProxyCommand through a shell: quote the socket path (the default state directory has a space)
vm_ssh() { /usr/bin/ssh "${SSH_OPTS[@]}" -o "ProxyCommand=/usr/bin/nc -U $(printf %q "$SSH_VSOCK")" "core@ggml-virt" "$@"; }

require_bundle() {
  for b in krunkit gvproxy virtgpu-helper; do [[ -x "$BIN/$b" ]] || die "bundle incomplete: $BIN/$b"; done
  [[ -f "$SHARE/krunkit/KRUN_EFI.silent.fd" ]] || die "firmware missing: $SHARE/krunkit/KRUN_EFI.silent.fd"
  [[ -f "$LIB/libggml-virtgpu-backend.dylib" && -f "$LIB/libggml-metal.dylib" ]] || die "ggml dylibs missing in $LIB"
  [[ -f "$PROFILES/kit.sb" ]] || die "sandbox profile missing: $PROFILES/kit.sb"
}

# libkrun's unixgram backend derives a second socket name from net.sock; keep well under the
# 104-byte sun_path limit (issue #689 used to kill the vCPU thread silently).
check_socket_paths() {
  local p
  for p in "$NET_SOCK" "$GV_API_SOCK" "$PODMAN_SOCK" "$KRUN_SOCK" "$IGN_SOCK" "$SSH_VSOCK" "$TMPD/krun-net-99999-0.sock"; do
    (( ${#p} < 100 )) || die "socket path too long (${#p} >= 100): $p — set VIRTGPU_STATE to a shorter directory"
  done
}

ensure_identity() {
  if [[ ! -f "$SSH_KEY" ]]; then
    (umask 077; /usr/bin/ssh-keygen -q -t ed25519 -N '' -C "ggml-virt-machine" -f "$SSH_KEY")
  fi
  if [[ ! -f "$GV_TOKEN" ]]; then
    (umask 077; head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n' > "$GV_TOKEN")
  fi
  chmod 600 "$SSH_KEY" "$GV_TOKEN"
}

# ---- shares: `up --share DIR[:NAME]` / `--unshare NAME`; visible read-only at /mnt/NAME ----
add_share() { # DIR[:NAME]
  local spec="$1" dir name
  dir="${spec%%:*}"; name="${spec#*:}"; [[ "$name" == "$spec" ]] && name="$(basename "$dir")"
  [[ "$dir" == /* ]] || die "share: give an absolute path: $dir"   # the CLI runs from /
  [[ -d "$dir" ]] || die "share: not a directory: $dir"
  dir="$(cd "$dir" && pwd -P)"
  valid_share_name "$name" || die "share: bad name '$name' (letters, digits, . _ - ; not 'models')"
  valid_share_dir "$dir" || die "share: the directory path must not contain \" , or :"
  { read_shares | awk -v n="$name" '$1 != n'; echo "$name $dir"; } > "$SHARES_FILE.tmp" && mv -f "$SHARES_FILE.tmp" "$SHARES_FILE"
  log "share: /mnt/$name <- $dir (read-only)"
}
remove_share() { # NAME
  valid_share_name "$1" || die "unshare: bad name '$1'"
  read_shares | awk -v n="$1" '$1 != n' > "$SHARES_FILE.tmp" && mv -f "$SHARES_FILE.tmp" "$SHARES_FILE"
  log "unshare: /mnt/$1"
}
share_devices() { local name dir; while read -r name dir; do printf -- '--device\nvirtio-fs,sharedDir=%s,mountTag=share-%s\n' "$dir" "$name"; done < <(read_shares); }
guest_mount_shares() {
  local name dir; while read -r name dir; do
    vm_ssh "sudo mkdir -p /var/mnt/$name && { mountpoint -q /var/mnt/$name || sudo mount -t virtiofs -o ro,context=\"system_u:object_r:nfs_t:s0\" share-$name /var/mnt/$name; }" >/dev/null 2>&1 \
      && log "guest: /mnt/$name <- $dir (read-only)" || warn "guest: could not mount share $name"
  done < <(read_shares)
}

write_ignition() {
  # No heredoc: macOS /bin/bash 3.2 writes heredocs to /tmp (or the working directory), which
  # cli.sb does not allow. The key is the only variable part.
  local pub head tail; pub="$(cat "$SSH_KEY.pub")"
  head='{
  "ignition": {"version": "3.4.0"},
  "passwd": {"users": [{"name": "core", "sshAuthorizedKeys": ["'
  tail='"]}]},
  "storage": {
    "files": [
      {"path": "/etc/hostname", "mode": 420, "overwrite": true, "contents": {"source": "data:,ggml-virt"}},
      {"path": "/var/lib/systemd/linger/core", "mode": 420, "overwrite": true, "contents": {"source": "data:,"}},
      {"path": "/etc/containers/containers.conf.d/10-ggml-virt.conf", "mode": 420, "overwrite": true,
       "contents": {"source": "data:,%5Bcontainers%5D%0Adevices%20%3D%20%5B%22%2Fdev%2Fdri%22%5D%0A"}}
    ],
    "links": [
      {"path": "/etc/systemd/user/sockets.target.wants/podman.socket", "target": "/usr/lib/systemd/user/podman.socket", "overwrite": true, "hard": false}
    ]
  },
  "systemd": {"units": [
    {"name": "zincati.service", "enabled": false},
    {"name": "var-mnt-models.mount", "enabled": true, "contents": "[Unit]\nDescription=models (virtiofs, read-only)\n[Mount]\nWhat=models\nWhere=/var/mnt/models\nType=virtiofs\nOptions=ro,context=\"system_u:object_r:nfs_t:s0\"\n[Install]\nWantedBy=local-fs.target\n"}
  ]}
}'
  (umask 077; printf '%s%s%s\n' "$head" "$pub" "$tail" > "$IGN")
}

prepare_disk() {
  local gz="$SHARE/fcos/fcos-$FCOS_RELEASE.raw.gz"     # shipped with the bundle (Homebrew resource)
  [[ -f "$gz" ]] || die "FCOS image missing: $gz"
  [[ "$(sha256_of "$gz")" == "$FCOS_RAW_GZ_SHA256" ]] || die "FCOS image does not match the pinned sha256: $gz"
  log "expanding FCOS $FCOS_RELEASE to $FCOS_RAW (${MACHINE_DISK_GIB} GiB sparse)"
  /usr/bin/gzip -dc "$gz" > "$FCOS_RAW.part"
  /bin/dd if=/dev/null of="$FCOS_RAW.part" bs=1 count=0 seek=$(( MACHINE_DISK_GIB * 1024 * 1024 * 1024 )) 2>/dev/null
  mv -f "$FCOS_RAW.part" "$FCOS_RAW"
  /usr/bin/tmutil addexclusion "$FCOS_RAW" >/dev/null 2>&1 || true   # keep the VM disk out of Time Machine
  : > "$FIRSTBOOT_MARK"
}

# ---- process bodies: run INSIDE the sandbox (bin/ggml-virt: start <unit> -> sandboxed ...) ----
start_gvproxy() {
  exec >> "$LOGS/gvproxy.log" 2>&1
  exec "$BIN/gvproxy" \
    --listen "unix://$GV_API_SOCK" \
    --listen-vfkit "unixgram://$NET_SOCK" \
    --api-token-file "$GV_TOKEN" \
    --ssh-port -1 \
    --forward-sock "$PODMAN_SOCK" --forward-dest /run/user/1000/podman/podman.sock \
    --forward-user core --forward-identity "$SSH_KEY"
}
start_helper() {
  exec >> "$LOGS/helper.log" 2>&1
  exec "$BIN/virtgpu-helper" serve-ignition "$IGN_SOCK" "$IGN"
}
start_forwarder() {
  exec >> "$LOGS/forwarder.log" 2>&1
  exec "$BIN/virtgpu-helper" port-forwarder "$PODMAN_SOCK" "$GV_API_SOCK" "$VM_IP"
}
start_krunkit() { # [first-boot]
  local extra=() d
  [[ "${1:-}" == first ]] && extra+=(--device "virtio-vsock,port=1024,socketURL=$IGN_SOCK")
  extra+=(--device "virtio-vsock,port=22,socketURL=$SSH_VSOCK,connect")   # management ssh, see vm_ssh
  while IFS= read -r d; do [[ -n "$d" ]] && extra+=("$d"); done < <(share_devices)
  # APIR environment read by virglrenderer and libggml-virtgpu-backend inside krunkit
  # (llama.cpp docs/backend/VirtGPU/configuration.md). Transition mode: Venus capset -> APIR.
  export VIRGL_APIR_BACKEND_LIBRARY="$LIB/libggml-virtgpu-backend.dylib"
  export VIRGL_ROUTE_VENUS_TO_APIR=1
  export APIR_LLAMA_CPP_GGML_LIBRARY_PATH="$LIB/libggml-metal.dylib"
  export APIR_LLAMA_CPP_GGML_LIBRARY_REG=ggml_backend_metal_reg
  export VIRGL_APIR_LOG_TO_FILE="$LOGS/apir-virgl.log"
  export APIR_LLAMA_CPP_LOG_TO_FILE="$LOGS/apir-ggml.log"
  export TMPDIR="$TMPD"
  exec >> "$LOGS/krunkit.stderr.log" 2>&1
  exec "$BIN/krunkit" \
    --cpus "$MACHINE_CPUS" --memory "$MACHINE_MEMORY_MIB" \
    --firmware-path "$SHARE/krunkit/KRUN_EFI.silent.fd" \
    --device "virtio-blk,path=$FCOS_RAW,format=raw" \
    --device "virtio-net,type=unixgram,path=$NET_SOCK,mac=$VM_MAC,offloading=on,vfkitMagic=on" \
    --device "virtio-fs,sharedDir=$MODELS,mountTag=models" \
    --device "virtio-serial,logFilePath=$LOGS/console.log" \
    ${extra[@]+"${extra[@]}"} \
    --restful-uri "unix://$KRUN_SOCK" \
    --log-file "$LOGS/krunkit.log"
}

wait_for_socket() { local i n="${2:-50}"; for i in $(seq 1 "$n"); do [[ -S "$1" ]] && return 0; sleep 0.1; done; return 1; }   # <socket> [tenths-of-seconds]

wait_for_vm() {
  local i f
  log "waiting for the guest (ssh over vsock, up to 240 s; console: ggml-virt logs console)"
  for i in $(seq 1 120); do
    if vm_ssh true 2>/dev/null; then log "VM is up"; return 0; fi
    if ! pid_alive krunkit; then
      for f in krunkit.stderr.log krunkit.log console.log; do [[ -f "$LOGS/$f" ]] && { echo "== $f"; tail -20 "$LOGS/$f" | sanitize; } >&2; done
      cmd_down; die "krunkit exited"
    fi
    sleep 2
  done
  cmd_down; die "VM did not answer on ssh"
}

# The VM reaches the Internet through gvproxy's NAT, which also makes the Mac's own addresses
# reachable (services bound to 0.0.0.0). Seatbelt cannot express "the host's IPs", so an
# nftables output filter in the guest drops them (re-applied on every up; a root inside the VM
# could remove it — containers cannot).
guest_block_host_ips() {
  local v4 v6
  v4="$(/sbin/ifconfig 2>/dev/null | awk '/inet / && $2 !~ /^127\./ {print $2}' | paste -sd, -)"
  v6="$(/sbin/ifconfig 2>/dev/null | awk '/inet6 / && $2 !~ /^(fe80|::1)/ {sub(/%.*/,"",$2); print $2}' | paste -sd, -)"
  [[ -n "$v4$v6" ]] || return 0
  local r4="" r6=""
  [[ -n "$v4" ]] && r4="ip daddr { $v4 } counter drop"
  [[ -n "$v6" ]] && r6="ip6 daddr { $v6 } counter drop"
  vm_ssh "sudo nft -f - <<'NFT'
table inet virtgpu
delete table inet virtgpu
table inet virtgpu {
  chain output { type filter hook output priority 0; policy accept;
    $r4
    $r6
  }
}
NFT" >/dev/null 2>&1 && log "guest: host addresses blocked ($v4${v6:+ $v6})" || warn "guest: could not install the nftables host-address filter"
}

# Every container in this VM gets /dev/dri by default (the VM exists for the GPU), so
# `docker run IMAGE ...` needs no --device. Ignition writes it for new VMs; this keeps older VMs
# in step and is idempotent.
guest_default_devices() {
  vm_ssh 'f=/etc/containers/containers.conf.d/10-ggml-virt.conf; c=$(printf "[containers]\ndevices = [\"/dev/dri\"]"); if [ ! -f "$f" ] || [ "$(cat "$f")" != "$c" ]; then sudo mkdir -p /etc/containers/containers.conf.d && printf "%s\n" "$c" | sudo tee "$f" >/dev/null && systemctl --user try-restart podman.service 2>/dev/null; fi; test -f "$f"' >/dev/null 2>&1 \
    || warn "guest: could not set the default /dev/dri device"
}

# Load the release's guest image into the VM with whatever CLI the user has (no-op without one).
autoload_guest_image() {
  local archive="$VIRTGPU_BUNDLE/guest-image.oci.tar" cli tag="${GUEST_IMAGE_TAG:-}" want have
  [[ -f "$archive" && -n "$tag" ]] || return 0
  if command -v docker >/dev/null; then cli=docker; elif command -v podman >/dev/null; then cli=podman; else return 0; fi
  (
  # the user's CLI runs inside cli.sb here: keep its own config writes inside the state directory
  mkdir -p "$TMPD/docker" "$TMPD/xdg"
  export DOCKER_HOST="unix://$PODMAN_SOCK" CONTAINER_HOST="unix://$PODMAN_SOCK" DOCKER_CONFIG="$TMPD/docker" XDG_CONFIG_HOME="$TMPD/xdg" HOME="$TMPD"
  want="$(sed -n 's/.*"tag": *"\([^"]*\)".*/\1/p' "$VIRTGPU_BUNDLE/manifest.json" 2>/dev/null | head -1)"
  have="$("$cli" image inspect "$tag" --format '{{index .Config.Labels "org.ggml-virt.release"}}' 2>/dev/null || true)"
  [[ -n "$have" && "$have" == "$want" ]] && return 0
  log "loading guest image $tag ($want) into the VM ($cli load)"
  "$cli" load -i "$archive" >/dev/null 2>&1 || warn "could not load the guest image"
  )
}

rotate_logs() { local l; for l in gvproxy krunkit krunkit.stderr helper forwarder console; do [[ -s "$LOGS/$l.log" ]] && mv -f "$LOGS/$l.log" "$LOGS/$l.log.1"; done; :; }

# one `up` at a time; a lock left behind by a killed `up` (pid no longer alive) is reclaimed
UP_LOCK=""
up_lock() {
  local other
  UP_LOCK="$MACHINE/.up.lock"
  if ! mkdir "$UP_LOCK" 2>/dev/null; then
    other="$(cat "$UP_LOCK/pid" 2>/dev/null || true)"
    if [[ -n "$other" ]] && kill -0 "$other" 2>/dev/null; then die "another ggml-virt up is running (pid $other)"; fi
    rm -rf "${UP_LOCK:?}"; mkdir "$UP_LOCK" 2>/dev/null || die "could not take the up lock $UP_LOCK"
  fi
  echo $$ > "$UP_LOCK/pid"
  trap 'rm -rf "${UP_LOCK:?}"' EXIT
}

cmd_up() {
  local first=0
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --share) [[ -n "${2:-}" ]] || die "--share needs DIR[:NAME]"; add_share "$2"; shift 2;;
      --share=*) add_share "${1#--share=}"; shift;;
      --unshare) [[ -n "${2:-}" ]] || die "--unshare needs NAME"; remove_share "$2"; shift 2;;
      -h|--help) echo "usage: ggml-virt up [--share DIR[:NAME]] [--unshare NAME]"; return;;
      *) die "up: unknown option $1";;
    esac
  done
  require_bundle; check_socket_paths; ensure_identity
  if pid_alive krunkit && pid_alive gvproxy; then log "already running"; return; fi
  if pid_alive krunkit || pid_alive gvproxy; then warn "partially running; stopping first"; cmd_down; fi
  up_lock; rotate_logs
  rm -f "${RUN:?}"/*.sock "${RUN:?}"/*.pid
  if [[ ! -f "$FCOS_RAW" ]]; then write_ignition; prepare_disk; rm -f "${KNOWN_HOSTS:?}"; fi
  [[ -f "$FIRSTBOOT_MARK" ]] && first=1   # disk prepared but never booted: serve Ignition (again)

  launch gvproxy || { cmd_down; die "gvproxy did not start (it must be started from an unsandboxed shell: Seatbelt cannot be nested)"; }
  wait_for_socket "$NET_SOCK" || { [[ -f "$LOGS/gvproxy.log" ]] && tail -5 "$LOGS/gvproxy.log" >&2; cmd_down; die "gvproxy did not start (it must be started from an unsandboxed shell: Seatbelt cannot be nested)"; }
  if [[ $first == 1 ]]; then
    launch helper || { cmd_down; die "helper did not start"; }
    wait_for_socket "$IGN_SOCK" || { cmd_down; die "helper did not create $IGN_SOCK"; }
    launch krunkit first || { cmd_down; die "krunkit did not start"; }
  else
    launch krunkit || { cmd_down; die "krunkit did not start"; }
  fi
  wait_for_vm
  guest_block_host_ips
  guest_default_devices
  guest_mount_shares
  if [[ $first == 1 ]]; then kill_pid helper; rm -f "${MACHINE:?}/helper.pid" "$FIRSTBOOT_MARK"; fi
  log "guest: $(vm_ssh 'echo "$(uname -r) $(ls /dev/dri 2>/dev/null | tr "\n" " ")"; systemctl --user is-active podman.socket' 2>&1 | sanitize | tr '\n' ' ')"
  wait_for_socket "$PODMAN_SOCK" 300 || warn "podman.sock not forwarded yet (gvproxy log)"   # user podman.socket after boot
  launch forwarder || warn "port forwarder did not start"
  autoload_guest_image
  log "API: $(cmd_socket)"
  log "next: export DOCKER_HOST=\"\$(ggml-virt socket)\"; docker run --rm --entrypoint llama-bench ${GUEST_IMAGE_TAG:-<image>} --list-devices"
}

# Ask the guest to power off cleanly before anything is killed: the VM's filesystem (and the
# rootless podman storage on it) must not see a dirty shutdown on every `down`.
guest_poweroff() {
  pid_alive krunkit || return 0
  if vm_ssh -o ConnectTimeout=3 'sudo systemctl poweroff' >/dev/null 2>&1; then
    local i; for i in $(seq 1 30); do pid_alive krunkit || { log "guest powered off"; return 0; }; sleep 1; done
    warn "guest did not power off within 30 s; stopping krunkit"
  fi
}

cmd_down() {
  local n
  guest_poweroff
  for n in forwarder helper krunkit gvproxy; do kill_pid "$n"; done
  local i; for i in 1 2 3 4 5; do pid_alive krunkit || pid_alive gvproxy || break; sleep 1; done
  for n in forwarder helper krunkit gvproxy; do kill_pid "$n" KILL; rm -f "${MACHINE:?}/$n.pid"; done
  rm -f "${RUN:?}"/*.sock "${RUN:?}"/*.pid
  log "stopped"
}

cmd_reset() {
  cmd_down
  rm -f "${FCOS_RAW:?}" "${IGN:?}" "${KNOWN_HOSTS:?}" "$FIRSTBOOT_MARK"
  log "machine wiped (FCOS download, ssh key, gvproxy token and shares kept); next 'ggml-virt up' re-runs Ignition"
}

cmd_ssh() { vm_ssh "$@"; }
