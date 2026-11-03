#!/usr/bin/env bash
# Install / verify host prerequisites and record the exact versions in use.
#   ./00-prereqs.sh           install missing tools, print versions
#   ./00-prereqs.sh --record  also append versions to ../VERSIONS
source "$(dirname "$0")/env.sh"
require_macos

MACOS_VERSION="$(sw_vers -productVersion)"
CHIP="$(sysctl -n machdep.cpu.brand_string)"
MEM_GIB=$(( $(sysctl -n hw.memsize) / 1024 / 1024 / 1024 ))
log "macOS $MACOS_VERSION / $CHIP / ${MEM_GIB} GiB"

case "$MACOS_VERSION" in
  14.*|15.*) ;;
  26.*) warn "macOS 26: llama.cpp lists the VirtGPU backend as 'Not tested' here. You are the test." ;;
  *)    warn "untested macOS version";;
esac

command -v brew >/dev/null || die "Homebrew is required: https://brew.sh"
xcode-select -p >/dev/null 2>&1 || die "Xcode Command Line Tools required: xcode-select --install"

# krunkit tap provides: krunkit, libkrun-efi, virglrenderer (slp's macOS fork), molten-vk
brew tap | grep -q '^slp/krunkit$' || brew tap slp/krunkit

PKGS=(podman krunkit cmake ninja meson pkg-config python@3.12)
MISSING=()
for p in "${PKGS[@]}"; do
  brew list --versions "$p" >/dev/null 2>&1 || MISSING+=("$p")
done
if ((${#MISSING[@]})); then
  log "installing: ${MISSING[*]}"
  brew install "${MISSING[@]}"
fi

KRUNKIT_VERSION="$("$REAL_KRUNKIT" --version 2>/dev/null | head -1 || brew list --versions krunkit)"
LIBKRUN_EFI_VERSION="$(brew list --versions libkrun-efi 2>/dev/null || echo unknown)"
VIRGL_BREW_VERSION="$(brew list --versions virglrenderer 2>/dev/null || echo unknown)"
PODMAN_VERSION="$(podman --version)"

log "krunkit:       $KRUNKIT_VERSION"
log "libkrun-efi:   $LIBKRUN_EFI_VERSION"
log "virglrenderer: $VIRGL_BREW_VERSION (brew, will be overridden by 30-install-virgl-override.sh)"
log "podman:        $PODMAN_VERSION"

# krunkit must carry the hypervisor entitlement and disable-library-validation
# (the latter is what lets us swap in our own unsigned virglrenderer dylib).
if codesign -d --entitlements - "$REAL_KRUNKIT" 2>/dev/null | grep -q 'disable-library-validation'; then
  log "krunkit entitlements OK (disable-library-validation present)"
else
  warn "krunkit lacks com.apple.security.cs.disable-library-validation; dylib override may be refused."
  warn "re-sign with: codesign --force -s - --entitlements <krunkit.entitlements> $REAL_KRUNKIT"
fi

if [[ "${1:-}" == "--record" ]]; then
  {
    echo
    echo "# recorded by 00-prereqs.sh on $(date -u +%Y-%m-%dT%H:%MZ)"
    echo "KRUNKIT_VERSION=\"$KRUNKIT_VERSION\""
    echo "LIBKRUN_EFI_VERSION=\"$LIBKRUN_EFI_VERSION\""
    echo "PODMAN_VERSION=\"$PODMAN_VERSION\""
    echo "MACOS_VERSION=\"$MACOS_VERSION\""
    echo "CHIP=\"$CHIP\""
  } >> "$KIT_ROOT/VERSIONS"
  log "versions appended to VERSIONS"
fi
