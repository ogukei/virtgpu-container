#!/usr/bin/env bash
# Build the virtgpu-container CLI (Rust; also the kit's Ignition server and port forwarder) into
# $STAGING/bin. The toolchain is pinned by rust-toolchain.toml (and recorded in VERSIONS).
source "$(dirname "$0")/common.sh"
require_macos
command -v cargo >/dev/null || die "cargo missing"
TAG="${BUNDLE_TAG:-${GITHUB_REF_NAME:-dev}}"
( cd "$ROOT" && rustc --version | grep -q "^rustc $RUST_TOOLCHAIN " ) || die "rustc is not $RUST_TOOLCHAIN (rust-toolchain.toml)"
( cd "$ROOT" && VIRTGPU_CONTAINER_VERSION="$TAG" cargo build --release --locked )
install -d "$STAGING/bin"
cp "$ROOT/target/release/virtgpu-container" "$STAGING/bin/virtgpu-container"
"$STAGING/bin/virtgpu-container" --version
log "cli build OK"
