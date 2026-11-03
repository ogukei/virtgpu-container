# shellcheck shell=bash
# Shared environment for all host-side scripts. Source, do not execute.
#   source "$(dirname "$0")/env.sh"

set -euo pipefail

KIT_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../VERSIONS
source "$KIT_ROOT/VERSIONS"

# Where everything we build lives. Nothing is written outside this tree except:
#   - ~/.config/containers/containers.conf   (podman provider + helper_binaries_dir)
#   - the brew virglrenderer dylib symlink    (host/30-install-virgl-override.sh, reversible)
KIT_PREFIX="${KIT_PREFIX:-$HOME/.virtgpu-kit}"
KIT_SRC="$KIT_PREFIX/src"
KIT_BIN="$KIT_PREFIX/bin"
KIT_LOG="$KIT_PREFIX/log"

LLAMA_SRC="$KIT_SRC/llama.cpp"
LLAMA_MAC_BUILD="$KIT_PREFIX/build/llama-host"       # host-side: ggml-virtgpu-backend + ggml-metal + bench/server
VIRGL_SRC="$KIT_SRC/virglrenderer"
VIRGL_BUILD="$KIT_PREFIX/build/virglrenderer"

# Model directory on the host; mounted into the container as /models.
MODELS_DIR="${MODELS_DIR:-$HOME/models}"

BREW_PREFIX="$(brew --prefix 2>/dev/null || echo /opt/homebrew)"
REAL_KRUNKIT="$BREW_PREFIX/bin/krunkit"

mkdir -p "$KIT_SRC" "$KIT_BIN" "$KIT_LOG" "$MODELS_DIR"

log()  { printf '\033[1;34m[kit]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[kit]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[kit]\033[0m %s\n' "$*" >&2; exit 1; }

require_macos() {
  [[ "$(uname -s)" == "Darwin" ]] || die "this script runs on the macOS host"
  [[ "$(uname -m)" == "arm64" ]]  || die "Apple Silicon required"
}

# Clone-or-update a repo to an exact ref. Usage: checkout_ref <dir> <repo> <ref-or-branch> [<commit>]
checkout_ref() {
  local dir="$1" repo="$2" ref="$3" commit="${4:-}"
  if [[ ! -d "$dir/.git" ]]; then
    log "cloning $repo -> $dir"
    git clone --filter=blob:none "$repo" "$dir"
  fi
  git -C "$dir" fetch --quiet origin "$ref"
  if [[ -n "$commit" ]]; then
    git -C "$dir" checkout --quiet --detach "$commit"
  else
    git -C "$dir" checkout --quiet --detach FETCH_HEAD
  fi
  log "$(basename "$dir") @ $(git -C "$dir" rev-parse --short HEAD) ($(git -C "$dir" log -1 --format=%cd --date=short))"
}
