#!/bin/bash
# End-to-end tests against a local folder standing in for Google Drive.
# Uses throwaway Keychain items and config; never touches the real archive.
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd -P)"
BIN="$HERE/../bin"
T="$(mktemp -d "${TMPDIR:-/tmp}/ca-tests.XXXXXX")"
T="$(cd "$T" && pwd -P)"

export CLOUD_ARCHIVE_HOME="$T/home"
export CLOUD_ARCHIVE_KEYCHAIN_PREFIX="cloud-archive-test-$$"
export RCLONE_RETRIES=1 RCLONE_LOW_LEVEL_RETRIES=1
. "$HERE/../lib/common.sh"
set +e

cleanup() {
  for s in "$CA_KC_CONFIG" "$CA_KC_CRYPT_PW" "$CA_KC_CRYPT_SALT"; do
    security delete-generic-password -s "$s" >/dev/null 2>&1
  done
  [ -n "${DMG_MNT:-}" ] && hdiutil detach -quiet "$DMG_MNT" 2>/dev/null
  rm -rf "$T"
}
trap cleanup EXIT

PASS=0; FAIL=0
pass() { PASS=$((PASS+1)); printf '  \033[32mPASS\033[0m %s\n' "$1"; }
fail() { FAIL=$((FAIL+1)); printf '  \033[31mFAIL\033[0m %s\n' "$1"; [ -f "$T/out" ] && sed 's/^/       | /' "$T/out" | tail -n 8; }
check() { if eval "$2"; then pass "$1"; else fail "$1"; fi; }
archive() { "$BIN/cloud-archive" "$@" >"$T/out" 2>&1; }
restore() { "$BIN/cloud-restore" "$@" >"$T/out" 2>&1; }
in_cloud() { rclone lsf "$CA_REMOTE:" 2>/dev/null | grep -qxF "$1"; }
hash_tree() { (cd "$1" && find . -type f -o -type l | LC_ALL=C sort | while IFS= read -r f; do
  if [ -L "$f" ]; then echo "L $f -> $(readlink "$f")"; else echo "F $f $(shasum -a 256 < "$f" | cut -c1-16)"; fi
done; find . -type d -empty | LC_ALL=C sort | sed 's/^/D /'); }

# --- fixture: encrypted config whose "gdrive" is a local folder -------------
mkdir -p "$CLOUD_ARCHIVE_HOME" "$T/cloud" "$T/work" "$T/restore"
echo "cfg-pw-test"   | keychain_put "$CA_KC_CONFIG" test
echo "crypt-pw-test" | keychain_put "$CA_KC_CRYPT_PW" test
echo "salt-test"     | keychain_put "$CA_KC_CRYPT_SALT" test
rclone config encryption set >/dev/null 2>&1
rclone config create gdrive alias remote="$T/cloud" >/dev/null
ca_preflight
W="$T/work"

echo "1. Small file"
echo "burp data $RANDOM" > "$W/client-a.burp"; H=$(shasum < "$W/client-a.burp")
archive "$W/client-a.burp"
check "archive succeeds"                '[ $? -eq 0 ]'
check "local file deleted"              '[ ! -e "$W/client-a.burp" ]'
check "present in archive"              'in_cloud client-a.burp'
check "nothing left in staging"         '! rclone lsf "$CA_REMOTE:$CA_STAGING" 2>/dev/null | grep -q .'
check "cloud is encrypted (no plaintext name/data)" \
  '! grep -rq "burp data" "$T/cloud" && ! find "$T/cloud" -name "*client-a*" | grep -q .'
restore client-a.burp "$T/restore"
check "restore succeeds"                '[ $? -eq 0 ]'
check "restored content identical"      '[ "$(shasum < "$T/restore/client-a.burp")" = "$H" ]'
check "archive copy kept after restore" 'in_cloud client-a.burp'
check "no temp dirs left"               '! ls -A "$T/restore" | grep -q cloud-restore'

