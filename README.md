# iphone-media

A macOS command-line tool that copies photos and videos from a USB-connected iPhone to a local folder or an external drive, and deletes items from the iPhone **only after they have been verified** and the user has explicitly approved the deletion.

- No third-party dependencies: only ImageCaptureCore, Foundation, CryptoKit and Darwin.
- The default is **copy only**; originals stay on the iPhone. Deletion happens only in `move` / `delete`, and only for groups that pass every safety check.
- Design specification (Korean): [`docs/design-spec.ko.md`](docs/design-spec.ko.md)

## Installation (from the release zip)

The release file `iphone-media-<version>-macos.zip` contains a Developer ID–signed, Apple-notarized executable and the `LICENSE`. Requires macOS 14 or later.

**1. Verify the download** (optional, recommended)

```bash
cd ~/Downloads
shasum -a 256 -c iphone-media-0.3.0-macos.zip.sha256
```

`iphone-media-0.3.0-macos.zip: OK` means the file has not been altered.

**2. Unzip**

```bash
unzip iphone-media-0.3.0-macos.zip
```

**3a. Install for your user only** (no administrator password, recommended)

```bash
mkdir -p ~/.local/bin
mv iphone-media ~/.local/bin/
grep -q '.local/bin' ~/.zshrc || echo 'export PATH="$HOME/.local/bin:$PATH"' >> ~/.zshrc
source ~/.zshrc
```

**3b. Install system-wide** (administrator password required)

```bash
sudo mkdir -p /usr/local/bin
sudo mv iphone-media /usr/local/bin/
```

`/usr/local/bin` is normally already on `PATH`. It may not exist on Apple silicon Macs, hence `mkdir -p`.

**4. Check the installation**

```bash
which iphone-media
iphone-media --version      # e.g. iphone-media 0.3.0 (build 5)
iphone-media --help         # full usage
```

On first launch Gatekeeper checks the notarization online. If it is blocked while offline, right-click the file in Finder and choose Open once.

**Update**: repeat steps 2–3 with the new zip; the old executable is replaced.

**Uninstall**

```bash
rm ~/.local/bin/iphone-media            # if installed with 3a
sudo rm /usr/local/bin/iphone-media     # if installed with 3b
```

Your backup folder (the `--dest` path) is left untouched.

## Before you start

1. Connect the iPhone with a data-capable USB cable.
2. Unlock the iPhone and accept **Trust This Computer**.
3. While working, set **Settings › Display & Brightness › Auto-Lock** to **Never** (iOS blocks USB access when the phone locks). Restore it afterwards.
4. Close Photos or Image Capture if they open automatically.

## Usage

```bash
iphone-media devices                                             # list devices and their device keys
iphone-media list   --device 4705                                # files grouped (Live Photo, RAW+JPEG, AAE…)
iphone-media plan   --device 4705 --dest ~/Pictures/iphone-backup --max-size 20GB
iphone-media copy   --device 4705 --dest ~/Pictures/iphone-backup              # prints a Run ID
iphone-media verify --dest ~/Pictures/iphone-backup --run <RUN_ID>             # re-hash the backup
iphone-media move   --device 4705 --dest ~/Pictures/iphone-backup --dry-run
iphone-media move   --device 4705 --dest ~/Pictures/iphone-backup              # copy, then delete after confirmation
iphone-media delete --device 4705 --dest ~/Pictures/iphone-backup --run <RUN_ID> [--dry-run]
iphone-media resume --dest ~/Pictures/iphone-backup --run <RUN_ID>             # continue an interrupted copy
```

`iphone-media --help` describes every command and option in detail.

### Commands

| Command | What it does |
|---|---|
| `devices` | Lists connected iPhones/cameras with their device key. The last 4 characters of the key are the value for `--auto-delete`. |
| `list` | Shows the files exposed over USB, grouped by related files. Groups that cannot be deleted safely are marked `[deletion blocked: reason]`. Read-only. |
| `plan` | Shows file count, size, free space, file system, existing paths and blocked groups. Writes nothing. |
| `copy` | Copies only. Each file is downloaded to staging, size- and SHA-256-checked, synced, moved into place without overwriting, then re-hashed from the disk rather than the memory cache (V2). |
| `move` | Copies, then deletes verified groups from the iPhone. By default nothing is deleted if any copy fails, and a typed confirmation is required. |
| `delete` | Deletes from the iPhone only the items backed up by an earlier run (`--run`). Items that cannot be matched to the current iPhone catalog are never deleted. |
| `verify` | Re-hashes backed-up files against the run record. No iPhone needed. Exit code 5 on mismatch or missing file. |
| `resume` | Continues an interrupted copy. Never deletes, and never retries deletions whose outcome was unknown. |

