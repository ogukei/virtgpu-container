# Dev container: the environment for .github/workflows/ci/check.sh (rustfmt, clippy for Linux and
# for aarch64-apple-darwin, the unit tests, shellcheck). The release itself is built on macOS.
#
# The versions come from ../VERSIONS as build arguments (bootstrap.sh passes them). There are no
# defaults here: a build that was not given them stops at the first step instead of quietly
# building something else.
FROM debian:trixie-slim

ARG RUST_TOOLCHAIN
ARG RUSTUP_VERSION
ARG RUSTUP_SHA256_ARM64

ENV DEBIAN_FRONTEND=noninteractive \
    RUSTUP_HOME=/usr/local/rustup \
    CARGO_HOME=/usr/local/cargo \
    PATH=/usr/local/cargo/bin:$PATH

# arm64 only: the product runs on Apple Silicon, so that is what a contributor's Docker and the
# CI runner are, and VERSIONS pins rustup-init for that architecture alone.
RUN : "${RUST_TOOLCHAIN:?}" "${RUSTUP_VERSION:?}" "${RUSTUP_SHA256_ARM64:?}" \
 && arch="$(dpkg --print-architecture)" \
 && if [ "$arch" != arm64 ]; then echo "this image is arm64 only (got $arch)" >&2; exit 1; fi \
 && apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates curl git build-essential shellcheck \
 && rm -rf /var/lib/apt/lists/*

# Rust the way the official rust image installs it (rustup-init checked against its SHA-256), with
# what rust-toolchain.toml names, and without that image's final `chmod -R a+w`: the toolchain stays
# root-owned and read-only for the user below. aarch64-apple-darwin is the standard library only;
# clippy does not link, so no macOS SDK or linker is needed.
RUN curl -fsSLo /tmp/rustup-init \
      "https://static.rust-lang.org/rustup/archive/${RUSTUP_VERSION}/aarch64-unknown-linux-gnu/rustup-init" \
 && echo "${RUSTUP_SHA256_ARM64} */tmp/rustup-init" | sha256sum -c - \
 && chmod +x /tmp/rustup-init \
 && /tmp/rustup-init -y --no-modify-path --profile minimal --default-toolchain "${RUST_TOOLCHAIN}" \
      --default-host aarch64-unknown-linux-gnu --component rustfmt,clippy --target aarch64-apple-darwin \
 && rm /tmp/rustup-init \
 && rustc --version

# Everything in the running container is done by an unprivileged user, so the installed packages
# and the toolchain are out of its reach; cargo's download cache moves to its home. The mount
# points of the named volumes (devcontainer.json) are created here so that a new volume starts out
# writable by the user. /workspace/target is writable for any uid: the devcontainer tools change
# the user's uid to the host's and then re-own only the home directory.
RUN useradd --create-home --uid 1000 --shell /bin/bash dev \
 && mkdir -p /workspace/target /home/dev/.cargo/registry /home/dev/.cargo/git \
 && chown -R dev:dev /workspace /home/dev/.cargo \
 && chmod 0777 /workspace/target
ENV CARGO_HOME=/home/dev/.cargo
USER dev
WORKDIR /workspace
