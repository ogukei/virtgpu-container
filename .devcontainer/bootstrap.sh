#!/usr/bin/env bash
# Build and start the dev container, with the versions pinned in VERSIONS. Every run builds the
# image from nothing and replaces the container, so afterwards the environment is what the files
# say, whatever was there before (about half a minute). cargo's downloads and the build output are
# in named volumes and stay. Extra arguments go to `devcontainer up`.
#
# Needs Docker. Outside the container it installs only Node and the devcontainer CLI (Node through
# NodeSource on a Debian-like system that has none; elsewhere install Node yourself); the Rust
# toolchain and the other tools are in the image.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../VERSIONS
source "$ROOT/VERSIONS"

log() { printf '\033[1;34m[dev]\033[0m %s\n' "$*"; }
die() { printf '\033[1;31m[dev]\033[0m %s\n' "$*" >&2; exit 1; }

command -v docker >/dev/null || die "docker is required"

node_major() { node -p 'process.versions.node.split(".")[0]'; }
if ! command -v node >/dev/null || ! command -v npm >/dev/null || [[ "$(node_major)" != "$NODE_MAJOR" ]]; then
  command -v apt-get >/dev/null || die "install Node $NODE_MAJOR (with npm), then run this again"
  log "installing Node $NODE_MAJOR from NodeSource"
  # a distribution nodejs package that ships without npm would conflict on /usr/bin/node
  for pkg in "nodejs-$NODE_MAJOR" nodejs; do
    if dpkg -s "$pkg" >/dev/null 2>&1 && ! command -v npm >/dev/null; then
      sudo apt-get remove -y -qq "$pkg"
    fi
  done
  curl -fsSL "https://deb.nodesource.com/setup_$NODE_MAJOR.x" | sudo -E bash - >/dev/null
  sudo apt-get install -y -qq nodejs
fi

if ! command -v devcontainer >/dev/null || [[ "$(devcontainer --version)" != "$DEVCONTAINERS_CLI_VERSION" ]]; then
  log "installing @devcontainers/cli $DEVCONTAINERS_CLI_VERSION"
  # sudo's secure_path would not find an npm that is outside it
  sudo env "PATH=$PATH" npm install -g "@devcontainers/cli@$DEVCONTAINERS_CLI_VERSION"
fi

# the build arguments of .devcontainer/Dockerfile (devcontainer.json reads them from the environment)
export RUST_TOOLCHAIN RUSTUP_VERSION RUSTUP_SHA256_ARM64
log "devcontainer up (Rust $RUST_TOOLCHAIN)"
devcontainer up --workspace-folder "$ROOT" --remove-existing-container --build-no-cache "$@"
log "run the checks with: devcontainer exec --workspace-folder $ROOT -- bash .github/workflows/ci/check.sh"