Run IDs: `ls <dest>/.iphone-media/manifests/` (file name without `.json`).

### Selection options (`list` / `plan` / `copy` / `move`)

Selection always works on whole groups of related files. Options can be combined.

| Option | Meaning |
|---|---|
| `--max-size <size>` | Cumulative size limit, e.g. `500MB`, `20GB`, `1.5TB` (1 GB = 10⁹ bytes). Stops at the first group that would exceed it. |
| `--since <YYYY-MM-DD>` | From this date (inclusive, Mac local time). |
| `--before <YYYY-MM-DD>` | Before this date (exclusive). Files without a date are excluded when a date range is used. |
| `--folder <name>` | iPhone folder, e.g. `202612_a` or `DCIM/202612_a`. |
| `--ext <ext,...>` | Groups containing a file with one of these extensions, e.g. `mp4` or `mov,mp4`. |
| `--screen-recordings` | Files that look like screen recordings (name pattern `ABCD1234.MP4`; a heuristic — check with `list` first). |
| `--limit <N>` | At most N groups. |
| `--smallest-first` | Pick and process the smallest groups first (default order is oldest first). |

### Deletion options (`move` / `delete`)

| Option | Meaning |
|---|---|
| `--dry-run` | Show candidates and blocked groups only (`move --dry-run` also downloads nothing). |
| `--auto-delete <4 chars>` | Delete without the typed confirmation. The value must match the last 4 characters of the connected device's key, otherwise nothing is deleted. Without it, you must type `DELETE <file count> <4 chars>`. |
| `--each` | (`move` only, requires `--auto-delete`) Copy → verify → delete each group immediately, freeing iPhone space as it goes. Stops everything at the first failure or mismatch, except that a file ImageCaptureCore did not deliver (already excluded from deletion) is reported at the end if it cannot be copied. |
| `--full-verify` | **Default.** Read the original over USB and compare SHA-256 against the backup. |
| `--prefer-fingerprint` | Accept matching Apple fingerprints. A missing or different fingerprint triggers a full SHA-256 comparison. |
| `--trust-transfer` | Skip the source re-read. Transfer checks and a local re-hash cannot detect a different original with the same name and size. |

Choose at most one verification option. Full verification can take longer on large videos.

### Other options

| Option | Meaning |
|---|---|
| `--json` | Write results as JSON to stdout (progress goes to stderr). |
| `--catalog-timeout <s>` | Maximum time for receiving and reconciling the iPhone catalog (default 900). If reconciliation does not finish in time, that run deletes nothing. |
| `--discovery-timeout <s>` | Device discovery time (default 30). |
| `--session-timeout <s>` | Session open time (default 60). |
| `-v`, `--version` | Print the version. |

## Safety model

| Area | Behavior |
|---|---|
| Catalog completeness | `move` runs the full check first and copies and deletes only after it passes; if it fails, `move` stops without copying anything (use `copy` to back up without deleting). The check reads every PTP object (and any missing parent folders) once, and requires each file the iPhone reports to appear in the received catalog with the same folder path, name and size, with the same total count and no duplicate paths; then it queries the full handle list again. ImageCaptureCore may report object ID 0 for every item (seen with iOS 27); in that case the device IDs are taken from this path match and used by the later deletion checks. Items ImageCaptureCore delivers late during the check are included, because the match uses the final received catalog; a change to the device handle list, a change to the received catalog during the final check, a missing path or a mismatch fails the check. If delivery has stopped for 15 seconds and only small non-media companion files (up to 16 MB, e.g. an edit `.AAE` or a `.DAT`) are missing, they are taken from the iPhone's own list: they are copied directly with a read-only PTP `GetObject`, and they and any file related to them by name are never deleted. A missing photo or video still fails the check. These files are always copied first, whatever selection options are used. If the photo or video one of them belongs to cannot be found by name, nothing is deleted unless that file is backed up in the same run. On a library of about 18,700 objects the check takes about 4 minutes (the iPhone answers about 75–80 object queries per second and does not support bulk listing). |
| Grouping | Files are grouped only by API relationships (sidecars, paired RAW, group/related UUID). Files related only by file name are **copied but never deleted**. |
| Download | Per-file staging, `deleteAfterSuccessfulDownload: false`, returned file name validated, 120 s no-progress timeout, up to 2 retries, failed attempts quarantined (not deleted). |
| Commit | `F_FULLFSYNC` → `renamex_np(RENAME_EXCL)` (no overwrite) → directory sync → re-hash of the final file (V2). This re-hash, the one before each deletion and `verify` clear the macOS file cache first, so the data is read from the drive (a cache inside the drive itself cannot be controlled). |
| Records | Every state change is appended to a JSONL log with fsync; snapshots are replaced atomically; the log is replayed on open. |
| Destination volume | For `/Volumes/<name>` paths the volume must really be mounted; volume UUID and `st_dev` are re-checked before every write and delete. |
| Group composition | Before each deletion, the group's current members and handles must match the plan. If the only observed changes are the exact removals for a successfully deleted group, the tool removes that group from its index. Other changes or missing removal events trigger a fresh catalog check before the next deletion. |
| Deletion gates | Connected, unlocked, delete capability present, stable device ID, same device as the run, same destination volume, catalog completeness established. |
| Before each deletion | Backup re-hash → selected source check → durable deletion intent → final volume, path, file identity, timestamp and cancellation checks → delete request. The method used is stored per file in `sourceVerificationMethod`. |
| Results | After every group, a fresh PTP handle list must confirm removal of each successful item. The tool stops if unrelated objects disappear, a device error occurs or the results conflict. Unconfirmed items are recorded as `deleteUnknown` and never retried automatically. This detects unexpected removals after the request and cannot undo them. |
| Approval | Typed `DELETE <count> <4 chars>`, or `--auto-delete <4 chars>` matching the device. `--yes` is rejected. |

