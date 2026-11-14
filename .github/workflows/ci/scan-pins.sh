#!/usr/bin/env bash
# LINUX (pins workflow). Look up the upstream release of every pin in VERSIONS and write the newer
# ones into one of two copies of VERSIONS, which pins.yml commits and turns into two PRs:
#   update  minor / patch updates (patch only for 0.x), published at least COOLDOWN_DAYS ago, hashes
#           recomputed: safe to merge as they are
#   review  everything else that the scan can write (majors, llama.cpp releases, virglrenderer, the next
#           Fedora, Rust): each needs a decision and a test on hardware
# What the scan cannot write (a patch that no longer applies, an upstream MR that changed state) is
# listed for the issue. Rust crates and GitHub Actions are Dependabot's (.github/dependabot.yml).
#
# Only queries and downloads; never runs anything it fetched. Needs: curl, jq, gh (GH_TOKEN), git.
# Output: $WORK/pins/{update,review}/VERSIONS (review also carries rust-toolchain.toml),
# $WORK/pins/{update,review,manual}.md (one line per item).
#
#   URGENT="gvproxy fcos" .github/workflows/ci/scan-pins.sh     # take these without the wait (a security fix)
source "$(dirname "$0")/common.sh"

COOLDOWN_DAYS="${COOLDOWN_DAYS:-7}"
URGENT="${URGENT:-}"
KNOWN="fcos gvproxy libkrun krunkit llama moltenvk libepoxy rustup devcontainer"
for c in $URGENT; do
  [[ " $KNOWN " == *" $c "* ]] || die "URGENT: unknown component '$c' (one of: $KNOWN)"
done

PINS="$WORK/pins"
rm -rf "${PINS:?}" && mkdir -p "$PINS/update" "$PINS/review"
cp "$ROOT/VERSIONS" "$PINS/update/VERSIONS"
cp "$ROOT/VERSIONS" "$ROOT/rust-toolchain.toml" "$PINS/review/"
: > "$PINS/update.md"; : > "$PINS/review.md"; : > "$PINS/manual.md"
NOW="$(date -u +%s)"

# note <update|review|manual> <text>
note() { printf -- '- %s\n' "${*:2}" >> "$PINS/$1.md"; log "$1: ${*:2}"; }
manual() { note manual "$@"; }

# set_pin KIND KEY VALUE: rewrite KEY="..." in the KIND copy of VERSIONS, keeping any trailing comment.
# Never empty: an empty hash would make CI accept any file.
set_pin() {
  [[ -n "$3" ]] || die "set_pin $2: empty value"
  grep -q "^$2=\"" "$PINS/$1/VERSIONS" || die "VERSIONS has no $2"
  sed -i -E "s|^($2=)\"[^\"]*\"|\1\"$3\"|" "$PINS/$1/VERSIONS"
}

# old_enough <component> <epoch>: published COOLDOWN_DAYS ago, or named in URGENT
old_enough() {
  [[ " $URGENT " == *" $1 "* ]] && return 0
  (( NOW - $2 >= COOLDOWN_DAYS * 86400 ))
}
age_days() { echo $(( (NOW - $1) / 86400 )); }

# semver parts of "v1.2.3" / "1.2.3"
ver() { local v="${1#v}"; v="${v%%-*}"; IFS=. read -r MAJ MIN PAT <<< "$v"; MAJ="${MAJ:-0}" MIN="${MIN:-0}" PAT="${PAT:-0}"; }
# kind_of OLD NEW: "update" for the same major (same major.minor for 0.x), else "review"
kind_of() {
  ver "$1"; local om="$MAJ" on="$MIN"
  ver "$2"
  if [[ "$MAJ" == "$om" && ( "$om" != 0 || "$MIN" == "$on" ) ]]; then echo update; else echo review; fi
}

