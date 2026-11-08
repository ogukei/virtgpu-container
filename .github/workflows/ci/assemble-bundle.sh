#!/usr/bin/env bash
# Assemble the relocatable bundle from $STAGING + Homebrew build inputs, rewrite install names
# to @rpath, verify nothing points outside the bundle, sign, write manifest.json, tar it.
#   SIGN_IDENTITY   "-" (ad-hoc, default, phase 1) or a "Developer ID Application: ..." identity
source "$(dirname "$0")/common.sh"
require_macos
SIGN_IDENTITY="${SIGN_IDENTITY:--}"
TAG="${BUNDLE_TAG:-${GITHUB_REF_NAME:-dev}}"

rm -rf "$BUNDLE"; install -d "$BUNDLE/bin" "$BUNDLE/lib" "$BUNDLE/share/krunkit" "$BUNDLE/profiles"

# ---- collect ------------------------------------------------------------------------------
# The bundle holds what the VM path needs: the virtgpu-container CLI (Rust; also the Ignition server and
# port forwarder), krunkit, gvproxy, virglrenderer, libkrun, MoltenVK, libepoxy, and the GGML
# backend + Metal + base.
for b in virtgpu-container krunkit gvproxy; do
  [[ -x "$STAGING/bin/$b" ]] || die "missing $STAGING/bin/$b"
  cp "$STAGING/bin/$b" "$BUNDLE/bin/$b"
