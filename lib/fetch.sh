# shellcheck shell=bash
# virtgpu fetch: downloads a release from the private GitHub repo with the read-only PAT and the
# pinned FCOS image from Fedora; verifies SHA-256 before anything is used.

gh_curl() { # <url> [curl args...]  (adds the PAT and GitHub headers; the PAT never appears in argv)
  local url="$1"; shift
  [[ -r "$PAT_FILE" ]] || die "PAT missing: $PAT_FILE (fine-grained, Contents: read)"
  [[ "$(stat -f %Lp "$PAT_FILE")" == 600 ]] || die "$PAT_FILE must be mode 600"
  local hdr="$SECRETS/.gh-headers"
  (umask 077; printf 'Authorization: Bearer %s\n' "$(tr -d '\n' < "$PAT_FILE")" > "$hdr")
  /usr/bin/curl -fsSL --retry 3 -H "@$hdr" -H "X-GitHub-Api-Version: 2022-11-28" "$@" "$url"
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
  local tag="${1:-}"; [[ -n "$tag" ]] || die "usage: ggml-virt fetch <tag>"
  [[ "$tag" =~ ^v[A-Za-z0-9._-]+$ ]] || die "fetch: bad tag '$tag'"
  local dest="$RELEASES/$tag" dl="$MACHINE/fetch-$tag.tmp" line id name
  rm -rf "${dl:?}"; mkdir -p "$dl"
  log "release $GH_REPO $tag"
  release_assets "$tag" > "$dl/assets.txt"
  [[ -s "$dl/assets.txt" ]] || die "no assets found for tag $tag"
  while read -r id name; do
    [[ "$id" =~ ^[0-9]+$ && "$name" =~ ^[A-Za-z0-9._-]+$ ]] || { warn "skipping odd asset: $id $name"; continue; }
    log "  $name"
    download_asset "$id" "$dl/$name"
  done < "$dl/assets.txt"
  local tarball; tarball="$(ls "$dl"/ggml-virt-macos-arm64-*.tar.gz 2>/dev/null | head -1)"
  [[ -n "$tarball" ]] || die "bundle tarball not in release"
  verify_sha_file "$tarball" "$tarball.sha256"
  local guest; guest="$(ls "$dl"/guest-image-*.oci.tar 2>/dev/null | head -1)"
  [[ -n "$guest" ]] && verify_sha_file "$guest" "$guest.sha256"
  # extract next to the destination, then swap in: a failed fetch never leaves a half bundle
  local stage="$dest.new"; rm -rf "${stage:?}"; mkdir -p "$stage"
  /usr/bin/tar -xzf "$tarball" -C "$stage" --strip-components 1
  local devtar; devtar="$(ls "$dl"/ggml-virt-devtools-*.tar.gz 2>/dev/null | head -1)"
  if [[ -n "$devtar" ]]; then verify_sha_file "$devtar" "$devtar.sha256"; /usr/bin/tar -xzf "$devtar" -C "$stage" --strip-components 1; log "devtools overlay extracted (llama-bench)"; fi
  [[ -n "$guest" ]] && mv "$guest" "$stage/guest-image.oci.tar"
  cp "$dl/manifest.json" "$stage/manifest.json" 2>/dev/null || true
  cp "$dl/fcos.json" "$stage/fcos.json" 2>/dev/null || true
  rm -rf "${dl:?}"
  rm -rf "${dest:?}"; mv "$stage" "$dest"
  ln -sfn "$dest" "$CURRENT"
  log "installed $dest; $CURRENT -> $dest"
  fetch_fcos
}

# FCOS raw.gz is fetched from Fedora directly (CI verified the GPG signature of this exact file
# and pinned its SHA-256 in VERSIONS).
fetch_fcos() {
  [[ -n "${FCOS_RAW_GZ_URL:-}" ]] || { warn "no FCOS pin in VERSIONS"; return; }
  local gz="$MACHINE/fcos-$FCOS_RELEASE.raw.gz"
  if [[ -f "$gz" ]] && [[ "$(sha256_of "$gz")" == "$FCOS_RAW_GZ_SHA256" ]]; then log "FCOS $FCOS_RELEASE present"; return; fi
  log "downloading FCOS $FCOS_RELEASE"
  /usr/bin/curl -fsSL --retry 3 -o "$gz.part" "$FCOS_RAW_GZ_URL"
  [[ "$(sha256_of "$gz.part")" == "$FCOS_RAW_GZ_SHA256" ]] || die "FCOS sha256 mismatch"
  mv "$gz.part" "$gz"; log "sha256 ok: $(basename "$gz")"
}
