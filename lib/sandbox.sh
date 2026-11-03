# shellcheck shell=bash
# The sandbox module: how every kit process ends up under Seatbelt.
#
#   cmd_up (lib/machine.sh)          unsandboxed CLI
#     └─ launch gvproxy                `"$VIRTGPU_CLI" start gvproxy &`, pid recorded in machine/gvproxy.pid
#          └─ bin/ggml-virt start gvproxy   ->  sandboxed gvproxy.sb start_gvproxy      (visible in the dispatcher)
#               └─ exec /usr/bin/sandbox-exec -f machine/profiles/gvproxy.sb -D BUNDLE=.. -D STATE=.. -D MODELS=..
#                    "$VIRTGPU_CLI" --inner start_gvproxy
#                      └─ bin/ggml-virt --inner  (inside the sandbox) runs start_gvproxy from lib/machine.sh:
#                           redirects its log, exec "$BIN/gvproxy" ...
#
# Profiles: profiles/kit.sb (deny default) + profiles/<name>.sb fragment + lines computed per run,
# written to machine/profiles/<name> — a directory the sandboxed processes cannot write.
# Nesting is impossible (measured: sandbox_apply EPERM), so inside the development envelope the
# bodies run directly; VIRTGPU_NO_SANDBOX=1 disables the sandbox for debugging, with a warning.

# Are we already inside a Seatbelt sandbox (the development envelope)? Nesting is impossible,
# so applying any profile fails with EPERM; that failure is the test.
# Are we inside a Seatbelt sandbox already? Nesting is impossible, so applying a trivial profile
# fails with exactly "sandbox_apply: Operation not permitted"; only that message counts. Any other
# outcome (success, missing tool, other error) means "not sandboxed".
in_sandbox() {
  if [[ -z "${IN_SANDBOX_CACHED:-}" ]]; then
    local err; err="$(/usr/bin/sandbox-exec -p '(version 1)(allow default)' /usr/bin/true 2>&1 >/dev/null)" && IN_SANDBOX_CACHED=0 \
      || { [[ "$err" == *"sandbox_apply: Operation not permitted"* ]] && IN_SANDBOX_CACHED=1 || IN_SANDBOX_CACHED=0; }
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

# sandboxed <profile-name> <body-function> [args...]
# Re-enter this CLI under sandbox-exec (`--inner`) and run the body there: the whole function (its
# log redirection, helper commands and the final exec of the kit binary) lives inside the
# sandbox. Never returns.
sandboxed() {
  local name="$1"; shift
  export VIRTGPU_INNER=1
  # Exactly two ways to run a body without sandbox-exec, both explicit, nothing inferred:
  if [[ "${VIRTGPU_NO_SANDBOX:-}" == 1 ]]; then                       # (a) debugging switch
    warn "VIRTGPU_NO_SANDBOX=1: starting $1 WITHOUT a sandbox"
    VIRTGPU_INNER_UNSANDBOXED=1 exec "$VIRTGPU_CLI" --inner "$@"
  fi
  if [[ "${VIRTGPU_SANDBOX:-}" == dev ]] && in_sandbox; then          # (b) the development envelope
    VIRTGPU_INNER_UNSANDBOXED=1 exec "$VIRTGPU_CLI" --inner "$@"       #     (already sandboxed; nesting is impossible)
  fi
  # Everything else: apply the profile, or fail. sandbox-exec exits non-zero if it cannot apply it.
  exec /usr/bin/sandbox-exec -f "$(profile_for "$name")" \
    -D "BUNDLE=$VIRTGPU_BUNDLE" -D "STATE=$STATE" -D "MODELS=$MODELS" \
    "$VIRTGPU_CLI" --inner "$@"
}

# inner_guard: called by `ggml-virt --inner` before running a body. Refuses to run a body that did
# not come through sandboxed() or that is not actually sandboxed (unless sandboxed() itself chose
# one of the two explicit unsandboxed paths above).
inner_guard() {
  [[ "${VIRTGPU_INNER:-}" == 1 ]] || die "--inner is started by sandboxed() only"
  if [[ "${VIRTGPU_INNER_UNSANDBOXED:-}" == 1 ]]; then return 0; fi
  IN_SANDBOX_CACHED=""; in_sandbox || die "--inner: not inside a sandbox; refusing to run the process body"
}

# launch <unit> [args]: `ggml-virt start <unit>` in the background (the dispatcher pairs each unit
# with its profile via `sandboxed`), pid recorded in machine/<unit>.pid
launch() {
  local unit="$1"; shift
  "$VIRTGPU_CLI" start "$unit" "$@" &
  echo $! > "$MACHINE/$unit.pid"
}

