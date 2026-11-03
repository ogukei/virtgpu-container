#!/usr/bin/env bash
# Build virglrenderer with the APIR (API Remoting) component for macOS/krunkit.
# Source: kpouget's fork, branch main-macos (carries slp's macOS fixes + the APIR MR 1590 patchset).
source "$(dirname "$0")/../lib/env.sh"
require_macos

checkout_ref "$VIRGL_SRC" "$VIRGL_REPO" "$VIRGL_BRANCH" "$VIRGL_COMMIT"

# Deps the brew virglrenderer formula already pulled in (libepoxy, molten-vk); meson finds them via pkg-config.
export PKG_CONFIG_PATH="$BREW_PREFIX/lib/pkgconfig:$BREW_PREFIX/share/pkgconfig:${PKG_CONFIG_PATH:-}"

# -Dvenus=true is required even though we are not using Vulkan: in the transition mode the APIR
# requests ride on the Venus capset and are rerouted on the host with VIRGL_ROUTE_VENUS_TO_APIR=1.
if [[ ! -f "$VIRGL_BUILD/build.ninja" ]]; then
  meson setup "$VIRGL_BUILD" "$VIRGL_SRC" \
    --buildtype=release \
    -Dvenus=true \
    -Dapir=true \
    2>&1 | tee "$KIT_LOG/virgl-configure.log"
else
  meson configure "$VIRGL_BUILD" -Dvenus=true -Dapir=true >/dev/null
fi

ninja -C "$VIRGL_BUILD" 2>&1 | tee "$KIT_LOG/virgl-build.log"

VIRGL_DYLIB="$(ls "$VIRGL_BUILD"/src/libvirglrenderer.1.dylib 2>/dev/null || ls "$VIRGL_BUILD"/src/libvirglrenderer*.dylib | head -1)"
[[ -n "$VIRGL_DYLIB" ]] || die "libvirglrenderer dylib not found under $VIRGL_BUILD/src"

codesign --force -s - "$VIRGL_DYLIB"

# Sanity: the APIR symbols must be present, otherwise -Dapir did not take effect.
if nm -gU "$VIRGL_DYLIB" | grep -qi apir; then
  log "APIR symbols present in $(basename "$VIRGL_DYLIB")"
else
  die "no APIR symbols in $VIRGL_DYLIB — check $KIT_LOG/virgl-configure.log for '-Dapir'"
fi

log "virglrenderer build OK: $VIRGL_DYLIB"
echo "VIRGL_DYLIB=\"$VIRGL_DYLIB\"" > "$KIT_PREFIX/virgl.env"