## Storage layout

```text
<dest>/media/<device-key>/<YYYY>/<MM>/<group-id>/<original file name>
<dest>/.iphone-media/manifests/<RUN_ID>.json   run record (per-file state, hash, verification method)
<dest>/.iphone-media/logs/<RUN_ID>.jsonl       state-change log
<dest>/.iphone-media/quarantine/               failed temporary files (kept, not deleted)
```

Running the same command again never overwrites existing backups; identical files are accepted as already present.

Keep the backup folder outside any working folder you might delete (for example `~/Pictures/iphone-backup` or an external drive), and keep a second copy of important photos.

## Log file

Every run of a command writes `~/.iphone-media/log.txt` (folder mode 700, file mode 600). Each line has a timestamp and a tag:

- `START` / `END`: version, arguments, OS, exit code and duration.
- `INFO` / `OUT`: everything printed on screen.
- `DETAIL`: what is not printed, including the following:
  - options and the plan
  - device and session events, including lock and unlock
  - ImageCaptureCore catalog events
  - catalog-check counts and result
  - each download (time, size, SHA-256, final path)
  - source checks
  - backup re-hashes
  - each delete request, the device response, and the post-delete inventory audit
- `PROMPT` / `INPUT`: confirmation prompts and what was typed.
- `SIGNAL`: Ctrl+C.

Per-object PTP queries during the catalog check (about 18,700 per run) are summarized rather than logged one by one. When the file grows past 50 MB it is renamed to `log.1.txt` and a new one is started. `--help` and `--version` are not logged.

## Building from source

```bash
xcode-select -p || xcode-select --install
./scripts/check-sdk.sh                  # check that the ImageCaptureCore APIs used exist in the SDK
swift build -c release
swift test
.build/release/iphone-media --help
otool -L .build/release/iphone-media    # only system frameworks should be linked
```

`Info.plist` (version and `NSCameraUsageDescription`) is embedded into the executable with the linker's `-sectcreate`.

The device adapter (`Sources/MediaCore/ImageCaptureAdapter.swift`) compiles only on macOS. All other logic is platform-independent and covered by tests that use a fake camera, so `swift test` also runs on Linux.

## Making a release (`scripts/release.sh`)

Builds, signs and notarizes the distributable zip, then commits everything to `main` — leaving the repository ready for `git push`. Run on macOS with Xcode or the Command Line Tools installed.

### One-time setup

1. A **Developer ID Application** certificate in the keychain:
   ```bash
   security find-identity -v -p codesigning     # look for "Developer ID Application: …"
   ```
2. A **notarization keychain profile**. A profile saved for another project can be reused:
   ```bash
   xcrun notarytool history --keychain-profile cokacrecorder-notary | head -3   # works → reuse it
   ```
   Otherwise save one once, with either:
   ```bash
   # an app-specific password (account.apple.com › Sign-In and Security › App-Specific Passwords)
   xcrun notarytool store-credentials "notary" --apple-id "<Apple ID>" --team-id "58D934A2CR"
   # or an App Store Connect API key (no password)
   xcrun notarytool store-credentials "notary" --key AuthKey_XXXX.p8 --key-id <Key ID> --issuer <Issuer ID>
   ```

### Run

```bash
cd iphone-media
NOTARY_PROFILE=cokacrecorder-notary ./scripts/release.sh
```

### Environment variables

