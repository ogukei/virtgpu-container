#!/usr/bin/env bash
# Build virtgpu-helper (Go, static, no cgo) into $STAGING/bin.
source "$(dirname "$0")/common.sh"
require_macos
command -v go >/dev/null || die "go missing"
install -d "$STAGING/bin"
( cd "$ROOT/helper" && CGO_ENABLED=0 GOFLAGS=-trimpath go build -ldflags="-s -w -buildid=" -o "$STAGING/bin/virtgpu-helper" . )
"$STAGING/bin/virtgpu-helper" version
log "helper build OK"
