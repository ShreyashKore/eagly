# App updates

How Eagly updates itself on macOS, Windows and Linux. On macOS, the update the
user confirms from the Restart pill quits Eagly, replaces the running bundle in
place and reopens it: no DMG window, no drag-and-drop. Windows and Linux keep
their installers, which open once Eagly has quit.

## The chip

`AppUpdateChip` (`lib/features/updates/update_chip.dart`) wraps `package:updat`
1.4.0's `UpdatWidget` — which checks the latest GitHub release once on mount —
with the header pill. Two things about that wiring matter:

- `openOnDownload: false`. `updat` defaults it to `true` and opens the installer
  from `startUpdate()` the moment the download finishes, i.e. while Eagly is
  still running. A finished download only turns the pill into "Restart".
- A single install attempt at a time. The state's `_installing` guard is set
  before the confirm dialog and cleared on anything that returns control
  (cancel, damaged download, other failure), so a second tap cannot start a
  parallel attempt while `quitAndInstall` runs.

Nothing else installs: `AppUpdateService.quitAndInstall` is the only entry
point, and it is reached only after the user confirms "Quit and install".

## Release metadata

`AppUpdateService` reads the latest published release from the GitHub API once
and memoises the payload for ten minutes (`_releaseCacheTtl`), so the version
lookup, the changelog and the asset share one request. The platform's stable
artifact (`eagly-macos.dmg`, `eagly-windows-setup.exe`, `eagly-linux.deb`) is
read for its `size` and optional `digest` (`sha256:<hex>`). Both are optional:
older releases and API changes may omit them, and a missing check must not block
an update.

`releaseAssetForVersion` tries the memoised latest release first. A newer
release may have come out since the download, so when the tag doesn't match it
asks GitHub for that exact tag (`/releases/tags/v<version>`) and uses that
asset. The checks are skipped only when the right release genuinely lists no
usable size or digest, or the lookup fails.

## Download verification

`verifyDownload` checks, in streamed chunks (a full DMG is never held in
memory): the path is a regular file, its length equals the published `size`,
and its sha256 equals the published digest.

The check runs when the user confirms Restart, **before anything quits**. On
failure the file is deleted, the release cache is reset (so a release published
since the download is read fresh), the chip re-checks and the pill goes back to
"Update", and a snack bar says the download was incomplete. Eagly never quits on
a failed check. A missing installer (cache cleared) is the same failure.

## Where downloads go

On macOS the download lands in `~/Library/Caches/<bundle id>/updates/`: the
helper consumes it, so the user never needs to see it. Windows and Linux keep
`~/Downloads`.

## Installing

### macOS pre-flight

Before quitting, the current bundle is found by walking up from
`Platform.resolvedExecutable`, and `hdiutil verify` checks the image's UDIF
checksums (which catch corruption a size check can't). This runs before the
no-bundle fallback too, so a damaged DMG is never opened. If `hdiutil` cannot be
started at all, that is logged and the image stays unverified — the helper
validates the app again after mounting it. Damage reported by `hdiutil` deletes
the image and takes the damaged-download path above.

The install mode follows from where Eagly runs:

- translocated (`/AppTranslocation/`) or from `/Volumes` → **fallback**: open
  the DMG after quitting, as before;
- the bundle's folder is writable by this user → **silent** in-place swap;
- a folder this user may not write → **fallback** too: replacing it needs root,
  and Eagly has no privileged helper, so it opens the DMG after quitting instead
  of escalating. See [plan/APP_UPDATES.md](../plan/APP_UPDATES.md).

### macOS helper

`AppUpdateService.macosHelperScript` is a bash script kept as a Dart string (so
it ships in the binary and is testable). It is written to a fresh `mktemp -d`
(0700) folder, started detached with `/bin/bash <script> --pid … --dmg …
--target … --version … --bundle-id com.gyanoba.eagly --log …` (plus, for tests,
`--no-relaunch` / `--no-fallback-open`), and it outlives Eagly.

1. Wait for the pid to exit (poll `kill -0`, 0.1 s; give up after 60 s).
2. Mount the DMG read-only at a `mktemp -d` mount point; an EXIT trap detaches
   it (retrying once) and removes temp and staging folders.
3. Require exactly one `*.app` at the mount root.
4. Validate the new app **before touching the old one**: bundle identifier,
   `CFBundleShortVersionString`, `codesign --verify --deep --strict`, and — once
   a Developer ID build exists — the Team ID of the app being replaced.
5. Stage with `ditto` in `<target parent>/.eagly-update-XXXXXX` on the same
   volume, strip `com.apple.quarantine`, and re-verify the staged copy.
6. Swap: `mv target → .eagly-old-…`, then `mv staged → target` (both renames). A
   failed second rename restores the old app; the exit trap retries a restore
   before detaching or removing anything. The old copy is deleted afterwards.
7. On success: delete the DMG and reopen the target (retrying once).
8. On any failure: leave the old bundle in place, detach, clean up, and open the
   DMG so the user can still update by hand.

If starting the helper fails (temp folder, script write, spawn), the service
logs it and falls back to opening the installer after quitting. If that fallback
also fails, the error propagates and Eagly does not quit.

The helper appends to `~/Library/Logs/Eagly/updater.log`.

### Windows and Linux

After verification, Eagly starts a waiter that outlives it and opens the
installer once Eagly has exited. On Windows the waiter is PowerShell, with the
pid and installer path passed through `EAGLY_UPDATER_PID` and
`EAGLY_UPDATER_INSTALLER` and a fixed command text: Windows PowerShell 5.1 does
not parse `param(...)` in `-Command` text or bind extra arguments to it, and
keeps user data out of the command line. On Linux it is `/bin/sh` with an
`open`/`xdg-open` waiter. Eagly then terminates its tool processes and exits.

## Tests

- `test/app_update_service_test.dart`: release-asset parsing (size, digest
  present/absent/malformed), `verifyDownload`, bundle detection and install
  mode, the Windows launcher's arguments and environment, and `bash -n` on the
  helper script.
- `test/macos_updater_integration_test.dart` (macOS only): builds an
  ad-hoc-signed dummy app in a DMG with `hdiutil` and runs the real helper —
  successful install and cleanup, refused bundle id / version / tampered /
  truncated image, rollback and reopening.

## Known limitations

- **Ad-hoc signing.** Release builds are ad-hoc signed, not notarized, so the
  Team ID check cannot bite yet; `codesign --verify` still proves bundle
  integrity, and authenticity rests on HTTPS to GitHub plus the API digest.

## Future work

Updates that need root, Developer ID signing, an appcast and background
installs are planned in [plan/APP_UPDATES.md](../plan/APP_UPDATES.md).
