#!/usr/bin/env bash
# LINUX (pins workflow). Look up the upstream release of every pin in VERSIONS and rewrite the
# ones that may move on their own: minor / patch updates (patch only for 0.x), published at least
# COOLDOWN_DAYS ago, hashes recomputed. Everything else is listed for a manual decision.
# Rust crates and GitHub Actions are Dependabot's (.github/dependabot.yml).
#
# Only queries and downloads; never runs anything it fetched. Needs: curl, jq, gh (GH_TOKEN), git.
# Output: VERSIONS rewritten in place, $WORK/pins/{auto,manual}.md (one line per item).
#
#   URGENT="gvproxy fcos" .github/workflows/ci/scan-pins.sh     # take these without the wait (a security fix)
source "$(dirname "$0")/common.sh"

COOLDOWN_DAYS="${COOLDOWN_DAYS:-7}"
URGENT="${URGENT:-}"
KNOWN="fcos gvproxy libkrun krunkit moltenvk libepoxy"
for c in $URGENT; do
  [[ " $KNOWN " == *" $c "* ]] || die "URGENT: unknown component '$c' (one of: $KNOWN)"
done

PINS="$WORK/pins"
rm -rf "${PINS:?}" && mkdir -p "$PINS"
AUTO="$PINS/auto.md" MANUAL="$PINS/manual.md"
: > "$AUTO"; : > "$MANUAL"
NOW="$(date -u +%s)"

auto()   { printf -- '- %s\n' "$*" >> "$AUTO";   log "auto: $*"; }
manual() { printf -- '- %s\n' "$*" >> "$MANUAL"; log "manual: $*"; }

# set_pin KEY VALUE: rewrite KEY="..." in VERSIONS, keeping any trailing comment. Never empty:
# an empty hash would make CI accept any file.
set_pin() {
  [[ -n "$2" ]] || die "set_pin $1: empty value"
  grep -q "^$1=\"" "$ROOT/VERSIONS" || die "VERSIONS has no $1"
  sed -i -E "s|^($1=)\"[^\"]*\"|\1\"$2\"|" "$ROOT/VERSIONS"
}

# old_enough <component> <epoch>: published COOLDOWN_DAYS ago, or named in URGENT
old_enough() {
  [[ " $URGENT " == *" $1 "* ]] && return 0
  (( NOW - $2 >= COOLDOWN_DAYS * 86400 ))
}
age_days() { echo $(( (NOW - $1) / 86400 )); }

# semver parts of "v1.2.3" / "1.2.3"
ver() { local v="${1#v}"; v="${v%%-*}"; IFS=. read -r MAJ MIN PAT <<< "$v"; MAJ="${MAJ:-0}" MIN="${MIN:-0}" PAT="${PAT:-0}"; }
# is_auto OLD NEW: same major (same major.minor for 0.x)
is_auto() {
  ver "$1"; local om="$MAJ" on="$MIN"
  ver "$2"
  [[ "$MAJ" == "$om" ]] || return 1
  [[ "$om" != 0 || "$MIN" == "$on" ]]
}

# latest_release OWNER/REPO -> "tag epoch" of the newest non-prerelease release
latest_release() {
  gh api "repos/$1/releases/latest" --jq '"\(.tag_name) \(.published_at | fromdateiso8601)"'
}
sha256() { [[ -s "$1" ]] && sha256sum "$1" | cut -d' ' -f1; }

# ---- Fedora CoreOS (stable stream; the OCI image of the same release for in-place updates) ----
fcos() {
  local stream rel sha tag_json digest t
  stream="$(curl -fsSL https://builds.coreos.fedoraproject.org/streams/stable.json)" || return 1
  rel="$(jq -r '.architectures.aarch64.artifacts.applehv.release // empty' <<< "$stream")"
  sha="$(jq -r '.architectures.aarch64.artifacts.applehv.formats["raw.gz"].disk.sha256 // empty' <<< "$stream")"
  [[ -n "$rel" && -n "$sha" ]] || return 1
  [[ "$rel" == "$FCOS_RELEASE" ]] && return 0
  tag_json="$(curl -fsSL "https://quay.io/api/v1/repository/fedora/fedora-coreos/tag/?specificTag=$rel&onlyActiveTags=true")" || return 1
  digest="$(jq -r '.tags[0].manifest_digest // empty' <<< "$tag_json")"
  t="$(jq -r '.tags[0].start_ts // empty' <<< "$tag_json")"
  [[ -n "$digest" && -n "$t" ]] || { manual "Fedora CoreOS $FCOS_RELEASE -> $rel: no image on quay.io yet"; return 0; }
  if [[ "${rel%%.*}" != "${FCOS_RELEASE%%.*}" ]]; then
    manual "Fedora CoreOS $FCOS_RELEASE -> $rel: new Fedora major (check the update barriers: https://builds.coreos.fedoraproject.org/updates?stream=stable)"
  elif ! old_enough fcos "$t"; then
    log "fcos: $rel is $(age_days "$t") days old; waiting"
  else
    set_pin FCOS_RELEASE "$rel"
    set_pin FCOS_RAW_GZ_SHA256 "$sha"
    set_pin FCOS_IMAGE_DIGEST "$digest"
    auto "Fedora CoreOS $FCOS_RELEASE -> $rel (stable since $(age_days "$t") days; existing VMs follow on \`up\`)"
  fi
}

