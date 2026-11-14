#!/usr/bin/env bash
# LINUX jobs of build.yml that use the dev container. Hands the workflow what it needs from VERSIONS:
#   $GITHUB_ENV     the build arguments of .devcontainer/Dockerfile (devcontainer.json reads them
#                   from the environment) and the devcontainer CLI version to install
#   $GITHUB_OUTPUT  name and tag of the image on GHCR
# The tag is a hash of what defines the image: the two files, the build arguments, and the digest
# the Dockerfile's base image has right now. The base is a moving tag; it is not pinned, but when
# Debian publishes a new one the image is built again. The whole of VERSIONS is not in the tag, so
# moving another pin (llama.cpp, say) does not rebuild the image. Needs docker.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../../.."
# shellcheck source=../../../VERSIONS
source ./VERSIONS

{
  echo "RUST_TOOLCHAIN=$RUST_TOOLCHAIN"
  echo "RUSTUP_VERSION=$RUSTUP_VERSION"
  echo "RUSTUP_SHA256_ARM64=$RUSTUP_SHA256_ARM64"
  echo "DEVCONTAINERS_CLI_VERSION=$DEVCONTAINERS_CLI_VERSION"
} >> "$GITHUB_ENV"

base="$(sed -n 's/^FROM \([^ ]*\).*/\1/p' .devcontainer/Dockerfile)"
base_digest="$(docker buildx imagetools inspect "$base" --format '{{.Manifest.Digest}}')"
[[ "$base_digest" == sha256:* ]] || { echo "no digest for the base image '$base'" >&2; exit 1; }
tag="$( { cat .devcontainer/Dockerfile .devcontainer/devcontainer.json
          echo "$RUST_TOOLCHAIN $RUSTUP_VERSION $RUSTUP_SHA256_ARM64 $base_digest"; } | sha256sum | cut -c1-32 )"
{
  echo "name=ghcr.io/${GITHUB_REPOSITORY,,}-devcontainer"
  echo "tag=$tag"
} >> "$GITHUB_OUTPUT"
echo "dev container image: ghcr.io/${GITHUB_REPOSITORY,,}-devcontainer:$tag (base $base @ $base_digest)"
