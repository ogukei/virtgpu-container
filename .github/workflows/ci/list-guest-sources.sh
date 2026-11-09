#!/usr/bin/env bash
# LINUX job. List where the source of every Fedora package in the guest image is: one line per
# installed package with its source RPM and that file's URL on Koji, Fedora's build system. The
# list is attached to the release next to the image. The image redistributes Fedora's GPL/LGPL
# binaries unmodified, so the corresponding source is the exact source RPM each one was built
# from; Koji keeps every build under name/version/release, long after the mirrors drop it.
# The sources themselves are not attached: they are about six times the size of the image.
source "$(dirname "$0")/common.sh"
command -v podman >/dev/null || die "podman missing"
podman image exists "$GUEST_IMAGE_TAG" || die "run .github/workflows/ci/build-guest-image.sh first"
LIST="$OUT/guest-image-${LLAMA_CPP_COMMIT:0:8}-sources.txt"

# gpg-pubkey pseudo packages have no source
podman run --rm --entrypoint rpm "$GUEST_IMAGE_TAG" \
  -qa --qf '%{NAME}-%{VERSION}-%{RELEASE}.%{ARCH}\t%{SOURCERPM}\n' | awk -F'\t' '$2 != "(none)"' | sort |
while IFS=$'\t' read -r pkg srpm; do
  nvr="${srpm%.src.rpm}"; rel="${nvr##*-}"; nv="${nvr%-*}"; ver="${nv##*-}"; name="${nv%-*}"
  printf '%s\t%s\t%s\n' "$pkg" "$srpm" "https://kojipkgs.fedoraproject.org/packages/$name/$ver/$rel/src/$srpm"
done > "$LIST"
[[ -s "$LIST" ]] || die "no packages listed"
log "source list: $(wc -l < "$LIST" | tr -d ' ') packages: $LIST"