# latest_release OWNER/REPO -> "tag epoch" of the newest non-prerelease release
latest_release() {
  gh api "repos/$1/releases/latest" --jq '"\(.tag_name) \(.published_at | fromdateiso8601)"'
}
sha256() { [[ -s "$1" ]] && sha256sum "$1" | cut -d' ' -f1; }
# tag_commit OWNER/REPO TAG -> the commit the tag names now
tag_commit() { gh api "repos/$1/commits/$2" --jq .sha; }
# moved LABEL OWNER/REPO TAG COMMIT: for a tag that is already pinned, say so when upstream has made
# it name another commit. The build is not affected (it checks out COMMIT), but someone should look.
moved() {
  local now
  now="$(tag_commit "$2" "$3")" && [[ -n "$now" ]] || return 1
  [[ "$now" == "$4" ]] || manual "$1: upstream moved the tag $3 from ${4:0:8} to ${now:0:8}; the pin still builds ${4:0:8}"
}

# ---- Fedora CoreOS (stable stream; the OCI image of the same release for in-place updates) ----
fcos() {
  local stream rel sha tag_json digest t kind
  stream="$(curl -fsSL https://builds.coreos.fedoraproject.org/streams/stable.json)" || return 1
  rel="$(jq -r '.architectures.aarch64.artifacts.applehv.release // empty' <<< "$stream")"
  sha="$(jq -r '.architectures.aarch64.artifacts.applehv.formats["raw.gz"].disk.sha256 // empty' <<< "$stream")"
  [[ -n "$rel" && -n "$sha" ]] || return 1
  [[ "$rel" == "$FCOS_RELEASE" ]] && return 0
  tag_json="$(curl -fsSL "https://quay.io/api/v1/repository/fedora/fedora-coreos/tag/?specificTag=$rel&onlyActiveTags=true")" || return 1
  digest="$(jq -r '.tags[0].manifest_digest // empty' <<< "$tag_json")"
  t="$(jq -r '.tags[0].start_ts // empty' <<< "$tag_json")"
  [[ -n "$digest" && -n "$t" ]] || { log "fcos: $rel has no image on quay.io yet; waiting"; return 0; }
  if ! old_enough fcos "$t"; then
    log "fcos: $rel is $(age_days "$t") days old; waiting"; return 0
  fi
  kind="$(kind_of "$FCOS_RELEASE" "$rel")"
  set_pin "$kind" FCOS_RELEASE "$rel"
  set_pin "$kind" FCOS_RAW_GZ_SHA256 "$sha"
  set_pin "$kind" FCOS_IMAGE_DIGEST "$digest"
  if [[ "$kind" == review ]]; then
    note review "Fedora CoreOS $FCOS_RELEASE -> $rel: new Fedora major (check the update barriers: https://builds.coreos.fedoraproject.org/updates?stream=stable)"
  else
    note update "Fedora CoreOS $FCOS_RELEASE -> $rel (stable since $(age_days "$t") days; existing VMs follow on \`up\`)"
  fi
}

# ---- gvproxy (official darwin binary) ----------------------------------------------------------
gvproxy() {
  local tag t f sum kind
  read -r tag t < <(latest_release containers/gvisor-tap-vsock) && [[ -n "$tag" ]] || return 1
  if [[ "$tag" == "$GVPROXY_VERSION" ]]; then moved gvproxy containers/gvisor-tap-vsock "$tag" "$GVPROXY_COMMIT"; return; fi
  if ! old_enough gvproxy "$t"; then
    log "gvproxy: $tag is $(age_days "$t") days old; waiting"; return 0
  fi
  f="$PINS/gvproxy-darwin"
  curl -fsSL -o "$f" "https://github.com/containers/gvisor-tap-vsock/releases/download/$tag/gvproxy-darwin" || return 1
  sum="$(sha256 "$f")" || return 1
  kind="$(kind_of "$GVPROXY_VERSION" "$tag")"
  set_pin "$kind" GVPROXY_VERSION "$tag"
  set_pin "$kind" GVPROXY_DARWIN_SHA256 "$sum"
  set_pin "$kind" GVPROXY_COMMIT "$(tag_commit containers/gvisor-tap-vsock "$tag")"
  note "$kind" "gvproxy $GVPROXY_VERSION -> $tag"
}

