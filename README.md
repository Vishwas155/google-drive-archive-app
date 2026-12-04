# cloud-archive

Move finished files or folders (Burp projects, engagement folders, anything) into an
**encrypted** Google Drive archive to free local disk space, and bring them back later.

```bash
cloud-archive ~/BurpProjects/client-a.burp     # encrypt → upload → verify → delete local
cloud-archive ~/Engagements/client-b           # folders work the same way
cloud-archive --keep ~/some/folder             # archive but keep the local copy
cloud-archive --list                           # what's in the archive

cloud-restore client-a.burp                    # into the current folder
cloud-restore client-b ~/Engagements           # into a specific folder
```

Built on [rclone](https://rclone.org) (Google Drive + `crypt`). No daemon, no database.

## Mac app

`~/Applications/Cloud Archive.app` is a small window on top of the same scripts:

- Drop files or folders on the window (or on the Dock icon) to archive; choose whether to
  keep the local copy.
- The list shows everything archived (search, sort); **Restore…** asks where to put it.
- Live progress, Cancel (safe: nothing is deleted), a Log button, and a notification when
  a long job finishes in the background.
- If setup hasn't been run, the app offers to open it in Terminal.

Rebuild after editing `ui/CloudArchive.swift`: `~/cloud-archive/ui/build.sh` (needs only the
Xcode Command Line Tools).

## Setup (once per Mac)

```bash
~/cloud-archive/bin/cloud-archive-setup
```

This installs rclone if needed, creates the encryption keys in macOS Keychain, opens a
browser for Google sign-in, runs an upload/verify/download self-test, and puts
`cloud-archive` / `cloud-restore` in `~/.local/bin`.

**Back up the two Keychain items `cloud-archive-crypt-password` and
`cloud-archive-crypt-salt` to your password manager.** Without them the archive cannot be
decrypted. On a new Mac, run setup and choose option 2 to enter them.

## How it stays safe

| Step | Archive | Restore |
|---|---|---|
| In use | `lsof` check: aborts if any process (e.g. Burp) has it open | — |
| Collision | Refuses if the name is already archived | Refuses if the target exists locally |
| Space | Checks Drive free space first | Checks local free space first |
| Transfer | Encrypted upload into a hidden staging area | Download into a hidden temp folder |
| Verify | `rclone cryptcheck`: re-encrypts local data and compares with Drive's MD5s | Same check on the downloaded copy |
| Publish | Moves staging → archive, verifies again, **then** deletes local | Moves temp → target (atomic, never overwrites) |

Any failure or Ctrl-C leaves the local copy (archive) or the cloud copy (restore) untouched.
An interrupted upload resumes when you run the same command again.

## Security

- File contents **and names** are encrypted on the Mac (rclone crypt: XSalsa20-Poly1305).
  Drive only sees random names under `My Drive/CloudArchive`.
- The encryption keys live only in Keychain and are passed to rclone through the process
  environment, never written to disk or shown on a command line.
- `~/.config/cloud-archive/rclone.conf` (the Google token) is itself encrypted; its password
  is in Keychain (`cloud-archive-config`).
- Check your client contracts: some forbid assessment data in any third-party cloud.

## Limits

- File contents, folder structure, empty folders, symlinks and modification times are
  preserved; Unix permissions, extended attributes and hard links are not.
- Google Drive caps uploads at 750 GB/day and is slow with many thousands of tiny files.
  For such folders, `tar` them first.

## Settings (optional environment variables)

| Variable | Default |
|---|---|
| `CLOUD_ARCHIVE_FOLDER` | `CloudArchive` (Drive folder) |
| `CLOUD_ARCHIVE_RESTORE_DIR` | current folder |
| `CLOUD_ARCHIVE_HOME` | `~/.config/cloud-archive` |

If Google access expires: `RCLONE_CONFIG=~/.config/cloud-archive/rclone.conf RCLONE_PASSWORD_COMMAND="security find-generic-password -s cloud-archive-config -w" rclone config reconnect gdrive:`

## Tests

```bash
~/cloud-archive/tests/run-tests.sh       # 42 CLI checks against a local fake "Drive"; throwaway Keychain items
~/cloud-archive/tests/run-app-tests.sh   # 19 checks of the app's list/archive/cancel/restore logic
~/cloud-archive/tests/run-setup-tests.sh # 17 checks of setup: first run, re-run, key recovery
```
