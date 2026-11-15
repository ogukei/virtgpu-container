# shellcheck shell=bash
# Shared setup for .github/workflows/ci/*.sh. Source, do not execute. Runs on the GitHub-hosted macos-26 runner
# (Apple Silicon) unless noted; Linux-only scripts say so at the top.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
# shellcheck source=../../../VERSIONS
source "$ROOT/VERSIONS"

# Each stage keeps its files in a directory of its own under $WORK: compile/ for the jobs that
# build (the host job and the guest image job; the directories below), sign/ for sign-bundle.sh,
# release/ for make-tap-files.sh, pins/ for scan-pins.sh.
WORK="${WORK:-$ROOT/.work}"
SRC="$WORK/compile/src"            # upstream checkouts
BUILD="$WORK/compile/build"        # out-of-tree build directories and other intermediate files
STAGING="$WORK/compile/staging"    # install prefix for our own libraries (lib/, include/, lib/pkgconfig/)
BUNDLE="$WORK/compile/bundle"      # holds the app bundle being assembled, $BUNDLE/$APP_NAME
OUT="$WORK/compile/out"            # artifacts to upload
APP_NAME="VirtgpuContainer.app"
BREW_PREFIX="${BREW_PREFIX:-/opt/homebrew}"
JOBS="${JOBS:-$(sysctl -n hw.ncpu 2>/dev/null || nproc)}"

# every compiler honours this (clang, rustc, cc-rs); cmake gets it explicitly as well
export MACOSX_DEPLOYMENT_TARGET="$MACOS_MIN"

mkdir -p "$SRC" "$BUILD" "$STAGING/lib/pkgconfig" "$STAGING/include" "$BUNDLE" "$OUT"

log()  { printf '\033[1;34m[ci]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[ci]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[ci]\033[0m %s\n' "$*" >&2; exit 1; }

require_macos() {
  [[ "$(uname -s)" == "Darwin" && "$(uname -m)" == "arm64" ]] || die "this script runs on an Apple Silicon macOS runner"
}

sha256_of() { shasum -a 256 "$1" | cut -d' ' -f1; }

# sha256_check <file> <expected>; empty expected = print and accept (first-run pinning)
sha256_check() {
  local f="$1" want="$2" got
  got="$(sha256_of "$f")"
  if [[ -z "$want" ]]; then
    warn "no pin for $(basename "$f"); observed sha256 $got (add it to VERSIONS)"
  elif [[ "$got" != "$want" ]]; then
    die "sha256 mismatch for $f: got $got want $want"
  else
    log "sha256 ok: $(basename "$f")"
  fi
}

# Clone-or-update a repo and check out one commit. The ref (a tag or a branch) only says what to
# fetch; what is built is the commit. Usage: checkout_ref <dir> <repo> <tag-or-branch> <commit>
checkout_ref() {
  local dir="$1" repo="$2" ref="$3" commit="${4:?checkout_ref: no commit for $2}"
  if [[ ! -d "$dir/.git" ]]; then
    log "cloning $repo -> $dir"
    git clone --filter=blob:none "$repo" "$dir"
  fi
  git -C "$dir" fetch --quiet origin "$ref"
  git -C "$dir" checkout --quiet --detach "$commit"
  log "$(basename "$dir") @ $(git -C "$dir" rev-parse --short HEAD) ($(git -C "$dir" log -1 --format=%cd --date=short))"
}

# The guest image's identity: the pinned llama.cpp commit, then a hash of everything the image is
# built from (the Containerfile, the script that builds it, the pins it is given). The image
# carries it as a label and the bundle's manifest names it; `up` loads the image into the VM when
# the two differ. The image is rebuilt when this changes, not for every release.
guest_image_id() {
  local hash
  hash="$( { cat "$ROOT/guest/Containerfile" "$ROOT/.github/workflows/ci/build-guest-image.sh"
             echo "$GUEST_BASE_IMAGE $LLAMA_CPP_REPO $LLAMA_CPP_COMMIT $VENUS_HW_H_SHA256 $LLAMA_UI_VERSION $LLAMA_UI_SHA256"
           } | shasum -a 256 )"
  echo "${LLAMA_CPP_COMMIT:0:8}-${hash:0:12}"
}

# The version of a Homebrew formula as installed (MoltenVK and libepoxy: not pinned, recorded).
brew_version() {
  local got
  got="$(brew list --versions "$1" | awk '{print $2}')"
  [[ -n "$got" ]] || die "the Homebrew formula $1 is not installed (build.yml installs it)"
  echo "$got"
}

# Sign the app bundle $BUNDLE/$APP_NAME as <identity>. "-" is an ad-hoc signature. Anything else
# names a Developer ID certificate in the keychain, and adds what notarization requires: the
# hardened runtime and a timestamp from Apple. The code inside is signed first (the libraries and
# the two helper executables), then the bundle, whose signature covers the CLI and seals every
# other file. krunkit carries the hypervisor entitlement. With a Developer ID, every library it
# loads is signed by the same team, so library validation stays on; the ad-hoc variant of the
# entitlements keeps it off, as before.
sign_bundle() {
  local identity="$1" app="$BUNDLE/$APP_NAME" f opts entitlements
  if [[ "$identity" == "-" ]]; then
    opts=(--force --timestamp=none -s -)
    entitlements="krunkit-adhoc.entitlements"
  else
    opts=(--force --timestamp --options runtime -s "$identity")
    entitlements="krunkit.entitlements"
  fi
  for f in "$app"/Contents/Frameworks/*.dylib "$app"/Contents/MacOS/gvproxy; do
    [[ -L "$f" ]] || codesign "${opts[@]}" "$f"
  done
  codesign "${opts[@]}" --entitlements "$ROOT/.github/workflows/ci/$entitlements" "$app/Contents/MacOS/krunkit"
  codesign "${opts[@]}" "$app"
  codesign --verify --deep --strict "$app"
}

# The app bundle as the release asset in $OUT: the tarball (the app at its top level), its
# SHA-256, and a copy of the manifest.
pack_bundle() {
  local tag="$1" tarball
  tarball="$OUT/virtgpu-container-macos-arm64-$tag.tar.gz"
  tar -C "$BUNDLE" -czf "$tarball" "$APP_NAME"
  sha256_of "$tarball" > "$tarball.sha256"
  cp "$BUNDLE/$APP_NAME/Contents/Resources/manifest.json" "$OUT/manifest.json"
  log "bundle: $tarball ($(du -h "$tarball" | cut -f1))"
}