# ---- libkrun --------------------------------------------------------------------------------------
libkrun() {
  local tag t kind
  read -r tag t < <(latest_release containers/libkrun) && [[ -n "$tag" ]] || return 1
  if [[ "$tag" == "$LIBKRUN_TAG" ]]; then moved libkrun containers/libkrun "$tag" "$LIBKRUN_COMMIT"; return; fi
  if ! old_enough libkrun "$t"; then
    log "libkrun: $tag is $(age_days "$t") days old; waiting"; return 0
  fi
  kind="$(kind_of "$LIBKRUN_TAG" "$tag")"
  set_pin "$kind" LIBKRUN_TAG "$tag"
  set_pin "$kind" LIBKRUN_COMMIT "$(tag_commit containers/libkrun "$tag")"
  note "$kind" "libkrun $LIBKRUN_TAG -> $tag"
}

# ---- krunkit (+ the EDK2 firmware it carries, + our patches must still apply) --------------------
krunkit() {
  local tag t dir fd p sum kind
  read -r tag t < <(latest_release containers/krunkit) && [[ -n "$tag" ]] || return 1
  if [[ "$tag" == "$KRUNKIT_TAG" ]]; then moved krunkit containers/krunkit "$tag" "$KRUNKIT_COMMIT"; return; fi
  if ! old_enough krunkit "$t"; then
    log "krunkit: $tag is $(age_days "$t") days old; waiting"; return 0
  fi
  dir="$PINS/krunkit"
  git clone --quiet --depth 1 --branch "$tag" "$KRUNKIT_REPO" "$dir" || return 1
  for p in "$ROOT"/.github/workflows/ci/patches/krunkit/*.patch; do
    if ! git -C "$dir" apply --check "$p" 2>/dev/null; then
      manual "krunkit $KRUNKIT_TAG -> $tag: .github/workflows/ci/patches/krunkit/$(basename "$p") no longer applies (rebase it, or drop it if krunkit made the change)"
      return 0
    fi
  done
  fd="$dir/edk2/KRUN_EFI.silent.fd"
  sum="$(sha256 "$fd")" || { manual "krunkit $KRUNKIT_TAG -> $tag: edk2/KRUN_EFI.silent.fd is gone"; return 0; }
  kind="$(kind_of "$KRUNKIT_TAG" "$tag")"
  set_pin "$kind" KRUNKIT_TAG "$tag"
  set_pin "$kind" KRUNKIT_COMMIT "$(git -C "$dir" rev-parse HEAD)"   # the clone above is of that tag
  set_pin "$kind" EDK2_FD_SHA256 "$sum"
  note "$kind" "krunkit $KRUNKIT_TAG -> $tag (patches apply; EDK2 firmware re-hashed)"
}

# ---- llama.cpp (release tags) --------------------------------------------------------------------
# Always for review, minor and patch releases too: upstream's version numbers promise the public C
# API, not the GGML-VirtGPU path between guest and host, and only hardware can test that path.
# A release tag names one nightly build (nightly-tag.txt of the release); the web UI archive of
# that build is the one the llama.cpp build embeds in the guest image, so it moves with the tag.
llama() {
  local tag t commit ui f sum
  read -r tag t < <(latest_release ggml-org/llama.cpp) && [[ -n "$tag" ]] || return 1
  if [[ "$tag" == "$LLAMA_CPP_TAG" ]]; then moved llama.cpp ggml-org/llama.cpp "$tag" "$LLAMA_CPP_COMMIT"; return; fi
  if ! old_enough llama "$t"; then
    log "llama.cpp: $tag is $(age_days "$t") days old; waiting"; return 0
  fi
  commit="$(tag_commit ggml-org/llama.cpp "$tag")" && [[ -n "$commit" ]] || return 1
  ui="$(gh release download "$tag" --repo ggml-org/llama.cpp --pattern nightly-tag.txt --output - | tr -d '[:space:]')" \
    && [[ "$ui" =~ ^b[0-9]+$ ]] || return 1
  f="$PINS/llama-ui.tar.gz"
  curl -fsSL -o "$f" "https://huggingface.co/buckets/ggml-org/llama-ui/resolve/$ui/dist.tar.gz?download=true" || return 1
  sum="$(sha256 "$f")" || return 1
  set_pin review LLAMA_CPP_TAG "$tag"
  set_pin review LLAMA_CPP_COMMIT "$commit"
  set_pin review LLAMA_UI_VERSION "$ui"
  set_pin review LLAMA_UI_SHA256 "$sum"
  note review "llama.cpp $LLAMA_CPP_TAG -> $tag (${commit:0:8}; web UI $ui re-hashed; host and guest move together: test on hardware)"
}

# ---- Homebrew build inputs: the build installs the pinned bottle whatever Homebrew has now; this
#      proposes the current one (no wait: homebrew-core's review is the gate). A bottle rebuilt
#      under the same version changes the hash alone.
brew_formula() { # <formula> <version VAR> <bottle sha256 VAR> <label>
  local json want sum have="${!2}" have_sum="${!3}" kind
  json="$(curl -fsSL "https://formulae.brew.sh/api/formula/$1.json")" || return 1
  want="$(jq -r '.versions.stable // empty' <<< "$json")"
  sum="$(jq -r --arg tag "$BREW_BOTTLE_TAG" '.bottle.stable.files[$tag].sha256 // empty' <<< "$json")"
  [[ -n "$want" && -n "$sum" ]] || return 1
  [[ "$want" == "$have" && "$sum" == "$have_sum" ]] && return 0
  kind="$(kind_of "$have" "$want")"
  set_pin "$kind" "$2" "$want"
  set_pin "$kind" "$3" "$sum"
  if [[ "$want" == "$have" ]]; then
    note "$kind" "$4 $have: Homebrew rebuilt the bottle (same version, new hash)"
  else
    note "$kind" "$4 $have -> $want (Homebrew)"
  fi
}

# ---- dev container tools (.devcontainer/; nothing here ships) --------------------------------------
# rustup-init for aarch64-unknown-linux-gnu. The hash is the one published next to the installer
# (what .devcontainer/Dockerfile checks it against); that file's date is when the version came out.
rustup_init() {
  local ver url t sum kind
  ver="$(curl -fsSL https://static.rust-lang.org/rustup/release-stable.toml | sed -n "s/^version = '\(.*\)'$/\1/p")"
  [[ -n "$ver" ]] || return 1
  [[ "$ver" == "$RUSTUP_VERSION" ]] && return 0
  url="https://static.rust-lang.org/rustup/archive/$ver/aarch64-unknown-linux-gnu/rustup-init.sha256"
  t="$(date -u -d "$(curl -fsSI "$url" | tr -d '\r' | sed -n 's/^[Ll]ast-[Mm]odified: //p')" +%s)" || return 1
  if ! old_enough rustup "$t"; then
    log "rustup-init: $ver is $(age_days "$t") days old; waiting"; return 0
  fi
  sum="$(curl -fsSL "$url" | cut -d' ' -f1)"
  [[ "$sum" =~ ^[0-9a-f]{64}$ ]] || return 1
  kind="$(kind_of "$RUSTUP_VERSION" "$ver")"
  set_pin "$kind" RUSTUP_VERSION "$ver"
  set_pin "$kind" RUSTUP_SHA256_ARM64 "$sum"
  note "$kind" "rustup-init $RUSTUP_VERSION -> $ver (dev container)"
}

# @devcontainers/cli on npm
devcontainer_cli() {
  local meta ver t kind
  meta="$(curl -fsSL https://registry.npmjs.org/@devcontainers/cli)" || return 1
  ver="$(jq -r '."dist-tags".latest // empty' <<< "$meta")"
  [[ -n "$ver" ]] || return 1
  [[ "$ver" == "$DEVCONTAINERS_CLI_VERSION" ]] && return 0
  t="$(jq -r --arg v "$ver" '.time[$v] | sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601' <<< "$meta")" || return 1
  if ! old_enough devcontainer "$t"; then
    log "devcontainer CLI: $ver is $(age_days "$t") days old; waiting"; return 0
  fi
  kind="$(kind_of "$DEVCONTAINERS_CLI_VERSION" "$ver")"
  set_pin "$kind" DEVCONTAINERS_CLI_VERSION "$ver"
  note "$kind" "devcontainer CLI $DEVCONTAINERS_CLI_VERSION -> $ver (dev container)"
}

# ---- always review: what moves without releases, or changes the toolchain --------------------------
review_pins() {
  local head mr fedora_next rust
  head="$(curl -fsSL "https://gitlab.freedesktop.org/api/v4/projects/kpouget%2Fvirglrenderer/repository/branches/$VIRGL_BRANCH" | jq -r '.commit.id // empty')"
  if [[ -n "$head" && "$head" != "$VIRGL_COMMIT" ]]; then
    set_pin review VIRGL_COMMIT "$head"
    note review "virglrenderer ${VIRGL_COMMIT:0:8} -> ${head:0:8} ($VIRGL_BRANCH head)"
  fi
  mr="$(curl -fsSL "https://gitlab.freedesktop.org/api/v4/projects/virgl%2Fvirglrenderer/merge_requests/1590" | jq -r '.state // empty')"
  [[ -z "$mr" || "$mr" == "opened" ]] || manual "virglrenderer MR 1590 (APIR) is now '$mr': consider the upstream branch"
  fedora_next=$(( ${GUEST_BASE_IMAGE##*:} + 1 ))
  if [[ "$(curl -fsSL "https://quay.io/api/v1/repository/fedora/fedora/tag/?specificTag=$fedora_next&onlyActiveTags=true" | jq '.tags | length')" != 0 ]]; then
    set_pin review GUEST_BASE_IMAGE "${GUEST_BASE_IMAGE%:*}:$fedora_next"
    note review "guest base image ${GUEST_BASE_IMAGE} -> ${GUEST_BASE_IMAGE%:*}:$fedora_next (Fedora $fedora_next is out; floating tag, patched at every build)"
  fi
  rust="$(gh api repos/rust-lang/rust/releases/latest --jq .tag_name)"
  if [[ -n "$rust" && "$rust" != "$RUST_TOOLCHAIN" ]]; then
    set_pin review RUST_TOOLCHAIN "$rust"
    sed -i -E "s|^(channel = )\"[^\"]*\"|\1\"$rust\"|" "$PINS/review/rust-toolchain.toml"
    note review "Rust $RUST_TOOLCHAIN -> $rust (rust-toolchain.toml too)"
  fi
}

for c in fcos gvproxy libkrun krunkit llama; do
  "$c" || warn "$c: lookup failed"
done
brew_formula molten-vk MOLTENVK_VERSION MOLTENVK_BOTTLE_SHA256 MoltenVK || warn "molten-vk: lookup failed"
brew_formula libepoxy LIBEPOXY_VERSION LIBEPOXY_BOTTLE_SHA256 libepoxy || warn "libepoxy: lookup failed"
rustup_init || warn "rustup-init: lookup failed"
devcontainer_cli || warn "devcontainer CLI: lookup failed"
review_pins || warn "review scan incomplete"

log "update: $(wc -l < "$PINS/update.md") item(s), review: $(wc -l < "$PINS/review.md") item(s), manual: $(wc -l < "$PINS/manual.md") item(s)"
