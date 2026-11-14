#!/usr/bin/env bash
# Install the two Homebrew formulas whose libraries go into the bundle as they are (MoltenVK and
# libepoxy), from the bottles pinned in VERSIONS.
#
# `brew install <formula>` would take whatever bottle Homebrew has today. Homebrew keeps its
# bottles in a store addressed by hash, earlier ones included, so each pinned bottle is downloaded
# from there by its hash, checked, and given to brew as a file. A newer bottle in Homebrew does
# not change or stop this build; the pins workflow proposes it.
source "$(dirname "$0")/common.sh"
require_macos

BOTTLES="$WORK/brew"; mkdir -p "$BOTTLES"
brew_bottle() { # <formula> <version> <sha256 of its bottle>
  local file="$BOTTLES/$1--$2.$BREW_BOTTLE_TAG.bottle.tar.gz"
  # the store wants a bearer token even for public packages; this is the anonymous one brew uses
  curl -fsSL -H "Authorization: Bearer QQ==" -o "$file" "https://ghcr.io/v2/homebrew/core/$1/blobs/sha256:$3"
  sha256_check "$file" "$3"
  brew install --quiet "$file"
}

brew_bottle molten-vk "$MOLTENVK_VERSION" "$MOLTENVK_BOTTLE_SHA256"
brew_bottle libepoxy "$LIBEPOXY_VERSION" "$LIBEPOXY_BOTTLE_SHA256"
brew list --versions molten-vk libepoxy
