#!/bin/bash
# Runs cloud-archive-setup non-interactively against a local fake "Drive"
# (an env-defined rclone remote, so no Google sign-in is needed).
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd -P)"
BIN="$HERE/../bin"
T="$(mktemp -d "${TMPDIR:-/tmp}/ca-setup-tests.XXXXXX")"; T="$(cd "$T" && pwd -P)"

export CLOUD_ARCHIVE_HOME="$T/home"
export CLOUD_ARCHIVE_KEYCHAIN_PREFIX="cloud-archive-setuptest-$$"
export CLOUD_ARCHIVE_BIN_DIR="$T/bin"
export CLOUD_ARCHIVE_DRIVE_REMOTE=fakedrive
export RCLONE_CONFIG_FAKEDRIVE_TYPE=alias RCLONE_CONFIG_FAKEDRIVE_REMOTE="$T/cloud"
. "$HERE/../lib/common.sh"
set +e
mkdir -p "$T/cloud"

cleanup() {
  for s in "$CA_KC_CONFIG" "$CA_KC_CRYPT_PW" "$CA_KC_CRYPT_SALT"; do
    security delete-generic-password -s "$s" >/dev/null 2>&1
  done
  rm -rf "$T"
}
trap cleanup EXIT

PASS=0; FAIL=0
check() {
  if eval "$2"; then PASS=$((PASS+1)); printf '  \033[32mPASS\033[0m %s\n' "$1"
  else FAIL=$((FAIL+1)); printf '  \033[31mFAIL\033[0m %s\n' "$1"; sed 's/^/       | /' "$T/out" | tail -n 8; fi
}
setup() { printf "$1" | "$BIN/cloud-archive-setup" >"$T/out" 2>&1; }

echo "1. First-time setup (option 1: generate keys)"
setup '1\n'
check "setup succeeds"                     '[ $? -eq 0 ]'
check "all three Keychain items created"   'keychain_has "$CA_KC_CONFIG" && keychain_has "$CA_KC_CRYPT_PW" && keychain_has "$CA_KC_CRYPT_SALT"'
check "keys are long random values"        '[ "$(keychain_get "$CA_KC_CRYPT_PW" | wc -c)" -ge 40 ]'
check "rclone.conf exists and is encrypted" 'head -1 "$CLOUD_ARCHIVE_HOME/rclone.conf" | grep -q "Encrypted rclone configuration"'
check "rclone.conf is private (600)"       '[ "$(stat -f %Lp "$CLOUD_ARCHIVE_HOME/rclone.conf")" = 600 ]'
check "self-test passed"                   'grep -q "Self-test passed" "$T/out"'
check "self-test file cleaned up"          '[ -z "$(rclone lsf "$CA_DRIVE:$CA_FOLDER" 2>/dev/null)" ]'
check "commands installed"                 '[ -x "$T/bin/cloud-archive" ] && [ -x "$T/bin/cloud-restore" ]'
check "backup reminder shown"              'grep -q "back up your encryption keys" "$T/out"'
check "app's list command now works"       '"$BIN/cloud-archive" --list-json >/dev/null 2>&1'

PW="$(keychain_get "$CA_KC_CRYPT_PW")"; SALT="$(keychain_get "$CA_KC_CRYPT_SALT")"
echo "secret" > "$T/item.burp"
"$BIN/cloud-archive" "$T/item.burp" >/dev/null 2>&1

echo "2. Re-running setup keeps existing keys"
setup ''
check "re-run succeeds without prompting"  '[ $? -eq 0 ] && ! grep -q "Choose 1 or 2" "$T/out"'
check "keys unchanged"                     '[ "$(keychain_get "$CA_KC_CRYPT_PW")" = "$PW" ] && [ "$(keychain_get "$CA_KC_CRYPT_SALT")" = "$SALT" ]'

echo "3. Recovery on a 'new Mac' (option 2: enter saved keys)"
security delete-generic-password -s "$CA_KC_CRYPT_PW" >/dev/null 2>&1
security delete-generic-password -s "$CA_KC_CRYPT_SALT" >/dev/null 2>&1
setup "2\nwrong-password\nwrong-salt\n"
check "wrong keys refused (archive undecryptable)" '[ $? -ne 0 ] && grep -q "cannot decrypt" "$T/out"'
check "wrong keys removed so setup asks again" '! keychain_has "$CA_KC_CRYPT_PW" && ! keychain_has "$CA_KC_CRYPT_SALT"'
setup "2\n$PW\n$SALT\n"
check "correct keys accepted"              '[ $? -eq 0 ]'
mkdir -p "$T/restore"
"$BIN/cloud-restore" item.burp "$T/restore" >"$T/out" 2>&1
check "archived item restorable after recovery" '[ "$(cat "$T/restore/item.burp" 2>/dev/null)" = secret ]'

echo "4. Cancelled key choice fails loudly"
security delete-generic-password -s "$CA_KC_CRYPT_PW" >/dev/null 2>&1
setup 'x\n'
check "exits non-zero with a message"      '[ $? -ne 0 ] && grep -q "ERROR" "$T/out"'

echo
echo "Passed: $PASS  Failed: $FAIL"
[ "$FAIL" -eq 0 ]
