#!/usr/bin/env bash
# Fetch the official gvproxy macOS binary and verify its pinned hash (re-signed at bundle time).
source "$(dirname "$0")/common.sh"
install -d "$STAGING/bin"
curl -fsSL --retry 3 -o "$STAGING/bin/gvproxy" "$GVPROXY_DARWIN_URL"
sha256_check "$STAGING/bin/gvproxy" "$GVPROXY_DARWIN_SHA256"
chmod 755 "$STAGING/bin/gvproxy"
log "gvproxy $GVPROXY_VERSION fetched"
