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
# There is no way to run a body without the sandbox: sandboxed() applies the profile or fails.
# The CLI itself runs under profiles/cli.sb (see cli_profile), which lets /usr/bin/sandbox-exec
# start without that sandbox (`with no-sandbox`) so the kit profiles can still be applied.

# Are we already inside a Seatbelt sandbox (the development envelope)? Nesting is impossible,
# so applying any profile fails with EPERM; that failure is the test.
# Is this process inside a Seatbelt sandbox? Used only as a check (inner_guard): applying
# a trivial profile fails with exactly "sandbox_apply: Operation not permitted" when nested.
in_sandbox() {
  local err; err="$(/usr/bin/sandbox-exec -p '(version 1)(allow default)' /usr/bin/true 2>&1 >/dev/null)" && return 1
  [[ "$err" == *"sandbox_apply: Operation not permitted"* ]]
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
    ancestor_lines
    if [[ -f "$frag" ]]; then echo; echo ";; ---- fragment: $name"; grep -v '^(version\|^(import' "$frag"; fi
    if [[ "$name" == krunkit.sb || "$name" == llama-bench.sb ]]; then echo; echo ";; ---- read-only shares"; share_profile_lines; fi
  } > "$out"
  echo "$out"
}
ancestors() { # print the ancestor directories of <path> below "/" (e.g. /Users /Users/me ...), never "/"
  local p="$1"; p="${p%/*}"
  while [[ -n "$p" && "$p" != "/" ]]; do echo "$p"; p="${p%/*}"; done
}
# profile lines for the directory entries on the way to the state and bundle directories (one path
# per line: the default state directory contains a space)
ancestor_lines() {
  local d; { ancestors "$STATE"; ancestors "$VIRTGPU_BUNDLE"; } | while IFS= read -r d; do
    printf '(allow file-read* file-read-metadata (literal "%s"))\n' "$d"; done
}

# cli_profile: the dispatcher's own profile (profiles/cli.sb + the directory entries on the way to
# the state and bundle directories), written to machine/profiles/cli.sb. bin/ggml-virt re-executes
# itself under it before doing anything else.
cli_profile() {
  local out="$PROFILES_OUT/cli.sb" d
  [[ -f "$PROFILES/cli.sb" ]] || die "sandbox profile missing: $PROFILES/cli.sb"
  { cat "$PROFILES/cli.sb"; echo; echo ";; ---- directory entries on the way to the state and bundle directories (names only)"
    ancestor_lines
  } > "$out"
  echo "$out"
}

# sandboxed <profile-name> <body-function> [args...]
# Re-enter this CLI under sandbox-exec (`--inner`) and run the body there: the whole function (its
# log redirection, helper commands and the final exec of the kit binary) lives inside the
# sandbox. Never returns; if the profile cannot be applied, sandbox-exec fails and so does the unit.
sandboxed() {
  local name="$1"; shift
  export VIRTGPU_INNER=1
  exec /usr/bin/sandbox-exec -f "$(profile_for "$name")" \
    -D "BUNDLE=$VIRTGPU_BUNDLE" -D "STATE=$STATE" -D "MODELS=$MODELS" \
    "$VIRTGPU_CLI" --inner "$@"
}

# inner_guard: called by `ggml-virt --inner` before running a body; refuses anything that did not
# come through sandboxed() or is not actually inside a sandbox.
inner_guard() {
  [[ "${VIRTGPU_INNER:-}" == 1 ]] || die "--inner is started by sandboxed() only"
  in_sandbox || die "--inner: not inside a sandbox; refusing to run the process body"
}

# launch <unit> [args]: `ggml-virt start <unit>` in the background (the dispatcher pairs each unit
# with its profile via `sandboxed`), pid recorded in machine/<unit>.pid
launch() {
  local unit="$1" i; shift
  rm -f "${RUN:?}/$unit.pid"
  "$VIRTGPU_CLI" start "$unit" "$@" &
  echo "$! $(boot_time)" > "$MACHINE/$unit.pid"
  # the unit writes run/<unit>.pid once it is inside its sandbox (a few ms after the exec chain);
  # wait for that so every later pid_alive sees a consistent pair
  for i in $(seq 1 50); do [[ -f "$RUN/$unit.pid" ]] && return 0; kill -0 "$(pid_of "$unit")" 2>/dev/null || return 1; sleep 0.1; done
  return 1
}

