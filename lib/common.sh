# Shared helpers for cloud-archive / cloud-restore / cloud-archive-setup.
# Sourced, not executed. Compatible with the macOS system bash (3.2).

set -euo pipefail
umask 077

CA_HOME="${CLOUD_ARCHIVE_HOME:-$HOME/.config/cloud-archive}"
CA_KEYCHAIN_PREFIX="${CLOUD_ARCHIVE_KEYCHAIN_PREFIX:-cloud-archive}"
CA_DRIVE="${CLOUD_ARCHIVE_DRIVE_REMOTE:-gdrive}"     # Google Drive remote name in rclone.conf
CA_FOLDER="${CLOUD_ARCHIVE_FOLDER:-CloudArchive}"   # Drive folder holding the encrypted archive
CA_REMOTE="cloudarchive"                            # crypt remote, built from Keychain at runtime
CA_STAGING=".incomplete"                            # uploads land here until verified

CA_KC_CONFIG="$CA_KEYCHAIN_PREFIX-config"
CA_KC_CRYPT_PW="$CA_KEYCHAIN_PREFIX-crypt-password"
CA_KC_CRYPT_SALT="$CA_KEYCHAIN_PREFIX-crypt-salt"

# rclone.conf (holds the Drive OAuth token) is encrypted; its password lives in Keychain.
export RCLONE_CONFIG="$CA_HOME/rclone.conf"
export RCLONE_PASSWORD_COMMAND="security find-generic-password -s $CA_KC_CONFIG -w"
export RCLONE_ASK_PASSWORD=false

if [ -t 2 ]; then
  C_RED=$'\033[31m' C_GRN=$'\033[32m' C_YLW=$'\033[33m' C_DIM=$'\033[2m' C_OFF=$'\033[0m'
else
  C_RED='' C_GRN='' C_YLW='' C_DIM='' C_OFF=''
fi

info() { printf '%s==>%s %s\n' "$C_DIM" "$C_OFF" "$*" >&2; }
warn() { printf '%sWARNING:%s %s\n' "$C_YLW" "$C_OFF" "$*" >&2; }
ok()   { printf '%s✔%s %s\n' "$C_GRN" "$C_OFF" "$*" >&2; }
die()  { printf '%sERROR:%s %s\n' "$C_RED" "$C_OFF" "$*" >&2; exit 1; }

# Progress bars only when a human is watching; one-line stats for the Mac app.
ca_progress_flag() {
  if [ "${CLOUD_ARCHIVE_UI:-}" = 1 ]; then echo "--stats=1s --stats-one-line --stats-log-level=NOTICE"
  elif [ -t 1 ]; then echo "--progress"
  else echo "--stats=0"; fi
}

keychain_get() { security find-generic-password -s "$1" -w 2>/dev/null; }
keychain_has() { security find-generic-password -s "$1" >/dev/null 2>&1; }

# Store a secret read from stdin so it never appears in process arguments.
keychain_put() {
  local service="$1" label="$2" secret
  IFS= read -r secret || [ -n "$secret" ]   # accept input without a trailing newline
  [ -n "$secret" ] || return 1
  printf '%s\n%s\n' "$secret" "$secret" \
    | security add-generic-password -a "$USER" -s "$service" -l "$label" -w >/dev/null 2>&1
}

human_bytes() {
  awk -v b="$1" 'BEGIN { split("B KB MB GB TB", u); i = 1
    while (b >= 1024 && i < 5) { b /= 1024; i++ }
    printf (i == 1 ? "%d %s" : "%.1f %s"), b, u[i] }'
}

json_num() { sed -n "s/.*\"$1\"[[:space:]]*:[[:space:]]*\([0-9][0-9]*\).*/\1/p" | head -n1; }