done
cp "$STAGING/share/krunkit/KRUN_EFI.silent.fd" "$BUNDLE/share/krunkit/"
# our libraries (dereference symlinks; keep the versioned file + the names dyld will look for)
cp -L "$STAGING/lib/libvirglrenderer.1.dylib" "$BUNDLE/lib/"
cp -L "$STAGING/lib/libkrun-efi.1.dylib" "$BUNDLE/lib/"
# ggml: copy symlinks as symlinks (one file per library, not three copies)
cp -R "$STAGING"/lib/libggml-virtgpu-backend*.dylib "$STAGING"/lib/libggml-metal*.dylib "$STAGING"/lib/libggml-base*.dylib "$BUNDLE/lib/"
# Homebrew build inputs, bundled and re-signed (never loaded from /opt/homebrew at runtime)
cp -L "$BREW_PREFIX/opt/molten-vk/lib/libMoltenVK.dylib" "$BUNDLE/lib/"
cp -L "$BREW_PREFIX/opt/libepoxy/lib/libepoxy.0.dylib" "$BUNDLE/lib/"
# profiles
cp "$ROOT"/profiles/* "$BUNDLE/profiles/"
cp "$ROOT/VERSIONS" "$BUNDLE/VERSIONS"
# license of the CLI and the notices for everything else in the bundle
cp "$ROOT/LICENSE" "$ROOT/NOTICE" "$BUNDLE/"
cp -R "$ROOT/THIRD_PARTY_LICENSES" "$BUNDLE/THIRD_PARTY_LICENSES"

# ---- relocate: every Mach-O gets @rpath ids and @rpath dependencies -------------------------
rpaths_of() { otool -arch arm64 -l "$1" | awk '$1 == "cmd" && $2 == "LC_RPATH" { getline; getline; print $2 }'; }
relocate() { # <file> <rpath>
  local f="$1" rpath="$2" dep base
  if [[ "$f" == *.dylib ]]; then install_name_tool -id "@rpath/$(basename "$f")" "$f"; fi
  while read -r dep; do
    case "$dep" in
      /usr/lib/*|/System/*|@rpath/*|@loader_path/*|@executable_path/*) continue;;
    esac
    base="$(basename "$dep")"
    # map versioned names we ship under a different file name
    case "$base" in
      libkrun.dylib|libkrun.1.dylib|libkrun-efi.*.dylib) base=libkrun-efi.1.dylib;;
      libepoxy.dylib) base=libepoxy.0.dylib;;
      libvirglrenderer.dylib) base=libvirglrenderer.1.dylib;;
    esac
    [[ -f "$BUNDLE/lib/$base" ]] || die "$f depends on $dep but $base is not in the bundle"
    install_name_tool -change "$dep" "@rpath/$base" "$f"
  done < <(otool -arch arm64 -L "$f" | tail -n +2 | awk '{print $1}')
  # absolute rpaths (the CI build directory) would be searched before the bundle: drop them
  while read -r dep; do install_name_tool -delete_rpath "$dep" "$f"; done < <(rpaths_of "$f" | grep -v '^@')
  install_name_tool -add_rpath "$rpath" "$f" 2>/dev/null || true
}
for f in "$BUNDLE"/lib/*.dylib; do [[ -L "$f" ]] || relocate "$f" "@loader_path"; done
for f in krunkit gvproxy; do relocate "$BUNDLE/bin/$f" "@executable_path/../lib"; done

# ---- verify: no reference outside the bundle / system ---------------------------------------
bad=0
for f in "$BUNDLE"/lib/*.dylib "$BUNDLE"/bin/*; do
  [[ -L "$f" ]] && continue
  if otool -arch arm64 -L "$f" | tail -n +2 | awk '{print $1}' | grep -Ev '^(/usr/lib/|/System/|@rpath/)' ; then
    warn "external reference in $f"; bad=1
  fi
  if rpaths_of "$f" | grep -v '^@'; then
    warn "absolute rpath in $f"; bad=1
  fi
done
[[ $bad -eq 0 ]] || die "bundle is not self-contained"

# ---- deployment target: every Mach-O must run on macOS $MACOS_MIN (minos <= MACOS_MIN) --------
minos_of() { otool -arch arm64 -l "$1" | awk '$1 == "minos" { print $2; exit }'; }
version_le() { [[ "$(printf '%s\n%s\n' "$1" "$2" | sort -t. -k1,1n -k2,2n -k3,3n | head -1)" == "$1" ]]; }
for f in "$BUNDLE"/lib/*.dylib "$BUNDLE"/bin/*; do
  [[ -L "$f" ]] && continue
  m="$(minos_of "$f")"
  [[ -n "$m" ]] || { warn "no minos in $f"; bad=1; continue; }
  version_le "$m" "$MACOS_MIN" || { warn "$f requires macOS $m (> $MACOS_MIN)"; bad=1; }
  log "minos $m  ${f#$BUNDLE/}"
done
[[ $bad -eq 0 ]] || die "bundle does not run on macOS $MACOS_MIN"

# ---- sign ----------------------------------------------------------------------------------
sign_opts=(--force --timestamp=none -s "$SIGN_IDENTITY")
[[ "$SIGN_IDENTITY" != "-" ]] && sign_opts=(--force --timestamp --options runtime -s "$SIGN_IDENTITY")
for f in "$BUNDLE"/lib/*.dylib "$BUNDLE"/bin/gvproxy "$BUNDLE"/bin/virtgpu-container; do
  [[ -L "$f" ]] || codesign "${sign_opts[@]}" "$f"
done
codesign "${sign_opts[@]}" --entitlements "$ROOT/.github/workflows/ci/krunkit.entitlements" "$BUNDLE/bin/krunkit"
codesign --verify --strict "$BUNDLE/bin/krunkit"

# ---- manifest ---------------------------------------------------------------------------
{
  echo '{'
  echo "  \"tag\": \"$TAG\","
  echo "  \"built_at\": \"$(date -u +%Y-%m-%dT%H:%M:%SZ)\","
  echo "  \"macos\": \"$(sw_vers -productVersion)\","
  echo "  \"xcode\": \"$(xcodebuild -version 2>/dev/null | head -1 | awk '{print $2}')\","
  echo "  \"sign_identity\": \"$SIGN_IDENTITY\","
  echo '  "versions": {'
  echo "    \"llama_cpp\": \"$LLAMA_CPP_COMMIT\", \"virgl\": \"$VIRGL_COMMIT\", \"libkrun\": \"$LIBKRUN_TAG\", \"krunkit\": \"$KRUNKIT_TAG\","
  echo "    \"moltenvk\": \"$MOLTENVK_VERSION\", \"libepoxy\": \"$LIBEPOXY_VERSION\", \"gvproxy\": \"$GVPROXY_VERSION\", \"fcos\": \"$FCOS_RELEASE\""
  echo '  },'
  echo '  "licenses": {"llama.cpp":"MIT","virglrenderer":"MIT","libkrun":"Apache-2.0","krunkit":"Apache-2.0","gvproxy":"Apache-2.0","MoltenVK":"Apache-2.0","libepoxy":"MIT","EDK2":"BSD-2-Clause-Patent"},'
  echo '  "files": {'
  first=1
  while read -r f; do
    rel="${f#$BUNDLE/}"
    [[ $first -eq 1 ]] || echo ','
    first=0
    printf '    "%s": "%s"' "$rel" "$(sha256_of "$f")"
  done < <(find "$BUNDLE" -type f ! -name manifest.json | sort)
  echo; echo '  }'; echo '}'
} > "$BUNDLE/manifest.json"

install -d "$OUT"
TARBALL="$OUT/virtgpu-container-macos-arm64-$TAG.tar.gz"
tar -C "$WORK" -czf "$TARBALL" bundle --transform "s,^bundle,virtgpu-container-$TAG," 2>/dev/null \
  || { ( cd "$WORK" && rm -rf "virtgpu-container-$TAG" && cp -R bundle "virtgpu-container-$TAG" && tar -czf "$TARBALL" "virtgpu-container-$TAG" && rm -rf "virtgpu-container-$TAG" ); }
sha256_of "$TARBALL" > "$TARBALL.sha256"
cp "$BUNDLE/manifest.json" "$OUT/manifest.json"

log "bundle: $TARBALL ($(du -h "$TARBALL" | cut -f1))"
otool -L "$BUNDLE/bin/krunkit" | sed 's/^/    /'