echo "2. Folder (nested, empty dir, symlink, spaces, unicode)"
D="$W/Client B — häst"; mkdir -p "$D/sub dir/deep" "$D/empty"
echo one > "$D/a.txt"; head -c 200000 /dev/urandom > "$D/sub dir/deep/blob.bin"
ln -s "sub dir/deep/blob.bin" "$D/link"
before="$(hash_tree "$D")"
archive "$D"
check "folder archive succeeds"         '[ $? -eq 0 ] && [ ! -e "$D" ]'
restore "Client B — häst" "$T/restore"
check "folder restored identically (files, symlink, empty dir)" \
  '[ "$(hash_tree "$T/restore/Client B — häst")" = "$before" ]'

echo "3. Large file (300 MB)"
head -c 314572800 /dev/urandom > "$W/big.burp"; H=$(shasum < "$W/big.burp")
archive "$W/big.burp"
check "large archive succeeds"          '[ $? -eq 0 ] && [ ! -e "$W/big.burp" ]'
restore big.burp "$T/restore"
check "large restore identical"         '[ "$(shasum < "$T/restore/big.burp")" = "$H" ]'

echo "4. File in use (e.g. Burp has it open)"
echo x > "$W/open.burp"; sleep 30 < "$W/open.burp" & HOLD=$!
sleep 0.5; archive "$W/open.burp"
check "archive refused"                 '[ $? -ne 0 ] && grep -q "in use" "$T/out"'
check "local kept, nothing uploaded"    '[ -f "$W/open.burp" ] && ! in_cloud open.burp'
kill $HOLD 2>/dev/null; wait $HOLD 2>/dev/null

echo "5. Name already archived"
echo new > "$W/client-a.burp"
archive "$W/client-a.burp"
check "archive refused, local kept"     '[ $? -ne 0 ] && [ -f "$W/client-a.burp" ]'

echo "6. Restore onto existing local file"
echo "precious" > "$T/restore/exists.burp"; echo z > "$W/exists.burp"; archive "$W/exists.burp"
restore exists.burp "$T/restore"
check "restore refused"                 '[ $? -ne 0 ] && grep -q "already exists" "$T/out"'
check "existing file untouched"         '[ "$(cat "$T/restore/exists.burp")" = precious ]'

echo "7. Interrupted upload (Ctrl-C), then resume"
head -c 20971520 /dev/urandom > "$W/slow.burp"; H=$(shasum < "$W/slow.burp")
set -m; RCLONE_BWLIMIT=2M "$BIN/cloud-archive" "$W/slow.burp" >"$T/out" 2>&1 & P=$!; set +m
sleep 4; kill -INT -- -$P 2>/dev/null; wait $P; rc=$?
check "interrupted archive fails"       '[ $rc -ne 0 ]'
check "local kept"                      '[ "$(shasum < "$W/slow.burp")" = "$H" ]'
check "not published to archive"        '! in_cloud slow.burp'
archive "$W/slow.burp"
check "re-run completes"                '[ $? -eq 0 ] && [ ! -e "$W/slow.burp" ] && in_cloud slow.burp'

echo "8. Interrupted download"
set -m; RCLONE_BWLIMIT=2M "$BIN/cloud-restore" slow.burp "$T/restore" >"$T/out" 2>&1 & P=$!; set +m
sleep 4; kill -INT -- -$P 2>/dev/null; wait $P; rc=$?
check "interrupted restore fails"       '[ $rc -ne 0 ]'
check "no partial file at target"       '[ ! -e "$T/restore/slow.burp" ]'
check "temp download cleaned up"        '! ls -A "$T/restore" | grep -q cloud-restore'
check "archive copy still there"        'in_cloud slow.burp'

echo "9. Checksum mismatch (stale staging copy with same size + mtime)"
echo "AAAA-real" > "$W/mm.burp"; touch -t 202501010000 "$W/mm.burp"
echo "BBBB-fake" > "$T/fake.burp"; touch -t 202501010000 "$T/fake.burp"
rclone copyto "$T/fake.burp" "$CA_REMOTE:$CA_STAGING/mm.burp"
archive "$W/mm.burp"
check "verification catches mismatch"   '[ $? -ne 0 ] && grep -q "Verification FAILED" "$T/out"'
check "local kept, not published"       '[ "$(cat "$W/mm.burp")" = AAAA-real ] && ! in_cloud mm.burp'

