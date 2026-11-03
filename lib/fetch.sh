# shellcheck shell=bash
# virtgpu fetch / model. Downloads from a private GitHub Release with the read-only PAT, and
# GGUF models from any URL; verifies SHA-256 before anything is used.

gh_curl() { # <url> [curl args...]  (adds the PAT and GitHub headers)
  local url="$1"; shift
  [[ -r "$PAT_FILE" ]] || die "PAT missing: $PAT_FILE (fine-grained, Contents: read)"
  curl -fsSL --retry 3 -H "Authorization: Bearer $(cat "$PAT_FILE")" -H "X-GitHub-Api-Version: 2022-11-28" "$@" "$url"
}

# Print "<asset-id> <name>" lines for a release tag (no jq on a stock Mac: parse the pretty JSON,
# where asset-level keys are indented by 6 spaces and uploader keys by 8).
release_assets() { # <tag>
  gh_curl "https://api.github.com/repos/$GH_REPO/releases/tags/$1" -H "Accept: application/vnd.github+json" \
  | awk '
      /^      "id": /   { sub(/^      "id": /, ""); sub(/,$/, ""); id=$0 }
      /^      "name": / { sub(/^      "name": "/, ""); sub(/",$/, ""); if (id != "") { print id, $0; id="" } }'
}

download_asset() { # <asset-id> <dest>
  gh_curl "https://api.github.com/repos/$GH_REPO/releases/assets/$1" -H "Accept: application/octet-stream" -o "$2"
}

verify_sha_file() { # <file> <file.sha256>
  local want; want="$(cut -d' ' -f1 "$2")"
  [[ "$(sha256_of "$1")" == "$want" ]] || die "sha256 mismatch: $1"
  log "sha256 ok: $(basename "$1")"
}

cmd_fetch() { # <tag>
  local tag="${1:-}"; [[ -n "$tag" ]] || die "usage: virtgpu fetch <tag>"
  local dest="$RELEASES/$tag" dl="$TMPD/fetch-$tag" line id name
  mkdir -p "$dl"
  log "release $GH_REPO $tag"
  release_assets "$tag" > "$dl/assets.txt"
  [[ -s "$dl/assets.txt" ]] || die "no assets found for tag $tag"
  while read -r id name; do
    log "  $name"
    download_asset "$id" "$dl/$name"
  done < "$dl/assets.txt"
  local tarball; tarball="$(ls "$dl"/ggml-virt-macos-arm64-*.tar.gz 2>/dev/null | head -1)"
  [[ -n "$tarball" ]] || die "bundle tarball not in release"
  verify_sha_file "$tarball" "$tarball.sha256"
  local guest; guest="$(ls "$dl"/guest-image-*.oci.tar 2>/dev/null | head -1)"
  [[ -n "$guest" ]] && verify_sha_file "$guest" "$guest.sha256"
  rm -rf "${dest:?}"; mkdir -p "$dest"
  tar -xzf "$tarball" -C "$dest" --strip-components 1
  [[ -n "$guest" ]] && mv "$guest" "$dest/guest-image.oci.tar"
  cp "$dl/manifest.json" "$dest/manifest.json" 2>/dev/null || true
  cp "$dl/fcos.json" "$dest/fcos.json" 2>/dev/null || true
  rm -rf "${dl:?}"
  ln -sfn "releases/$tag" "$KITDIR/current"
  log "installed $dest; current -> releases/$tag"
  fetch_fcos
}

# FCOS raw.gz is fetched from Fedora directly (CI verified the GPG signature of this exact file
# and pinned its SHA-256 in VERSIONS).
fetch_fcos() {
  [[ -n "${FCOS_RAW_GZ_URL:-}" ]] || { warn "no FCOS pin in VERSIONS"; return; }
  local gz="$MACHINE/fcos-$FCOS_RELEASE.raw.gz"
  if [[ -f "$gz" ]] && [[ "$(sha256_of "$gz")" == "$FCOS_RAW_GZ_SHA256" ]]; then log "FCOS $FCOS_RELEASE present"; return; fi
  log "downloading FCOS $FCOS_RELEASE"
  curl -fsSL --retry 3 -o "$gz.part" "$FCOS_RAW_GZ_URL"
  [[ "$(sha256_of "$gz.part")" == "$FCOS_RAW_GZ_SHA256" ]] || die "FCOS sha256 mismatch"
  mv "$gz.part" "$gz"; log "sha256 ok: $(basename "$gz")"
}

cmd_model() { # <url> <sha256> [name]
  local url="${1:-}" sha="${2:-}" name="${3:-}"
  [[ -n "$url" && -n "$sha" ]] || die "usage: virtgpu model <url> <sha256> [filename]"
  name="${name:-$(basename "$url")}"
  local f="$MODELS/$name"
  if [[ -f "$f" ]] && [[ "$(sha256_of "$f")" == "$sha" ]]; then log "model present: $name"; return; fi
  log "downloading $name"
  curl -fsSL --retry 3 -o "$f.part" "$url"
  [[ "$(sha256_of "$f.part")" == "$sha" ]] || die "sha256 mismatch for $name"
  mv "$f.part" "$f"; log "sha256 ok: $name"
}
