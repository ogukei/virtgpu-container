#!/usr/bin/env bash
# Build krunkit against $STAGING/lib/libkrun.dylib (-> libkrun-efi) and stage the EDK2 firmware.
source "$(dirname "$0")/common.sh"
require_macos
[[ -e "$STAGING/lib/libkrun.dylib" ]] || die "run .github/workflows/ci/build-libkrun.sh first"

KRUNKIT_SRC="$SRC/krunkit"
# the cached checkout carries the previous run's patches: drop them before moving to the tag
[[ -d "$KRUNKIT_SRC/.git" ]] && git -C "$KRUNKIT_SRC" reset --quiet --hard
checkout_ref "$KRUNKIT_SRC" "$KRUNKIT_REPO" "$KRUNKIT_TAG" "$KRUNKIT_COMMIT"
# .github/workflows/ci/patches/krunkit: changes not (yet) upstream; see each patch's message
for p in "$ROOT"/.github/workflows/ci/patches/krunkit/*.patch; do
  git -C "$KRUNKIT_SRC" apply "$p" || die "patch does not apply: $p"
  log "krunkit patch: $(basename "$p")"
done

# build.rs adds "$PREFIX/lib" to the link search path; the recorded dependency becomes the
# install name of libkrun.dylib, i.e. @rpath/libkrun-efi.1.dylib.
( cd "$KRUNKIT_SRC" && PREFIX="$STAGING" cargo build --release --locked )
BIN="$KRUNKIT_SRC/target/release/krunkit"
[[ -x "$BIN" ]] || die "krunkit binary not produced"
install -d "$STAGING/bin" "$STAGING/share/krunkit"
cp "$BIN" "$STAGING/bin/krunkit"
otool -L "$STAGING/bin/krunkit" | grep -q '@rpath/libkrun-efi.1.dylib' || die "krunkit does not reference @rpath/libkrun-efi.1.dylib"

FD="$KRUNKIT_SRC/edk2/KRUN_EFI.silent.fd"
[[ -f "$FD" ]] || die "EDK2 firmware missing in krunkit checkout: $FD"
sha256_check "$FD" "$EDK2_FD_SHA256"
cp "$FD" "$STAGING/share/krunkit/KRUN_EFI.silent.fd"
install -d "$STAGING/licenses"
bash "$(dirname "$0")/crate-licenses.sh" "$KRUNKIT_SRC" "krunkit $KRUNKIT_TAG (bin/krunkit)" "$STAGING/licenses/krunkit-crates.txt"
log "krunkit build OK: $STAGING/bin/krunkit"