echo "10. Corrupted cloud data on restore"
echo "important" > "$W/corrupt.burp"; archive "$W/corrupt.burp"
blob="$T/cloud/$CA_FOLDER/$(rclone cryptdecode --reverse "$CA_REMOTE:" corrupt.burp | awk '{print $NF}')"
printf 'X' | dd of="$blob" bs=1 seek=40 conv=notrunc 2>/dev/null
[ -f "$blob" ] || echo "  (fixture: blob not found)"
restore corrupt.burp "$T/restore"
check "restore refuses corrupted data"  '[ $? -ne 0 ] && [ ! -e "$T/restore/corrupt.burp" ]'

echo "11. Wrong encryption key"
echo "wrong" | { security delete-generic-password -s "$CA_KC_CRYPT_PW" >/dev/null 2>&1; keychain_put "$CA_KC_CRYPT_PW" test; }
mkdir -p "$T/restore/x"; restore client-a.burp "$T/restore/x"
check "restore fails, nothing written"  '[ $? -ne 0 ] && [ -z "$(ls -A "$T/restore/x")" ]'
echo "crypt-pw-test" | { security delete-generic-password -s "$CA_KC_CRYPT_PW" >/dev/null 2>&1; keychain_put "$CA_KC_CRYPT_PW" test; }

echo "12. Wrong config password"
echo "nope" | { security delete-generic-password -s "$CA_KC_CONFIG" >/dev/null 2>&1; keychain_put "$CA_KC_CONFIG" test; }
echo y > "$W/cfg.burp"; archive "$W/cfg.burp"
check "archive fails, local kept"       '[ $? -ne 0 ] && [ -f "$W/cfg.burp" ]'
echo "cfg-pw-test" | { security delete-generic-password -s "$CA_KC_CONFIG" >/dev/null 2>&1; keychain_put "$CA_KC_CONFIG" test; }

echo "13. Drive unreachable"
echo y > "$W/net.burp"
RCLONE_CONFIG_DEAD_TYPE=sftp RCLONE_CONFIG_DEAD_HOST=127.0.0.1 RCLONE_CONFIG_DEAD_PORT=1 \
  CLOUD_ARCHIVE_DRIVE_REMOTE=dead "$BIN/cloud-archive" "$W/net.burp" >"$T/out" 2>&1
check "archive fails, local kept"       '[ $? -ne 0 ] && [ -f "$W/net.burp" ]'

echo "14. Insufficient cloud space (20 MB disk image as 'Drive')"
if hdiutil create -quiet -size 20m -fs HFS+ -volname catest "$T/small.dmg" \
   && DMG_MNT="$(hdiutil attach -nobrowse "$T/small.dmg" 2>/dev/null | awk -F'\t' '/catest/ {print $NF}')" && [ -n "$DMG_MNT" ]; then
  rclone config create smalldrive alias remote="$DMG_MNT" >/dev/null
  head -c 52428800 /dev/urandom > "$W/huge.burp"
  CLOUD_ARCHIVE_DRIVE_REMOTE=smalldrive "$BIN/cloud-archive" "$W/huge.burp" >"$T/out" 2>&1
  check "archive refused for space, local kept" '[ $? -ne 0 ] && grep -q "Not enough Google Drive space" "$T/out" && [ -f "$W/huge.burp" ]'
else
  fail "could not create disk image for space test"
fi

echo "15. Dangerous paths are refused before anything happens"
for p in / "$HOME" "$HOME/Library" /Users /tmp /System/Library "$CLOUD_ARCHIVE_HOME"; do
  ( ca_check_safe_path "$(cd "$p" && pwd -P)" ) >/dev/null 2>&1
  check "refuses $p" '[ $? -ne 0 ]'
done
ln -s "$W" "$T/alink"; archive "$T/alink"
check "refuses symlink argument" '[ $? -ne 0 ] && [ -d "$W" ]'

echo "16. --list"
"$BIN/cloud-archive" --list >"$T/out" 2>&1
check "lists archived items, hides staging" 'grep -q client-a.burp "$T/out" && grep -q "Client B" "$T/out" && grep -q "Incomplete uploads" "$T/out"'

echo
echo "Passed: $PASS  Failed: $FAIL"
[ "$FAIL" -eq 0 ]
