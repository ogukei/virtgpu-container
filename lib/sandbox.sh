# shellcheck shell=bash
# The sandbox module: how every kit process ends up under Seatbelt.
#
#   cmd_up (lib/machine.sh)          unsandboxed CLI
#     └─ launch gvproxy gvproxy.sb start_gvproxy
#          └─ ( sandboxed gvproxy.sb start_gvproxy ) &        pid recorded in machine/gvproxy.pid
#               └─ exec /usr/bin/sandbox-exec -f machine/profiles/gvproxy.sb -D BUNDLE=.. -D STATE=.. -D MODELS=..
#                    "$VIRTGPU_CLI" --run start_gvproxy
#                      └─ bin/ggml-virt --run  (inside the sandbox) sources lib/machine.sh and runs
#                           start_gvproxy: redirects its log, exec "$BIN/gvproxy" ...
#
# Profiles: profiles/kit.sb (deny default) + profiles/<name>.sb fragment + lines computed per run,
# written to machine/profiles/<name> — a directory the sandboxed processes cannot write.
# Nesting is impossible (measured: sandbox_apply EPERM), so inside the development envelope the
# bodies run directly; VIRTGPU_NO_SANDBOX=1 disables the sandbox for debugging, with a warning.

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

# launch <name> <profile> <function> [args]: start the body in the sandbox, record its pid
launch() {
  local name="$1" prof="$2"; shift 2
  ( sandboxed "$prof" "$@" ) &
  echo $! > "$MACHINE/$name.pid"
}

