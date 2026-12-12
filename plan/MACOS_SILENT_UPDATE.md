# macOS silent update on "Restart"

Goal: when the user confirms the Restart pill, Eagly quits, the new version is
installed in place of the running bundle, and Eagly reopens. No DMG window, no
drag-and-drop. If anything goes wrong, fall back to the old behaviour (open the
DMG after quit) so the user is never left without a way to update.

Windows and Linux keep their current installers, but get the same download
verification.

## Facts this plan rests on

- Updater: `package:updat` 1.4.0, configured in
  `lib/features/updates/update_chip.dart`; release lookup and post-quit launch in
  `lib/services/app_update_service.dart`.
- `updat`'s `downloadRelease` does `http.get` then `writeAsBytes` straight to the
  final path, with no length or checksum check, then sets `readyToInstall`
  regardless. A truncated or corrupted file can therefore reach "Restart".
- The GitHub Releases API returns, per asset, `size` and (since June 2025)
  `digest: "sha256:<hex>"`. Verified for v1.8.5 `eagly-macos.dmg`. Treat `digest`
  as optional (older releases / API changes): size check alone then.
- Release builds are **ad-hoc signed** (`codesign -dv`: `Signature=adhoc`,
  `TeamIdentifier=not set`), not notarized. So a Team ID match is impossible
  today; `codesign --verify --deep --strict` still proves the bundle's integrity
  (sealed resources unchanged). Authenticity comes from HTTPS to GitHub plus the
  API digest.
- The DMG holds `eagly.app` (lowercase) and an `/Applications` link
  (`macos/packaging/dmg/make_config.yaml`). Bundle id `com.gyanoba.eagly`.
- Quarantine: Eagly isn't sandboxed and downloads via Dart's HTTP client, so the
  DMG should not get `com.apple.quarantine`. Strip it from the staged app anyway.
- App Translocation: a quarantined app launched from where it was unpacked runs
  from a random read-only path under `/private/var/folders/.../AppTranslocation/`.
  It cannot be replaced in place (same limitation Sparkle documents). Same for
  running straight from a mounted DMG (`/Volumes/...`).
- Sparkle's model, which this follows: a separate helper waits for the app to
  exit, validates the new bundle, stages it on the same volume as the target so
  the final move is a rename, swaps, then relaunches.

## Design

### 1. Release metadata (Dart, all platforms)

`AppUpdateService` fetches the latest release JSON once and keeps the platform
asset's `size` and optional sha256 (`ReleaseAsset { int size; String? sha256; }`).
`getLatestVersion` / `getChangelog` reuse the same fetch instead of calling the
API twice.

### 2. Download verification (Dart, all platforms)

`verifyDownload(File file, ReleaseAsset asset)`:
- file exists, length == `asset.size`;
- if `asset.sha256` is set, streaming sha256 (package `crypto`, already a
  transitive dep? add it if not) equals it, case-insensitive.

Run it when the user confirms Restart, **before quitting**. On failure: delete
the file, call the chip's `checkForUpdate` so the pill goes back to "Update",
and show a snackbar: "The update download was incomplete or damaged. Download it
again." Never quit on a failed check.

Also: macOS downloads go to `~/Library/Caches/<bundle id>/updates/`
(path_provider `getApplicationCacheDirectory`) instead of `~/Downloads`, since
the user never needs to see the file. Windows/Linux unchanged.

### 3. Pre-flight before quitting (Dart, macOS)

- Current bundle = walk up from `Platform.resolvedExecutable` to the `*.app`
  directory.
