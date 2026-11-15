#!/usr/bin/env bash
# MACOS job `sign`, releases only. Takes the bundle that the host job built and signed ad-hoc,
# signs it again with the Developer ID certificate, has Apple notarize it, adds the guest image and
# packs it under the same name. Nothing from the bundle or the image is run here: this is the one
# job that sees the certificate.
#
# The job keeps its files under $WORK/sign, apart from what the build jobs put in $WORK/compile:
#   host-artifact/   what the host job uploaded (the workflow downloads it here)
#   guest-artifact/  what the guest image job uploaded (likewise)
#   bundle/          that bundle, unpacked and signed again
#   out/             what this script writes, and all that the job uploads and the Release publishes
# The certificate and the notary key are decoded into $RUNNER_TEMP, outside the workspace.
#
# From the `release` environment's secrets:
#   DEVELOPER_ID_P12_BASE64     the Developer ID Application certificate with its private key (.p12)
#   DEVELOPER_ID_P12_PASSWORD   the password of that file
#   NOTARY_KEY_P8_BASE64        an App Store Connect API key (.p8) for the notary service
#   NOTARY_KEY_ID               its key ID
#   NOTARY_ISSUER_ID            the issuer ID of the team
source "$(dirname "$0")/common.sh"
require_macos
: "${DEVELOPER_ID_P12_BASE64:?}" "${DEVELOPER_ID_P12_PASSWORD:?}"
: "${NOTARY_KEY_P8_BASE64:?}" "${NOTARY_KEY_ID:?}" "${NOTARY_ISSUER_ID:?}"
TAG="${BUNDLE_TAG:-${GITHUB_REF_NAME:?}}"
SIGN="$WORK/sign"
BUNDLE="$SIGN/bundle"      # sign_bundle, seal_manifest and pack_bundle work on $BUNDLE and $OUT
OUT="$SIGN/out"
TARBALL="$SIGN/host-artifact/virtgpu-container-macos-arm64-$TAG.tar.gz"
[[ -f "$TARBALL" ]] || die "missing $TARBALL (the host job's artifact)"
GUEST_IMAGE="$SIGN/guest-artifact/guest-image-${LLAMA_CPP_COMMIT:0:8}.oci.tar"
[[ -f "$GUEST_IMAGE" ]] || die "missing $GUEST_IMAGE (the guest image job's artifact)"
TMP="${RUNNER_TEMP:?}"
KEYCHAIN="$TMP/signing.keychain-db"
# The steps after this script (the upload) have no use for the certificate or the notary key.
forget_secrets() {
  security delete-keychain "$KEYCHAIN" 2>/dev/null || true
  rm -f "${TMP:?}/developer-id.p12" "${TMP:?}/notary.p8"
}
trap forget_secrets EXIT

# ---- the bundle as the host job packed it -----------------------------------------------------
rm -rf "${BUNDLE:?}" "${OUT:?}"
mkdir -p "$BUNDLE" "$OUT"
tar -xzf "$TARBALL" -C "$BUNDLE" --strip-components 1

# ---- the certificate, in a keychain of this job -----------------------------------------------
# The steps GitHub documents for a macOS runner ("Sign Xcode applications"). The runner's image
# already has Apple's Developer ID intermediate certificate.
KEYCHAIN_PASSWORD="$(openssl rand -base64 24)"
echo -n "$DEVELOPER_ID_P12_BASE64" | base64 --decode -o "$TMP/developer-id.p12"
security create-keychain -p "$KEYCHAIN_PASSWORD" "$KEYCHAIN"
security set-keychain-settings -lut 21600 "$KEYCHAIN"
security unlock-keychain -p "$KEYCHAIN_PASSWORD" "$KEYCHAIN"
security import "$TMP/developer-id.p12" -P "$DEVELOPER_ID_P12_PASSWORD" -A -t cert -f pkcs12 -k "$KEYCHAIN"
security set-key-partition-list -S apple-tool:,apple: -k "$KEYCHAIN_PASSWORD" "$KEYCHAIN" >/dev/null
security list-keychain -d user -s "$KEYCHAIN"
# `  1) <SHA-1> "Developer ID Application: <name> (<team>)"`
identity="$(security find-identity -v -p codesigning "$KEYCHAIN" | grep -m1 'Developer ID Application')" \
  || die "no Developer ID Application certificate in DEVELOPER_ID_P12_BASE64"
IDENTITY_HASH="$(awk '{print $2}' <<<"$identity")"
IDENTITY_NAME="$(sed -E 's/^[^"]*"(.*)"[^"]*$/\1/' <<<"$identity")"

# ---- sign --------------------------------------------------------------------------------------
sign_bundle "$IDENTITY_HASH"
log "signed as $IDENTITY_NAME"

# ---- notarize ----------------------------------------------------------------------------------
# The notary service takes a zip, and its ticket is for the code inside, whatever archive that
# code is shipped in later. A tarball cannot carry the ticket (only apps, disk images and
# installer packages can), so macOS asks Apple for it the first time the code runs.
echo -n "$NOTARY_KEY_P8_BASE64" | base64 --decode -o "$TMP/notary.p8"
notary=(--key "$TMP/notary.p8" --key-id "$NOTARY_KEY_ID" --issuer "$NOTARY_ISSUER_ID")
ditto -c -k --keepParent "$BUNDLE" "$SIGN/bundle.zip"
# Submitting and waiting are two commands, so that the submission's ID is in the log whatever
# happens to the wait: `notarytool info` and `notarytool log` take it.
result="$(xcrun notarytool submit "$SIGN/bundle.zip" "${notary[@]}" --output-format json)"
submission="$(jq -er '.id' <<<"$result")" || die "unexpected answer from notarytool submit: $result"
log "notary submission $submission"
result="$(xcrun notarytool wait "$submission" "${notary[@]}" --timeout 20m --output-format json)" \
  || die "waiting for submission $submission failed: $result"
status="$(jq -r '.status' <<<"$result")" || die "unexpected answer from notarytool wait: $result"
if [[ "$status" != "Accepted" ]]; then
  xcrun notarytool log "$submission" "${notary[@]}" >&2 || true
  die "notarization of submission $submission ended as: $status"
fi
log "notarized"

# ---- the guest image -----------------------------------------------------------------------------
# The release archive carries the image that `up` loads into the VM, so that the host side and the
# guest side of a release cannot be taken apart. It goes in after the notarization, which is about
# code that runs on the Mac: the image is data here.
cp "$GUEST_IMAGE" "$BUNDLE/guest-image.oci.tar"

# ---- manifest and tarball, as the release asset ------------------------------------------------
seal_manifest "$IDENTITY_NAME"
pack_bundle "$TAG"
