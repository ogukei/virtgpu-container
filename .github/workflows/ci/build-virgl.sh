#!/usr/bin/env bash
# Build virglrenderer with the APIR component (kpouget main-macos) into $STAGING.
# Build inputs from Homebrew: libepoxy (pkg-config) and MoltenVK (meson.build of this branch
# hardcodes -lMoltenVK and /opt/homebrew/opt/molten-vk/libexec/include). Both dylibs are copied
# into the bundle later and re-signed; nothing is loaded from /opt/homebrew at runtime.
source "$(dirname "$0")/common.sh"
require_macos
# statements of their own, so that a missing formula stops the script here
libepoxy_version="$(brew_version libepoxy)"
moltenvk_version="$(brew_version molten-vk)"
log "build inputs from Homebrew: libepoxy $libepoxy_version, molten-vk $moltenvk_version"
command -v meson >/dev/null || die "meson missing (workflow creates .work/compile/venv with meson + pyyaml)"

VIRGL_SRC="$SRC/virglrenderer"; VIRGL_BUILD="$BUILD/virglrenderer"
# the cached checkout carries the previous run's patches: drop them before moving to the commit
[[ -d "$VIRGL_SRC/.git" ]] && git -C "$VIRGL_SRC" reset --quiet --hard
checkout_ref "$VIRGL_SRC" "$VIRGL_REPO" "$VIRGL_BRANCH" "$VIRGL_COMMIT"
# .github/workflows/ci/patches/virglrenderer: changes not upstream; see each patch's message
for p in "$ROOT"/.github/workflows/ci/patches/virglrenderer/*.patch; do
  git -C "$VIRGL_SRC" apply "$p" || die "patch does not apply: $p"
  log "virglrenderer patch: $(basename "$p")"
done

export PKG_CONFIG_PATH="$BREW_PREFIX/lib/pkgconfig:$BREW_PREFIX/share/pkgconfig:${PKG_CONFIG_PATH:-}"
export LDFLAGS="-L$BREW_PREFIX/lib ${LDFLAGS:-}"
export CFLAGS="-I$BREW_PREFIX/include ${CFLAGS:-}"

# -Dvenus=true is forced by this branch anyway: in transition mode the APIR requests ride on the
# Venus capset and are rerouted on the host with VIRGL_ROUTE_VENUS_TO_APIR=1.
if [[ ! -f "$VIRGL_BUILD/build.ninja" ]]; then
  meson setup "$VIRGL_BUILD" "$VIRGL_SRC" --prefix "$STAGING" --libdir lib --buildtype=release \
    -Dvenus=true -Dapir=true -Drender-server=false
fi
meson compile -C "$VIRGL_BUILD"
meson install -C "$VIRGL_BUILD"

VIRGL_DYLIB="$STAGING/lib/libvirglrenderer.1.dylib"
[[ -e "$VIRGL_DYLIB" ]] || die "libvirglrenderer.1.dylib not installed under $STAGING/lib"
nm -gU "$VIRGL_DYLIB" | grep -qi apir || die "no APIR symbols in $VIRGL_DYLIB (-Dapir did not take effect)"
[[ -f "$STAGING/lib/pkgconfig/virglrenderer.pc" ]] || die "virglrenderer.pc missing (libkrun needs it)"
log "virglrenderer build OK: $VIRGL_DYLIB"
otool -L "$VIRGL_DYLIB" | sed 's/^/    /'
