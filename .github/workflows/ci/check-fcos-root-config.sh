#!/usr/bin/env bash
# LINUX job. Stop the build when Fedora CoreOS changes its /usr/lib/ostree/prepare-root.conf.
# To mount shared directories, the CLI copies that file to /etc/ostree/prepare-root.conf in the
# VM and adds one key (src/cli/guest.rs, TRANSIENT_ROOT). The copy in /etc replaces the file in
# /usr/lib as a whole, so a VM that already has it keeps the old settings when Fedora CoreOS
# changes its own. guest/fcos-prepare-root.conf records the file of the pinned release; a
# difference means: decide how existing VMs get the new settings, then update that record.
source "$(dirname "$0")/common.sh"
command -v podman >/dev/null || die "podman missing"
want="$ROOT/guest/fcos-prepare-root.conf"
got="$BUILD/fcos-prepare-root.conf"
podman run --rm --entrypoint cat "$FCOS_IMAGE@$FCOS_IMAGE_DIGEST" /usr/lib/ostree/prepare-root.conf > "$got"
if ! diff -u "$want" "$got"; then
  die "Fedora CoreOS $FCOS_RELEASE changed /usr/lib/ostree/prepare-root.conf: see the top of $0"
fi
log "prepare-root.conf of Fedora CoreOS $FCOS_RELEASE is the recorded one"
