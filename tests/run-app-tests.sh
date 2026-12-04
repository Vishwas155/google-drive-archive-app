#!/bin/bash
# Builds the app's Store with a headless driver and runs it against a local fake "Drive".
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd -P)"
UI="$HERE/../ui"
T="$(mktemp -d "${TMPDIR:-/tmp}/ca-app-tests.XXXXXX")"; T="$(cd "$T" && pwd -P)"

export CLOUD_ARCHIVE_HOME="$T/home"
export CLOUD_ARCHIVE_KEYCHAIN_PREFIX="cloud-archive-apptest-$$"
. "$HERE/../lib/common.sh"
set +e
cleanup() {
  for s in "$CA_KC_CONFIG" "$CA_KC_CRYPT_PW" "$CA_KC_CRYPT_SALT"; do
    security delete-generic-password -s "$s" >/dev/null 2>&1
  done
  rm -rf "$T"
}
trap cleanup EXIT

echo "==> Building test driver"
swiftc -parse-as-library -swift-version 5 -D UI_TEST -target "$(uname -m)-apple-macos14.0" \
  -o "$T/apptests" "$UI/CloudArchive.swift" "$UI/AppTests.swift" || exit 1

echo "==> Preparing fake archive"
mkdir -p "$CLOUD_ARCHIVE_HOME" "$T/cloud" "$T/work/client-b-engagement/recon" "$T/restore"
echo cfg  | keychain_put "$CA_KC_CONFIG" test
echo pw   | keychain_put "$CA_KC_CRYPT_PW" test
echo salt | keychain_put "$CA_KC_CRYPT_SALT" test
rclone config encryption set >/dev/null 2>&1
rclone config create gdrive alias remote="$T/cloud" >/dev/null
head -c 800000 /dev/urandom > "$T/work/client-a.burp"
head -c 3000000 /dev/urandom > "$T/work/client-b-engagement/recon/nmap.xml"
echo notes > "$T/work/client-b-engagement/notes.md"
head -c 150000 /dev/urandom > "$T/work/acme-retest.burp"
for i in client-a.burp client-b-engagement acme-retest.burp; do
  "$HERE/../bin/cloud-archive" "$T/work/$i" >/dev/null 2>&1 || { echo "fixture archive failed: $i"; exit 1; }
done

RCLONE_BWLIMIT=3M "$T/apptests" "$T/work" "$T/restore"
