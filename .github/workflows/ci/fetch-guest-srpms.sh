#!/usr/bin/env bash
# LINUX job. Collect the source RPM of every Fedora package in the guest image into one archive that
# is attached to the release next to the image. The image redistributes GPL/LGPL binaries from
# Fedora, and those licenses require the corresponding source to travel with them; pointing at
# Fedora's servers would not be our own offer. Each SRPM is the exact build of the installed
# package (Koji keeps every build under name/version/release) and is checked against Fedora's
# signing key before it goes into the archive.
source "$(dirname "$0")/common.sh"
command -v podman >/dev/null || die "podman missing"
podman image exists "$GUEST_IMAGE_TAG" || die "run .github/workflows/ci/build-guest-image.sh first"
SRPMS="$BUILD/srpms"; rm -rf "$SRPMS"; install -d "$SRPMS" "$OUT"

# installed package -> source package (gpg-pubkey pseudo packages have no source)
podman run --rm --entrypoint rpm "$GUEST_IMAGE_TAG" \
  -qa --qf '%{NAME}-%{VERSION}-%{RELEASE}.%{ARCH}\t%{SOURCERPM}\n' | grep -v '(none)$' | sort > "$SRPMS/packages.txt"
[[ -s "$SRPMS/packages.txt" ]] || die "no packages listed"

while read -r srpm; do
  nvr="${srpm%.src.rpm}"; rel="${nvr##*-}"; nv="${nvr%-*}"; ver="${nv##*-}"; name="${nv%-*}"
  curl -fsSL --retry 3 -o "$SRPMS/$srpm" "https://kojipkgs.fedoraproject.org/packages/$name/$ver/$rel/src/$srpm" \
    || die "source rpm not found on Koji: $srpm"
done < <(cut -f2 "$SRPMS/packages.txt" | sort -u)

# Fedora's signing keys ship in the base image; "digests signatures OK" is rpmkeys' verdict for a
# package whose signature verified against an imported key
podman run --rm -v "$SRPMS:/srpms:ro,Z" --entrypoint bash "$GUEST_BASE_IMAGE" -c '
  rpmkeys --import /etc/pki/rpm-gpg/RPM-GPG-KEY-fedora-*-primary || exit 1
  for f in /srpms/*.src.rpm; do
    rpmkeys -K "$f" | grep -q "digests signatures OK" || { echo "signature check failed: $f"; exit 1; }
  done' || die "source rpm signature check failed"

ARCHIVE="$OUT/guest-image-${LLAMA_CPP_COMMIT:0:8}-srpms.tar"
tar -cf "$ARCHIVE" -C "$SRPMS" .
sha256_of "$ARCHIVE" > "$ARCHIVE.sha256"
log "source rpms: $(cut -f2 "$SRPMS/packages.txt" | sort -u | wc -l | tr -d ' ') packages, $(du -h "$ARCHIVE" | cut -f1): $ARCHIVE"
