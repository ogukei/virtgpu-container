#!/usr/bin/env bash
# Fetch the official gvproxy macOS binary and verify its pinned hash (re-signed at bundle time).
source "$(dirname "$0")/common.sh"
install -d "$STAGING/bin"
curl -fsSL --retry 3 -o "$STAGING/bin/gvproxy" "$GVPROXY_DARWIN_URL"
sha256_check "$STAGING/bin/gvproxy" "$GVPROXY_DARWIN_SHA256"
# the release binary is universal; keep only arm64 (verified above as a whole, thinned after)
if lipo -info "$STAGING/bin/gvproxy" 2>/dev/null | grep -q x86_64; then
  lipo -thin arm64 -output "$STAGING/bin/gvproxy.arm64" "$STAGING/bin/gvproxy" && mv "$STAGING/bin/gvproxy.arm64" "$STAGING/bin/gvproxy"
fi
chmod 755 "$STAGING/bin/gvproxy"
log "gvproxy $GVPROXY_VERSION fetched"

# Notices for what the binary statically links. Upstream builds its releases from the vendor/
# directory, so the license files vendored at the tag are those of the modules in the binary;
# the Go standard library (BSD-3-Clause) is taken at the Go version the module declares.
GVPROXY_SRC="$SRC/gvisor-tap-vsock"
checkout_ref "$GVPROXY_SRC" "$GVPROXY_REPO" "$GVPROXY_VERSION" "$GVPROXY_VERSION"
GO_VERSION="$(sed -n 's/^go \([0-9.]*\)$/\1/p' "$GVPROXY_SRC/go.mod" | head -1)"
[[ -n "$GO_VERSION" ]] || die "no go directive in $GVPROXY_SRC/go.mod"
[[ -f "$GVPROXY_SRC/vendor/modules.txt" ]] || die "no vendor/ directory in gvisor-tap-vsock $GVPROXY_VERSION"
RULE="-----------------------------------------------------------------------------------------------"
install -d "$STAGING/licenses"
{
  echo "gvproxy $GVPROXY_VERSION (bin/gvproxy)"
  echo "gvproxy $GVPROXY_VERSION (bin/gvproxy)" | sed 's/./=/g'
  echo
  echo "The Go standard library and the Go modules statically linked into the gvproxy release binary:"
  echo "every license and notice file under vendor/ of github.com/containers/gvisor-tap-vsock at this"
  echo "tag, then vendor/modules.txt with the module versions. Generated at build time by"
  echo ".github/workflows/ci/fetch-gvproxy.sh."
  printf '\n%s\nGo standard library go%s  [BSD-3-Clause]  https://go.dev\n%s\n' "$RULE" "$GO_VERSION" "$RULE"
  curl -fsSL --retry 3 "https://raw.githubusercontent.com/golang/go/go$GO_VERSION/LICENSE"
  echo
  ( cd "$GVPROXY_SRC/vendor" && find . -type f \( -iname 'LICENSE*' -o -iname 'LICENCE*' -o -iname 'COPYING*' -o -iname 'NOTICE*' \) | sort ) \
  | while read -r f; do
      printf '\n%s\n%s\n%s\n' "$RULE" "${f#./}" "$RULE"
      cat "$GVPROXY_SRC/vendor/$f"; echo
    done
  printf '\n%s\nvendor/modules.txt\n%s\n' "$RULE" "$RULE"
  cat "$GVPROXY_SRC/vendor/modules.txt"
} > "$STAGING/licenses/gvproxy-deps.txt"
log "gvproxy dependency licenses -> $STAGING/licenses/gvproxy-deps.txt"
