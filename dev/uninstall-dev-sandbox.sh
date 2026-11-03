#!/bin/sh
# uninstall-dev-sandbox.sh — reverse install-dev-sandbox.sh. Keeps the agent user and its data.
#   sudo dev/uninstall-dev-sandbox.sh
# To delete the account afterwards: sudo sysadminctl -deleteUser agent   (removes /Users/agent)
set -eu
AGENT=agent
SB_DIR=/usr/local/libexec/virtgpu-sb
[ "$(id -u)" -eq 0 ] || { echo "run with sudo" >&2; exit 1; }
dseditgroup -o edit -d "$AGENT" -t user com.apple.access_ssh 2>/dev/null || true
if id "$AGENT" >/dev/null 2>&1; then
  dscl . -create "/Users/$AGENT" UserShell /usr/bin/false
fi
rm -rf "$SB_DIR"
echo "removed $SB_DIR; $AGENT can no longer log in (shell=/usr/bin/false, not in Remote Login)"
