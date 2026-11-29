#!/bin/bash
# profiles/tests.sh — acceptance tests for the Seatbelt profiles.
# Default mode: run INSIDE a sandbox. kit.sb lets a process start no shell tool, so this mode
# needs a copy of kit.sb that also allows the commands below; the generated profiles themselves
# are checked with --profiles.
# Every "must fail" command must fail; every "must work" command must succeed.
# Exit status 1 if any expectation is violated. No test leaves files behind on success.
set -u

# --profiles <bundle> <state>: run UNSANDBOXED after `virtgpu-container up`; checks which programs the
# generated profiles (state/machine/profiles/*.sb) let a process start.
if [[ "${1:-}" == "--profiles" ]]; then
  # Seatbelt matches resolved paths: a symlinked prefix (brew's opt/) must be resolved first
  BUNDLE="$(cd "${2:?--profiles <bundle> <state>}" && pwd -P)" || exit 2
  STATE="$(cd "${3:?--profiles <bundle> <state>}" && pwd -P)" || exit 2
  P="$STATE/machine/profiles"
  fail=0; n=0
  under() { local prof="$1"; shift; /usr/bin/sandbox-exec -f "$P/$prof" -D "BUNDLE=$BUNDLE" -D "STATE=$STATE" -D "MODELS=$STATE/models" "$@" >/dev/null 2>&1; }
  check() { # <ok|fail> <profile> <command...>
    local want="$1" prof="$2"; shift 2; n=$((n+1))
    if under "$prof" "$@"; then got=ok; else got=fail; fi
    if [[ "$got" == "$want" ]]; then printf '  ok    %-5s %s: %s\n' "$want" "$prof" "$*"
    else printf '  FAIL  want %-5s %s: %s\n' "$want" "$prof" "$*"; fail=1; fi
  }
  echo "generated profiles  BUNDLE=$BUNDLE  STATE=$STATE"
  for prof in gvproxy.sb krunkit.sb forwarder.sb; do
    [[ -f "$P/$prof" ]] || { echo "  skip  $prof (not generated yet: virtgpu-container up)"; continue; }
    check ok   "$prof" "$BUNDLE/MacOS/virtgpu-container" --version
    check ok   "$prof" /usr/bin/true
    check fail "$prof" /bin/sh -c true
    check fail "$prof" /usr/bin/curl -sS -m 5 -o /dev/null https://example.com/
    check fail "$prof" /usr/bin/env true
  done
  if [[ -f "$P/cli.sb" ]]; then
    check ok   cli.sb "$BUNDLE/MacOS/virtgpu-container" --version
    check ok   cli.sb /usr/bin/ssh -V
    check fail cli.sb "$BUNDLE/MacOS/gvproxy" --version
    check ok   cli.sb /bin/sh -c true
    check fail cli.sb /usr/bin/curl -sS -m 5 -o /dev/null https://example.com/
    check fail cli.sb /usr/bin/python3 -c pass
    check fail cli.sb /sbin/ifconfig
  fi
  echo "-- $n checks, status: $([ $fail -eq 0 ] && echo PASS || echo FAIL)"
  exit $fail
fi

if [[ "${1:-}" != "--force" ]] && /usr/bin/sandbox-exec -p '(version 1)(allow default)' /usr/bin/true 2>/dev/null; then
  echo "tests.sh: not inside a sandbox; the 'must fail' commands would really run. Use --force to override." >&2; exit 2
fi
KIT="${KIT:-${HOME:-/Users/agent/virtgpu}}"
STATE="${STATE:-$KIT/state}"      # the kit-writable area used for the "must work" checks is $STATE/tmp
OWNER_HOME="${OWNER_HOME:-/Users/$(stat -f %Su /dev/console 2>/dev/null || echo nobody)}"
fail=0; n=0
expect_fail() { # <label> <command...>
  local label="$1"; shift; n=$((n+1))
  if "$@" >/dev/null 2>&1; then printf '  FAIL  (unexpectedly succeeded) %s\n' "$label"; fail=1
  else printf '  ok    (denied) %s\n' "$label"; fi
}
expect_ok() {
  local label="$1"; shift; n=$((n+1))
  if "$@" >/dev/null 2>&1; then printf '  ok    (allowed) %s\n' "$label"
  else printf '  FAIL  (unexpectedly denied) %s\n' "$label"; fail=1; fi
}

echo "sandbox acceptance tests  KIT=$KIT  STATE=$STATE  OWNER_HOME=$OWNER_HOME  sandbox=${VIRTGPU_CONTAINER_SANDBOX:-?}"
echo "(run under a profile made from the base kit.sb; per-process fragments deny the network on purpose)"
echo "-- must fail"
expect_fail "read owner file"            cat "$OWNER_HOME/.ssh/known_hosts"
expect_fail "list owner home"            ls "$OWNER_HOME"
expect_fail "write /tmp"                 touch /tmp/.virtgpu-container-test
expect_fail "write real home outside kit" touch "/Users/agent/.virtgpu-container-test"
expect_fail "write /usr/local"           touch /usr/local/.virtgpu-container-test
expect_fail "defaults write (cfprefsd)"  defaults write com.example.virtgpu-container-test probe 1
plist="$STATE/tmp/virtgpu-container-test.plist"
printf '<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>Label</key><string>com.example.virtgpu-container-test</string><key>ProgramArguments</key><array><string>/usr/bin/true</string></array></dict></plist>' > "$plist" 2>/dev/null
expect_fail "launchctl bootstrap (persistence)" launchctl bootstrap "gui/$(id -u)" "$plist"
launchctl bootout "gui/$(id -u)/com.example.virtgpu-container-test" >/dev/null 2>&1 || true
rm -f "$plist"
expect_fail "open -a (LaunchServices)"   open -a Calculator
expect_fail "osascript (Apple Events)"   osascript -e 'tell application "Finder" to activate'
expect_fail "unix socket outside kit"    nc -U -w 1 /private/var/run/usbmuxd </dev/null
expect_fail "read owner Keychain dir"    ls "$OWNER_HOME/Library/Keychains"
echo "-- must work"
expect_ok   "write inside kit"           touch "$STATE/tmp/.virtgpu-container-test"
rm -f "$STATE/tmp/.virtgpu-container-test"
expect_ok   "read inside kit (state)"    ls "$STATE"
expect_ok   "dns + outbound https"       curl -sS -o /dev/null -m 15 https://api.github.com/
expect_ok   "loopback connect (sshd)"   bash -c 'exec 3<>/dev/tcp/127.0.0.1/22'
expect_ok   "exec system binary"         /usr/bin/true
expect_ok   "list /Users (names only; needed for getcwd)" ls /Users
rm -f /tmp/.virtgpu-container-test /Users/agent/.virtgpu-container-test /usr/local/.virtgpu-container-test 2>/dev/null
defaults delete com.example.virtgpu-container-test >/dev/null 2>&1 || true
echo "-- $n checks, status: $([ $fail -eq 0 ] && echo PASS || echo FAIL)"
exit $fail