- `hdiutil verify <dmg>` must succeed (UDIF internal checksums: catches
  corruption the size check can't if the digest is missing).
- Decide the mode:
  - bundle path contains `/AppTranslocation/` or starts with `/Volumes/` →
    **fallback** (open DMG after quit, current behaviour);
  - parent directory of the bundle writable by this user → **silent**;
  - otherwise → **silent with admin prompt** (see 4f).
- Any exception in pre-flight → fallback, logged.

### 4. Helper script (macOS)

A bash script kept as a Dart string constant (so it ships with the binary and
is testable), written to a fresh `mktemp -d` dir with mode 0700, started
detached: `/bin/bash <script> --pid <pid> --dmg <path> --target <bundle path>
--version <x.y.z> --bundle-id com.gyanoba.eagly --log <path>` plus
`--no-relaunch` / `--no-fallback-open` for tests. `set -euo pipefail`, all
variables quoted, logs every step with timestamps to
`~/Library/Logs/Eagly/updater.log`.

Steps:
a. Wait for the pid to exit (poll `kill -0`, 0.1 s). Give up after 60 s → log,
   fallback.
b. Mount: `hdiutil attach -nobrowse -readonly -noautoopen -mountpoint <mktemp -d>`.
   `trap` on EXIT detaches (`hdiutil detach -force`, retry) and removes temp/staging
   dirs.
c. Exactly one `*.app` at the mount root, else fail.
d. Validate the new app, before touching the old one:
   - `CFBundleIdentifier` == `--bundle-id` (PlistBuddy);
   - `CFBundleShortVersionString` == `--version`;
   - `codesign --verify --deep --strict` passes;
   - if the *current* app has a TeamIdentifier (future Developer ID builds), the
     new one must have the same one.
e. Stage: `ditto` the app to `<target parent>/.eagly-update-<random>/` (same
   volume → final move is an atomic rename). `xattr -dr com.apple.quarantine` on
   the staged copy (ignore "no such xattr"). Re-run `codesign --verify --deep
   --strict` on the staged copy (catches a bad copy / full disk).
f. Swap: `mv target → <parent>/.eagly-old-<random>`; `mv staged → target`. If the
   second `mv` fails, move the old one back and fail. Then `rm -rf` the old copy
   (failure here only logs). In admin mode, run e–f through
   `osascript -e 'do shell script "..." with administrator privileges'` by
   re-invoking this same script with `--swap-only` and the same arguments,
   quoted with `quoted form of`. User cancels → fallback.
g. Success: delete the DMG, `open "$target"` (unless `--no-relaunch`).
h. Failure at any step before the swap completes: clean up, leave the old app
   untouched, `open "$dmg"` (unless `--no-fallback-open`) so the user can still
   update by hand, exit non-zero. Failure after the swap: relaunch whatever is at
   the target.

### 5. Dart wiring

- `AppUpdateService.quitAndOpenInstaller(version)` becomes
  `quitAndInstall(version)`: verify download → (macOS) pre-flight + spawn helper,
  (Windows/Linux) existing waiters → terminate tool processes → `exit(0)`.
- Keep `openOnDownload: false` (PR 99).
- Copy: confirm dialog "Eagly will quit, install v$x and reopen. Save any
  unfinished work first." on macOS; pill tooltip "Quit Eagly and install the
  update". Keep the current wording on Windows/Linux.

### 6. Tests

- Unit: `verifyDownload` (ok; wrong size; wrong hash; digest absent → size only;
  missing file). Release-asset parsing (digest present / absent / malformed).
  Bundle-path detection (normal, translocated, `/Volumes`).
- Script: `bash -n` syntax check (all platforms with bash).
- macOS-only integration test (skip elsewhere): build a dummy `Fake.app`
  (Info.plist + executable, `codesign -s -`), `hdiutil create` a DMG from it,
  "install" over an older dummy app in a temp dir with an already-exited pid and
  `--no-relaunch --no-fallback-open`. Assert: swapped and version updated; no
  leftover staging dirs; volume detached. Negative cases: wrong bundle id, wrong
  version, tampered (modified file after signing → codesign fails), truncated DMG
  → old app untouched, non-zero exit.

### 7. Docs

Add an "App updates" note to AGENTS.md: updat with `openOnDownload: false`,
verification, the macOS helper and its fallback, the log path.

## Out of scope

- Developer ID signing / notarization (would enable the Team ID check for real).
- EdDSA-signed appcast (Sparkle-style). The GitHub digest over HTTPS covers
  corruption; it does not protect against a compromised GitHub account.
- Delta updates, background auto-install without the user pressing Restart.
