#!/usr/bin/env bash
# Make krunkit (via libkrun-efi) load OUR virglrenderer instead of the brew one.
#
# Why not DYLD_LIBRARY_PATH? It is unreliable here (reported not to propagate from SSH sessions,
# and stripped by any SIP-protected binary in the launch chain). Replacing the dylib that
# libkrun-efi links against is deterministic. krunkit ships with
# com.apple.security.cs.disable-library-validation, so an ad-hoc-signed replacement is accepted.
#
#   ./30-install-virgl-override.sh            install (idempotent)
#   ./30-install-virgl-override.sh --restore  put the brew dylib back
source "$(dirname "$0")/env.sh"
require_macos

BREW_VIRGL_LIB="$(brew --prefix virglrenderer)/lib"
LIBNAME="libvirglrenderer.1.dylib"
TARGET="$BREW_VIRGL_LIB/$LIBNAME"

if [[ "${1:-}" == "--restore" ]]; then
  if [[ -e "$TARGET.orig" ]]; then
    rm -f "$TARGET"
    mv "$TARGET.orig" "$TARGET"
    log "restored brew $LIBNAME"
  else
    warn "nothing to restore ($TARGET.orig not found)"
  fi
  exit 0
fi

[[ -f "$KIT_PREFIX/virgl.env" ]] || die "run 20-build-virglrenderer.sh first"
source "$KIT_PREFIX/virgl.env"
[[ -f "$VIRGL_DYLIB" ]] || die "built dylib missing: $VIRGL_DYLIB"

# What does libkrun-efi actually link against? Confirm we are replacing the right file.
LIBKRUN_DYLIB="$(brew --prefix libkrun-efi)/lib/libkrun-efi.dylib"
[[ -f "$LIBKRUN_DYLIB" ]] || LIBKRUN_DYLIB="$(ls "$(brew --prefix libkrun-efi)"/lib/libkrun*.dylib | head -1)"
log "libkrun-efi: $LIBKRUN_DYLIB"
otool -L "$LIBKRUN_DYLIB" | grep -i virgl | sed 's/^/    links: /' || warn "libkrun-efi does not list virglrenderer in otool -L (may dlopen it instead)"

if [[ -L "$TARGET" && "$(readlink "$TARGET")" == "$VIRGL_DYLIB" ]]; then
  log "override already installed"
else
  if [[ ! -e "$TARGET.orig" ]]; then
    [[ -e "$TARGET" ]] && mv "$TARGET" "$TARGET.orig"
  else
    rm -f "$TARGET"
  fi
  ln -s "$VIRGL_DYLIB" "$TARGET"
  log "installed: $TARGET -> $VIRGL_DYLIB"
fi

# Stop any running machine so the new library is picked up on next start.
if podman machine inspect "$MACHINE_NAME" >/dev/null 2>&1; then
  if podman machine inspect "$MACHINE_NAME" --format '{{.State}}' | grep -q running; then
    warn "machine '$MACHINE_NAME' is running; stopping it so krunkit reloads virglrenderer"
    podman machine stop "$MACHINE_NAME"
  fi
fi
log "done. Verify after 'podman machine start': lsof -c krunkit | grep virglrenderer"
