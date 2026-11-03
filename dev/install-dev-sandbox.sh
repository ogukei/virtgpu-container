#!/bin/sh
# install-dev-sandbox.sh — owner runs this with sudo on the development Mac.
#
#   sudo dev/install-dev-sandbox.sh            install/update sb-login + dev.sb, set agent's shell,
#                                              allow agent to log in over SSH
#   sudo dev/install-dev-sandbox.sh --no-ssh   same but do not touch the Remote Login user list
#
# Idempotent. Does not create the `agent` user (see OWNER-SETUP.md) and does not touch sshd_config.
set -eu

AGENT=agent
KIT=/Users/$AGENT/virtgpu
SB_DIR=/usr/local/libexec/virtgpu-sb
SRC="$(cd "$(dirname "$0")" && pwd)"
ENABLE_SSH=1
[ "${1:-}" = "--no-ssh" ] && ENABLE_SSH=0

[ "$(id -u)" -eq 0 ] || { echo "run with sudo" >&2; exit 1; }
id "$AGENT" >/dev/null 2>&1 || { echo "user $AGENT does not exist (OWNER-SETUP.md step 2)" >&2; exit 1; }
AGENT_GROUP="$(id -gn "$AGENT")"

echo "[1/4] installing $SB_DIR (root-owned)"
install -d -o root -g wheel -m 755 "$SB_DIR"
install -o root -g wheel -m 755 "$SRC/sb-login" "$SB_DIR/sb-login"
install -o root -g wheel -m 644 "$SRC/dev.sb"   "$SB_DIR/dev.sb"

echo "[2/4] kit area $KIT (agent-owned, 0700)"
for d in "$KIT" "$KIT/releases" "$KIT/state" "$KIT/state/machine" "$KIT/state/models" \
         "$KIT/state/secrets" "$KIT/state/log" "$KIT/state/tmp" "$KIT/state/cache" "$KIT/state/config"; do
  install -d -o "$AGENT" -g "$AGENT_GROUP" -m 700 "$d"
done

if [ -s "$KIT/state/secrets/github-pat" ]; then echo "      read-only PAT present: $KIT/state/secrets/github-pat"; chown "$AGENT:$AGENT_GROUP" "$KIT/state/secrets/github-pat"; chmod 600 "$KIT/state/secrets/github-pat";
else echo "      NOTE: no PAT at $KIT/state/secrets/github-pat yet (OWNER-SETUP.md step 6); virtgpu fetch will need it"; fi

echo "[3/4] login shell of $AGENT -> $SB_DIR/sb-login"
dscl . -create "/Users/$AGENT" UserShell "$SB_DIR/sb-login"

echo "      smoke test (sandboxed, as $AGENT):"
sudo -u "$AGENT" -H "$SB_DIR/sb-login" -c 'echo "  in sandbox as $(id -un), HOME=$HOME"; touch "$HOME/state/tmp/.probe" && echo "  write in kit: ok"; cat /Users/'"${SUDO_USER:-root}"'/.ssh/known_hosts >/dev/null 2>&1 && echo "  !! owner home readable (unexpected)" || echo "  owner home unreadable: ok"'

if [ "$ENABLE_SSH" -eq 1 ]; then
  echo "[4/4] allowing $AGENT in Remote Login (com.apple.access_ssh)"
  dseditgroup -o edit -a "$AGENT" -t user com.apple.access_ssh
else
  echo "[4/4] skipped Remote Login user list (--no-ssh)"
fi
echo "done. From the sandbox host: ssh -i ~/.ssh/virtgpu_agent_ed25519 $AGENT@host.docker.internal 'id'"