# Fail early with a clear message instead of a cryptic rclone error.
ca_preflight() {
  command -v rclone >/dev/null 2>&1 || die "rclone is not installed. Run cloud-archive-setup first."
  [ -f "$RCLONE_CONFIG" ] || die "No config at $RCLONE_CONFIG. Run cloud-archive-setup first."
  keychain_has "$CA_KC_CONFIG" || die "Keychain item '$CA_KC_CONFIG' missing. Run cloud-archive-setup."

  local pw salt
  pw="$(keychain_get "$CA_KC_CRYPT_PW")"   || die "Keychain item '$CA_KC_CRYPT_PW' missing. Run cloud-archive-setup."
  salt="$(keychain_get "$CA_KC_CRYPT_SALT")" || die "Keychain item '$CA_KC_CRYPT_SALT' missing. Run cloud-archive-setup."

  # The crypt remote exists only in this process's environment; the encryption
  # keys are never written to disk or passed on a command line.
  export RCLONE_CONFIG_CLOUDARCHIVE_TYPE=crypt
  export RCLONE_CONFIG_CLOUDARCHIVE_REMOTE="$CA_DRIVE:$CA_FOLDER"
  export RCLONE_CONFIG_CLOUDARCHIVE_FILENAME_ENCRYPTION=standard
  export RCLONE_CONFIG_CLOUDARCHIVE_DIRECTORY_NAME_ENCRYPTION=true
  export RCLONE_CONFIG_CLOUDARCHIVE_FILENAME_ENCODING=base32
  RCLONE_CONFIG_CLOUDARCHIVE_PASSWORD="$(printf '%s\n' "$pw" | rclone obscure -)"
  RCLONE_CONFIG_CLOUDARCHIVE_PASSWORD2="$(printf '%s\n' "$salt" | rclone obscure -)"
  export RCLONE_CONFIG_CLOUDARCHIVE_PASSWORD RCLONE_CONFIG_CLOUDARCHIVE_PASSWORD2
  unset pw salt

  rclone listremotes 2>/dev/null | grep -qx "$CA_DRIVE:" \
    || die "Cannot read remote '$CA_DRIVE' from $RCLONE_CONFIG (wrong config password in Keychain?)."
}

# Archive entries are plain names at the top level of the archive.
ca_validate_name() {
  local name="$1"
  case "$name" in
    ''|.|..)          die "Invalid name: '$name'" ;;
    */*)              die "Name must not contain '/': $name" ;;
    "$CA_STAGING")    die "'$CA_STAGING' is reserved." ;;
  esac
  case "$name" in *$'\n'*) die "Name must not contain newlines." ;; esac
}

# Returns 0 = exists, 1 = not found. Any other failure (network, auth) aborts.
ca_remote_exists() {
  local out rc=0
  out="$(rclone lsjson --stat "$1" 2>&1)" || rc=$?
  case $rc in
    0) return 0 ;;
    3|4) return 1 ;;
    *) printf '%s\n' "$out" | tail -n 3 >&2
       die "Could not reach the archive (rclone exit $rc). Check your connection / Google auth." ;;
  esac
}

ca_remote_is_dir() { rclone lsjson --stat "$1" 2>/dev/null | grep -q '"IsDir": *true'; }

# Absolute physical path of an existing file or directory (no symlink resolution of the leaf).
abs_path() {
  local p="$1" dir base
  dir="$(cd "$(dirname -- "$p")" && pwd -P)" || return 1
  base="$(basename -- "$p")"
  if [ "$dir" = "/" ]; then printf '/%s\n' "$base"; else printf '%s/%s\n' "$dir" "$base"; fi
}

# Refuse paths whose deletion would be catastrophic.
ca_check_safe_path() {
  local p="$1" home
  home="$(cd "$HOME" && pwd -P)"
  case "$p" in
    /|/.|/..) die "Refusing to archive the filesystem root." ;;
  esac
  case "$home/" in
    "$p"/*) die "Refusing to archive $p: it contains your home directory." ;;
  esac
  [ "$p" = "$home" ] && die "Refusing to archive your home directory."
  case "$p/" in
    "$CA_HOME"/*) die "Refusing to archive cloud-archive's own config." ;;
    "$home/Library/"|/System/*|/usr/*|/bin/*|/sbin/*|/private/etc/*|/private/var/|/private/tmp/|/Volumes/*/)
      case "$p" in /Volumes/*/*) ;; *) die "Refusing to archive system location $p." ;; esac ;;
  esac
  local depth
  depth="$(printf '%s' "$p" | tr -cd '/' | wc -c | tr -d ' ')"
  [ "$depth" -ge 2 ] || die "Refusing to archive top-level path $p."
}

# Prints the processes holding files open under $1; returns 0 if anything is open.
ca_in_use() {
  local p="$1" out
  if [ -d "$p" ]; then
    out="$(lsof -n +D "$p" 2>/dev/null | awk 'NR>1 {print "    " $1 " (pid " $2 "): " $NF}' | sort -u | head -n 10)"
  else
    out="$(lsof -n -- "$p" 2>/dev/null | awk 'NR>1 {print "    " $1 " (pid " $2 ")"}' | sort -u | head -n 10)"
  fi
  [ -n "$out" ] || return 1
  printf '%s\n' "$out" >&2
  return 0
}
