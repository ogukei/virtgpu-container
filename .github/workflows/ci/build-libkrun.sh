#!/usr/bin/env bash
# Build libkrun (EFI variant, GPU enabled) into $STAGING. We call cargo directly instead of the
# Makefile: the Makefile target depends on a cross-compiled Linux init blob (Debian sysroot + lld)
# that the EFI variant never uses; KRUN_INIT_BINARY_PATH lets the init-blob crate skip that.
source "$(dirname "$0")/common.sh"
require_macos
command -v cargo >/dev/null || die "cargo missing"
[[ -f "$STAGING/lib/pkgconfig/virglrenderer.pc" ]] || die "run .github/workflows/ci/build-virgl.sh first"

LIBKRUN_SRC="$SRC/libkrun"
checkout_ref "$LIBKRUN_SRC" "$LIBKRUN_REPO" "$LIBKRUN_TAG" "$LIBKRUN_COMMIT"
FULL_VERSION="$(sed -n 's/^FULL_VERSION=//p' "$LIBKRUN_SRC/Makefile" | head -1)"
[[ -n "$FULL_VERSION" ]] || die "could not read FULL_VERSION from libkrun Makefile"

export PKG_CONFIG_PATH="$STAGING/lib/pkgconfig:$BREW_PREFIX/lib/pkgconfig:${PKG_CONFIG_PATH:-}"
EMPTY_INIT="$BUILD/empty-init"; : > "$EMPTY_INIT"
export KRUN_INIT_BINARY_PATH="$EMPTY_INIT"
# krun-display generates bindings with bindgen (runtime libclang); point it at Xcode's toolchain
if [[ -z "${LIBCLANG_PATH:-}" ]]; then
  clang="$(xcrun --find clang)"   # a statement of its own, so that a failing xcrun stops the script
  export LIBCLANG_PATH="${clang%/*}/../lib"
fi
( cd "$LIBKRUN_SRC" && cargo build --release --locked --features efi,gpu )

SRC_DYLIB="$LIBKRUN_SRC/target/release/libkrun.dylib"
[[ -e "$SRC_DYLIB" ]] || die "libkrun.dylib not produced"
install -d "$STAGING/lib" "$STAGING/include"
cp "$SRC_DYLIB" "$STAGING/lib/libkrun-efi.$FULL_VERSION.dylib"
install_name_tool -id "@rpath/libkrun-efi.1.dylib" "$STAGING/lib/libkrun-efi.$FULL_VERSION.dylib"
( cd "$STAGING/lib" && ln -sf "libkrun-efi.$FULL_VERSION.dylib" libkrun-efi.1.dylib && ln -sf libkrun-efi.1.dylib libkrun-efi.dylib \
  && ln -sf libkrun-efi.1.dylib libkrun.dylib )   # krunkit links with -lkrun
cp "$LIBKRUN_SRC"/include/libkrun*.h "$STAGING/include/"
install -d "$STAGING/licenses"
bash "$(dirname "$0")/crate-licenses.sh" "$LIBKRUN_SRC" "libkrun $LIBKRUN_TAG (lib/libkrun-efi.1.dylib)" \
  "$STAGING/licenses/libkrun-crates.txt" --features efi,gpu
log "libkrun-efi $FULL_VERSION build OK"
otool -L "$STAGING/lib/libkrun-efi.1.dylib" | sed 's/^/    /'