| Variable | Default | Meaning |
|---|---|---|
| `NOTARY_PROFILE` | `notary` | Keychain profile used for notarization |
| `IDENTITY` | `Developer ID Application: Seungtae Kim (58D934A2CR)` | Signing certificate |
| `ARCHS` | `arm64 x86_64` | Architectures to build. `arm64` alone builds an Apple silicon–only binary (will not run on Intel Macs) |
| `SKIP_NOTARIZE` | (unset) | `1` signs without notarizing (for use on your own Mac) |
| `SKIP_GIT` | (unset) | `1` skips the git check and commit |
| `GIT_REMOTE_URL` | `https://github.com/kstost/iphone-media.git` | If the folder is not a repository, it is attached to this remote and continues from `origin/main` instead of starting a new history. Set empty to disable |

```bash
ARCHS=arm64 NOTARY_PROFILE=cokacrecorder-notary ./scripts/release.sh   # Apple silicon only
SKIP_NOTARIZE=1 ./scripts/release.sh                                    # sign only
```

### Steps

1. Check the signing certificate and notarization profile, and git (user name/e-mail set; current branch must be `main`, or the folder is not yet a repository)
2. `swift test` — abort on any failure
3. Release build for `ARCHS`
4. Link check: only system libraries (`/System/Library`, `/usr/lib`), and `Info.plist` embedded
5. Developer ID signing (hardened runtime, secure timestamp, identifier = `CFBundleIdentifier`)
6. Zip the executable and `LICENSE`
7. Submit for notarization and wait — abort unless `status: Accepted`, printing the log command
8. Write the SHA-256 checksum
9. `git add -A` and commit on `main` as `Release v<version> (build <n>)`, with the zip name and SHA-256 in the message. If the folder is not a repository yet, it is initialized with branch `main`. Nothing is pushed; the script prints the push command (or how to add a remote).

If any step fails, nothing is committed. `dist/`, `.build/` and `.swiftpm/` are git-ignored.

### Output (`dist/`)

| File | Description |
|---|---|
| `iphone-media` | Signed executable |
| `iphone-media-<version>-macos.zip` | **The distributable** (notarized), with `LICENSE` |
| `iphone-media-<version>-macos.zip.sha256` | Checksum |

### Bumping the version

Edit `Sources/iPhoneMediaCLI/Info.plist` before releasing; `iphone-media --version` and the zip name follow it.

- `CFBundleShortVersionString`: user-visible version (e.g. `0.1.0` → `0.2.0`)
- `CFBundleVersion`: build number (increase by 1 for each release)

### Checks and troubleshooting

```bash
lipo -info dist/iphone-media
codesign -dvv dist/iphone-media 2>&1 | grep -E "Authority|TeamIdentifier|Runtime"
dist/iphone-media --version
```

- **Notarization failed**: run the `xcrun notarytool log <ID> --keychain-profile …` command the script prints.
- **`x86_64 architecture is deprecated` warning**: harmless. Use `ARCHS=arm64` if you do not need Intel support.
- **Stapling**: a bare executable cannot carry a stapled ticket, so Gatekeeper checks notarization online on first launch on another Mac.
- `dist/` is git-ignored.

## Out of scope

Originals stored only in iCloud, hidden or locked albums, albums, favorites, edit history, and emptying **Recently Deleted** are not handled. **Deletion is permanent: items deleted over USB do not go to Recently Deleted** (checked on iOS 27.2.1). If iCloud Photos is enabled, deletions propagate to iCloud and your other devices.

## Exit codes

| Code | Meaning |
|---|---|
| 0 | Success |
| 2 | Invalid arguments |
| 3 | Device, permission or lock error |
| 4 | Catalog error |
| 5 | Copy or verification failure |
| 6 | Destination volume or record error |
| 7 | Deletion failed, blocked or outcome unknown |
| 130 | Interrupted by the user (Ctrl+C) |

## Disclaimer

THIS SOFTWARE IS PROVIDED "AS IS," WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE, AND NON-INFRINGEMENT.

IN NO EVENT SHALL THE AUTHOR, COPYRIGHT HOLDERS, OR CONTRIBUTORS BE LIABLE FOR ANY CLAIM, DAMAGES, OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT, OR OTHERWISE, ARISING FROM, OUT OF, OR IN CONNECTION WITH THE SOFTWARE OR THE USE OF THE SOFTWARE.

This includes, but is not limited to:

- Data loss or corruption
- System damage or malfunction
- Security breaches or vulnerabilities
- Financial loss
- Direct, indirect, incidental, special, punitive, or consequential damages

The user assumes full responsibility for all consequences arising from the use of this software, whether such use was intended, authorized, or foreseeable.

**ALL RISKS ASSOCIATED WITH USE ARE BORNE BY THE USER.**

## License

[MIT License](LICENSE) © 2026 Seungtae Kim

This software is provided "as is", without warranty of any kind. Because it can delete photos, keep separate backups of anything important.
