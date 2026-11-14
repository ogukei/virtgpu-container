#!/usr/bin/env bash
# Write the license texts of every crate statically linked into a Rust build to one file.
#   crate-licenses.sh <crate dir> <title> <out file> [cargo flags of the build, e.g. --features x]
# The crate set is what `cargo tree` resolves for aarch64-apple-darwin (normal dependencies only,
# with the same feature flags as the build); the texts are every license and notice file each crate
# ships, read from the sources cargo downloaded for the build. Workspace members are the project
# itself (covered by its own license) and are skipped. Runs after the build, on the macOS runner.
source "$(dirname "$0")/common.sh"
[[ $# -ge 3 ]] || die "usage: crate-licenses.sh <crate dir> <title> <out file> [cargo flags...]"
DIR="$1"; TITLE="$2"; OUTFILE="$3"; shift 3
cd "$DIR" || die "cannot enter $DIR"
RULE="-----------------------------------------------------------------------------------------------"

# "name version<TAB>source directory" for every crate that came from a registry or a git source
DIRS="$(cargo metadata --format-version 1 --locked --filter-platform aarch64-apple-darwin \
  | jq -r '.packages[] | select(.source != null) | "\(.name) \(.version)\t\(.manifest_path | rtrimstr("/Cargo.toml"))"')"
# the crates in the binary: "name version|license|repository", path crates (workspace members) dropped
# (a workspace prints one tree per member, blank lines between them; "(*)" marks a repeated subtree)
CRATES="$(cargo tree --locked --target aarch64-apple-darwin -e normal --prefix none --format '{p}|{l}|{r}' "$@" 2>/dev/null \
  | sed -e 's/ (\*)$//' | grep -v '^$' | grep -v '^[^|]* (/' | sed -E 's/^([^ |]+) v([^ |]+)[^|]*\|/\1 \2|/' | sort -u)"
[[ -n "$CRATES" ]] || die "cargo tree listed no crates in $DIR"

{
  echo "$TITLE"
  echo "$TITLE" | sed 's/./=/g'
  echo
  echo "Rust crates statically linked into this binary, as resolved from its Cargo.lock for"
  echo "aarch64-apple-darwin (normal dependencies, the build's feature flags), each followed by every"
  echo "license and notice file the crate ships. Generated at build time by .github/workflows/ci/crate-licenses.sh."
  echo
  printf '  %-30s %-44s %s\n' "Crate" "License (declared)" "Repository"
  printf '%s\n' "$CRATES" | awk -F'|' '{ printf "  %-30s %-44s %s\n", $1, $2, $3 }'
  n=0
  while IFS='|' read -r key lic repo; do
    dir="$(printf '%s\n' "$DIRS" | awk -F'\t' -v k="$key" '$1 == k { print $2; exit }')"
    [[ -n "$dir" && -d "$dir" ]] || die "no source directory for $key"
    printf '\n%s\n%s  [%s]  %s\n%s\n' "$RULE" "$key" "$lic" "$repo" "$RULE"
    found=0
    for f in "$dir"/*; do
      [[ -f "$f" ]] || continue
      case "$(basename "$f" | tr '[:lower:]' '[:upper:]')" in
        LICENSE*|LICENCE*|COPYING*|NOTICE*|UNLICENSE*) echo "--- $(basename "$f")"; cat "$f"; echo; found=1;;
      esac
    done
    [[ $found -eq 1 ]] || echo "(this crate ships no license file; its manifest declares $lic and the text is in its repository: $repo)"
    n=$((n + 1))
  done <<< "$CRATES"
  echo
  echo "$n crates."
} > "$OUTFILE"
log "$TITLE: $(printf '%s\n' "$CRATES" | wc -l | tr -d ' ') crates -> $OUTFILE"
