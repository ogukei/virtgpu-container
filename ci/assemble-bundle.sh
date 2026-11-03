#!/usr/bin/env bash
# Assemble the relocatable bundle from $STAGING + Homebrew build inputs, rewrite install names
# to @rpath, verify nothing points outside the bundle, sign, write manifest.json, tar it.
#   SIGN_IDENTITY   "-" (ad-hoc, default, phase 1) or a "Developer ID Application: ..." identity
source "$(dirname "$0")/common.sh"
require_macos
SIGN_IDENTITY="${SIGN_IDENTITY:--}"
TAG="${BUNDLE_TAG:-${GITHUB_REF_NAME:-dev}}"

rm -rf "$BUNDLE"; install -d "$BUNDLE/bin" "$BUNDLE/lib" "$BUNDLE/share/krunkit" "$BUNDLE/profiles" "$BUNDLE/libexec"

# ---- collect ------------------------------------------------------------------------------
for b in krunkit gvproxy virtgpu-helper llama-bench; do
  [[ -x "$STAGING/bin/$b" ]] || die "missing $STAGING/bin/$b"
  cp "$STAGING/bin/$b" "$BUNDLE/bin/$b"
done
cp "$STAGING/share/krunkit/KRUN_EFI.silent.fd" "$BUNDLE/share/krunkit/"
# our libraries (dereference symlinks; keep the versioned file + the names dyld will look for)
cp -L "$STAGING/lib/libvirglrenderer.1.dylib" "$BUNDLE/lib/"
cp -L "$STAGING/lib/libkrun-efi.1.dylib" "$BUNDLE/lib/"
cp "$STAGING"/lib/libggml*.dylib "$STAGING"/lib/libllama*.dylib "$BUNDLE/lib/"
# Homebrew build inputs, bundled and re-signed (never loaded from /opt/homebrew at runtime)
cp -L "$BREW_PREFIX/opt/molten-vk/lib/libMoltenVK.dylib" "$BUNDLE/lib/"
cp -L "$BREW_PREFIX/opt/libepoxy/lib/libepoxy.0.dylib" "$BUNDLE/lib/"
# kit scripts and profiles
cp "$ROOT/bin/virtgpu" "$BUNDLE/bin/" 2>/dev/null || warn "bin/virtgpu not present yet"
[[ -d "$ROOT/lib" ]] && cp "$ROOT"/lib/*.sh "$BUNDLE/libexec/" 2>/dev/null || true
cp "$ROOT"/profiles/* "$BUNDLE/profiles/"
cp "$ROOT/VERSIONS" "$BUNDLE/VERSIONS"

# ---- relocate: every Mach-O gets @rpath ids and @rpath dependencies -------------------------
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
  install_name_tool -add_rpath "$rpath" "$f" 2>/dev/null || true
}
for f in "$BUNDLE"/lib/*.dylib; do relocate "$f" "@loader_path"; done
for f in krunkit gvproxy virtgpu-helper llama-bench; do relocate "$BUNDLE/bin/$f" "@executable_path/../lib"; done

# ---- verify: no reference outside the bundle / system ---------------------------------------
bad=0
for f in "$BUNDLE"/lib/*.dylib "$BUNDLE"/bin/krunkit "$BUNDLE"/bin/gvproxy "$BUNDLE"/bin/virtgpu-helper "$BUNDLE"/bin/llama-bench; do
  if otool -arch arm64 -L "$f" | tail -n +2 | awk '{print $1}' | grep -Ev '^(/usr/lib/|/System/|@rpath/)' ; then
    warn "external reference in $f"; bad=1
  fi
done
[[ $bad -eq 0 ]] || die "bundle is not self-contained"

# ---- sign ----------------------------------------------------------------------------------
sign_opts=(--force --timestamp=none -s "$SIGN_IDENTITY")
[[ "$SIGN_IDENTITY" != "-" ]] && sign_opts=(--force --timestamp --options runtime -s "$SIGN_IDENTITY")
for f in "$BUNDLE"/lib/*.dylib "$BUNDLE"/bin/gvproxy "$BUNDLE"/bin/virtgpu-helper "$BUNDLE"/bin/llama-bench; do
  codesign "${sign_opts[@]}" "$f"
done
codesign "${sign_opts[@]}" --entitlements "$ROOT/ci/krunkit.entitlements" "$BUNDLE/bin/krunkit"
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
TARBALL="$OUT/ggml-virt-macos-arm64-$TAG.tar.gz"
tar -C "$WORK" -czf "$TARBALL" bundle --transform "s,^bundle,ggml-virt-$TAG," 2>/dev/null \
  || { ( cd "$WORK" && rm -rf "ggml-virt-$TAG" && cp -R bundle "ggml-virt-$TAG" && tar -czf "$TARBALL" "ggml-virt-$TAG" && rm -rf "ggml-virt-$TAG" ); }
sha256_of "$TARBALL" > "$TARBALL.sha256"
cp "$BUNDLE/manifest.json" "$OUT/manifest.json"
log "bundle: $TARBALL ($(du -h "$TARBALL" | cut -f1))"
otool -L "$BUNDLE/bin/krunkit" | sed 's/^/    /'
