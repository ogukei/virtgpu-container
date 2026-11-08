#!/usr/bin/env bash
# LINUX job. Download the pinned Fedora CoreOS applehv image, verify the Fedora GPG signature and
# the pinned SHA-256, and emit a manifest fragment. The image itself is not shipped: the Mac
# downloads it from Fedora and checks the SHA-256 recorded here.
source "$(dirname "$0")/common.sh"
command -v gpg >/dev/null || die "gpg missing"
FCOS_DIR="$BUILD/fcos"; install -d "$FCOS_DIR" "$OUT"
RAW="$FCOS_DIR/$(basename "$FCOS_RAW_GZ_URL")"
curl -fsSL --retry 3 -o "$RAW" "$FCOS_RAW_GZ_URL"
curl -fsSL --retry 3 -o "$RAW.sig" "$FCOS_RAW_GZ_URL.sig"
curl -fsSL --retry 3 -o "$FCOS_DIR/fedora.gpg" "$FEDORA_GPG_URL"
export GNUPGHOME="$FCOS_DIR/gnupg"; install -d -m 700 "$GNUPGHOME"
gpg --batch --quiet --import "$FCOS_DIR/fedora.gpg"
gpg --batch --verify "$RAW.sig" "$RAW" 2>&1 | sed 's/^/    /'
sha256_check "$RAW" "$FCOS_RAW_GZ_SHA256"
cat > "$OUT/fcos.json" <<JSON
{"release":"$FCOS_RELEASE","url":"$FCOS_RAW_GZ_URL","sha256":"$FCOS_RAW_GZ_SHA256","gpg_verified":true}
JSON
log "FCOS $FCOS_RELEASE verified"
