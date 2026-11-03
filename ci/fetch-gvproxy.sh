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