# ---- gvproxy (official darwin binary) ----------------------------------------------------------
gvproxy() {
  local tag t f sum
  read -r tag t < <(latest_release containers/gvisor-tap-vsock) && [[ -n "$tag" ]] || return 1
  [[ "$tag" == "$GVPROXY_VERSION" ]] && return 0
  if ! is_auto "$GVPROXY_VERSION" "$tag"; then
    manual "gvproxy $GVPROXY_VERSION -> $tag: minor or major update (0.x: patch only automatically)"
  elif ! old_enough gvproxy "$t"; then
    log "gvproxy: $tag is $(age_days "$t") days old; waiting"
  else
    f="$PINS/gvproxy-darwin"
    curl -fsSL -o "$f" "https://github.com/containers/gvisor-tap-vsock/releases/download/$tag/gvproxy-darwin" || return 1
    sum="$(sha256 "$f")" || return 1
    set_pin GVPROXY_VERSION "$tag"
    set_pin GVPROXY_DARWIN_SHA256 "$sum"
    auto "gvproxy $GVPROXY_VERSION -> $tag"
  fi
}

# ---- libkrun --------------------------------------------------------------------------------------
libkrun() {
  local tag t
  read -r tag t < <(latest_release containers/libkrun) && [[ -n "$tag" ]] || return 1
  [[ "$tag" == "$LIBKRUN_TAG" ]] && return 0
  if ! is_auto "$LIBKRUN_TAG" "$tag"; then
    manual "libkrun $LIBKRUN_TAG -> $tag: major update"
  elif ! old_enough libkrun "$t"; then
    log "libkrun: $tag is $(age_days "$t") days old; waiting"
  else
    set_pin LIBKRUN_TAG "$tag"
    auto "libkrun $LIBKRUN_TAG -> $tag"
  fi
}

# ---- krunkit (+ the EDK2 firmware it carries, + our patches must still apply) --------------------
krunkit() {
  local tag t dir fd p sum
  read -r tag t < <(latest_release containers/krunkit) && [[ -n "$tag" ]] || return 1
  [[ "$tag" == "$KRUNKIT_TAG" ]] && return 0
  if ! is_auto "$KRUNKIT_TAG" "$tag"; then
    manual "krunkit $KRUNKIT_TAG -> $tag: major update"; return 0
  elif ! old_enough krunkit "$t"; then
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
  set_pin KRUNKIT_TAG "$tag"
  set_pin EDK2_FD_SHA256 "$sum"
  auto "krunkit $KRUNKIT_TAG -> $tag (patches apply; EDK2 firmware re-hashed)"
}

# ---- Homebrew build inputs: CI installs whatever homebrew-core ships, so follow it (no wait:
#      homebrew-core's own review is the gate) --------------------------------------------------
brew_formula() { # <formula> <VAR> <label>
  local want have="${!2}"
  want="$(curl -fsSL "https://formulae.brew.sh/api/formula/$1.json" | jq -r '.versions.stable // empty')"
  [[ -n "$want" ]] || return 1
  [[ "$want" == "$have" ]] && return 0
  if is_auto "$have" "$want"; then
    set_pin "$2" "$want"
    auto "$3 $have -> $want (Homebrew)"
  else
    manual "$3 $have -> $want (Homebrew): major update; CI fails until the pin follows"
  fi
}

# ---- never automatic: report what is newer ----------------------------------------------------------
report_manual() {
  local head date mr fedora_next rust
  read -r head date < <(gh api repos/ggml-org/llama.cpp/commits/master --jq '"\(.sha) \(.commit.committer.date)"') && [[ -n "$head" ]] || return 1
  [[ "$head" == "$LLAMA_CPP_COMMIT" ]] ||
    manual "llama.cpp master is at ${head:0:8} ($date); pinned ${LLAMA_CPP_COMMIT:0:8} (host and guest move together; test on hardware)"
  head="$(curl -fsSL "https://gitlab.freedesktop.org/api/v4/projects/kpouget%2Fvirglrenderer/repository/branches/$VIRGL_BRANCH" | jq -r '.commit.id // empty')"
  [[ -z "$head" || "$head" == "$VIRGL_COMMIT" ]] ||
    manual "virglrenderer $VIRGL_BRANCH is at ${head:0:8}; pinned ${VIRGL_COMMIT:0:8}"
  mr="$(curl -fsSL "https://gitlab.freedesktop.org/api/v4/projects/virgl%2Fvirglrenderer/merge_requests/1590" | jq -r '.state // empty')"
  [[ -z "$mr" || "$mr" == "opened" ]] || manual "virglrenderer MR 1590 (APIR) is now '$mr': consider the upstream branch"
  fedora_next=$(( ${GUEST_BASE_IMAGE##*:} + 1 ))
  [[ "$(curl -fsSL "https://quay.io/api/v1/repository/fedora/fedora/tag/?specificTag=$fedora_next&onlyActiveTags=true" | jq '.tags | length')" != 0 ]] &&
    manual "Fedora $fedora_next is out: guest base image is ${GUEST_BASE_IMAGE} (floating tag: patched at every build)"
  rust="$(gh api repos/rust-lang/rust/releases/latest --jq .tag_name)"
  [[ -z "$rust" || "$rust" == "$RUST_TOOLCHAIN" ]] || manual "Rust $RUST_TOOLCHAIN -> $rust (rust-toolchain.toml too)"
}

for c in fcos gvproxy libkrun krunkit; do
  "$c" || warn "$c: lookup failed"
done
brew_formula molten-vk MOLTENVK_VERSION MoltenVK || warn "molten-vk: lookup failed"
brew_formula libepoxy LIBEPOXY_VERSION libepoxy || warn "libepoxy: lookup failed"
report_manual || warn "manual report incomplete"

log "auto: $(wc -l < "$AUTO") item(s), manual: $(wc -l < "$MANUAL") item(s)"
