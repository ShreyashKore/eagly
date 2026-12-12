# AGENTS.md

Eagly — a cross-platform **desktop** (macOS/Windows/Linux) log viewer for Android & iOS
devices. Streams `adb logcat` and `idevicesyslog`, plus screen mirror, file manager,
crash reports, app install, device utilities, and wireless pairing (ADB and iOS). Flutter app; Dart package
name and repo dir are both **`eagly`**, so imports are `package:eagly/...`.

## Commands

This repo pins Flutter via **fvm** (`.fvmrc` → 3.47.7). Always prefix with `fvm`:

```bash
fvm flutter run -d macos        # run (also: windows / linux)
fvm flutter run -d macos -a --record-mode   # product videos: 1920×1080 locked, centred window; stand-in serials/UDIDs (lib/utils/record_mode.dart)
fvm flutter run -d macos -t lib/main_trailer.dart   # trailer mode: stand-in iPhone, emulators only (as "Pixel 7a"), own settings store, no Sentry
fvm flutter test                # all tests
fvm flutter test test/log_controller_test.dart
fvm flutter analyze lib test    # lints (flutter_lints; clean except 1 known deprecation)
fvm dart format .               # format the whole project; CI-style 80-col wrapping
fvm dart format --output=none --set-exit-if-changed .   # what CI gates on
```

Formatting is enforced, not advisory: `.githooks/pre-commit` formats staged Dart
(`dart format`) and Rust (`rustfmt` over stdin, one file at a time — `cargo fmt`
would reformat the whole crate under `rust/`) and re-stages it (a *partially*
staged file is reported instead of rewritten, so the hook can't sweep unstaged
hunks into your commit), and CI fails on any unformatted file.
`scripts/setup.sh` points git at the hooks; in an existing
clone run `git config core.hooksPath .githooks` once. `--no-verify` bypasses it.

**Verifying the scrcpy wire protocol.** `scrcpy-server` is a *versioned binary
protocol*, and guessing at it produces bugs that look like device quirks. The
bundled jar is the spec: unzip it and read the message framing off
`ControlMessageReader` / `Controller`, then confirm end-to-end on a device.

```bash
unzip -o platform-tools/macos/scrcpy-server -d /tmp/srv   # classes.dex
"$ANDROID_HOME"/build-tools/*/dexdump -d /tmp/srv/classes.dex > /tmp/srv/dump.txt
# `read()`'s packed-switch maps message type → parse method; each parse* method
# spells out the field widths (readUnsignedByte / readInt / readLong).
```

This is how the payload caps below were pinned (they are *not* the values older
scrcpy docs quote), and how the keyboard work was checked: drive a real device
from a throwaway `dart run` harness against `ScrcpyClient`, then read the result
back with `adb shell uiautomator dump` rather than trusting that a message
"looks right".

Bundled CLI tools (`adb`, `libimobiledevice`, `scrcpy-server`) live under
`platform-tools/<os>/` and are resolved at runtime by `lib/utils/tools_path.dart`. They
are **not** on PATH — never assume a system `adb`. The whole libimobiledevice suite ships,
not just the tools with a dedicated wrapper: `idevicediagnostics`, `idevicescreenshot`,
`idevicedate`, `idevicename`, `idevicepair`, `idevicesetlocation`, `idevicebackup2`, … —
reach for one before concluding an Android feature has no iOS counterpart.

The **Android SDK is the opposite case**: `emulator` and `avdmanager` are *not* bundled — they
are part of a multi-gigabyte Android Studio install, so Eagly locates an SDK the machine
already has (`lib/utils/android_sdk_path.dart`, overridable in **Settings → Android SDK**).
Environment variables alone are not enough to find it: an app launched from Finder or the Start
menu inherits the login environment, not a shell's, and `ANDROID_HOME`/`ANDROID_SDK_ROOT` are
usually unset even on machines where Android Studio works fine — hence the list of well-known
install roots that `AndroidSdkPath.candidateSdkRoots()` probes, and the manual override.

Dev scripts (`scripts/`):

- `setup.sh` — one-shot first-time onboarding: validates the toolchain, installs platform
  build deps, downloads the bundled tools, and runs `pub get` (`--packaging` also installs
  Fastforge). See `docs/SETUP.md`.
- `download_platform_tools.sh <os…>` — fetches `adb`/`libimobiledevice`; on Linux it also
  invokes `build_linux_ffmpeg.sh`, on Windows it fetches the FFmpeg dev libs.
- `build_linux_ffmpeg.sh` — builds the minimal, glibc-only H.264 FFmpeg bundled for the
  native scrcpy decoder into `.ffmpeg-dev/linux/` (keeps the `.deb` distro-independent).
- `copy_macos_bundled_tools.sh` — stages the bundled tools into the macOS build.
- `tips_media/` — records and encodes the animated WebP clips shown in tip dialogs; the
  clips are hosted on a CDN, not bundled. Recipe in `scripts/tips_media/README.md`.

## Architecture

Strict layered ownership, no DI framework — plain `ChangeNotifier` + `ListenableBuilder`/
`AnimatedBuilder`. `DeviceSessionManager` is created in `HomePage`'s State and passed down
by constructor; `DevicesRepository.instance` is the one singleton.

```
tools (process wrappers)         services/tools/*  — AdbTool, IdeviceSyslogTool, … extend ToolProcessRunner
  └─ device facade               services/device_session_repository.dart — per-device, wraps all tools
iOS backends                     services/ios/* — IosDeviceService, one interface over the bundled
                                 libimobiledevice CLIs and the `idevice` Rust crate (docs/IOS_RUST_MIGRATION.md)
discovery                        services/devices_repository.dart (DevicesRepository) — adb/idevice polling + track-devices
                                 (`adb track-devices` output is length-framed: read it with `TrackDevicesFrameDecoder`,
                                 never line by line; `AdbTool.getDevices` is single-flight, `maxAge` serves a recent list)
app coordinator                  session/device_session_manager.dart — one DeviceSessionController per device, tab order, selection
per-device session               session/device_session_controller.dart — owns the live Device + feature controllers (lazy)
pane layout                      session/workspace_layout.dart — which feature panes are open and how they are arranged (fl_panel tree)
per-feature controllers          session/feature_controller.dart (base) → LogController, MirrorController, CrashReportController, FileManagerController, UtilitiesController, TerminalController
views                            features/<feature>/..._feature_view.dart — extend presentation/components/feature_view.dart (FeatureView)
```

**iOS backends (migration in progress):** every iOS surface is moving from the bundled
libimobiledevice CLIs to the `idevice` Rust crate, called through flutter_rust_bridge. Both
implementations live behind an interface in `services/ios/`; Rust is the default and
`EAGLY_IOS_BACKEND=cli` falls back to libimobiledevice. The interface speaks domain types — only the
`Rust*` implementation may import `lib/src/rust/**`, which is generated and never edited by hand.
**The libimobiledevice CLIs and friends will be removed in a future version**, so new iOS work
goes on the Rust side first; keep the CLI path correct while it ships, but don't extend it.
See **docs/IOS_RUST_MIGRATION.md** before touching either side. New to the iOS device stack
(usbmuxd, lockdownd, RSD, CoreDevice, AFC, Indigo, …)? docs/IOS_GLOSSARY.md explains each term
with its Android equivalent.

**Connectivity flow (important):** `DevicesRepository` produces `Device`s with a
`DeviceConnectionState`. `DeviceSessionManager._sync` pushes updates via
`DeviceSessionController.updateDevice`, which `notifyListeners()`. `FeatureController`
listens and turns connect/disconnect transitions into `onDeviceConnected()` /
`onDeviceDisconnected()` hooks — features never talk to each other directly.

## Domain notes

- **Known issues:** bugs found and left for a later branch are listed in
  docs/KNOWN_ISSUES.md, with causes and suggested fixes. iOS Rust ones are in
  docs/IOS_RUST_MIGRATION.md → *Open issues*. Check both before working in those areas, and
  delete an entry in the commit that fixes it.
- **Log streaming:** `DeviceSessionRepository.startLogStream()` is an `async*` that yields
  `LogEntry`s; the underlying tool's `StreamController` closing ⇒ stream EOF. `LogController`
  buffers into a `LogBuffer` (ring), flushing pending logs on a 300 ms timer.
  `parseLogLines` pauses its source every slice (≤1000 lines or 8 ms) and resumes it from a
  zero-length timer, so a log flood can't hold the UI isolate in one microtask loop
  (FLUTTER-AR). **Read
  docs/LOG_STREAMING.md before touching parsing or flushing** — it lists the guarantees (no
  lost, split or reordered lines) and the tests that enforce them. The rules most easily
  broken: Android uses `adb logcat -v long` (never `threadtime`, which splits multi-line
  messages); parsers implement `LogLineParser`, and a line-based source goes through
  `parseLogLines` while the Rust iOS relay, which sends whole messages, goes through
  `parseLogRecords`; and special entries must flush `LogController`'s queue before they are
  appended. Run `test/device/log_stream_integrity_test.dart` against real devices before
  changing the pipeline.
- **Log list scrolling:** the list is a `SuperSliverList` in a `CustomScrollView` (for
  `layoutKeptAliveChildren`: rows holding part of the text selection are kept alive offscreen
  and must stay laid out, or Flutter's selection throws — FLUTTER-B/4A/A3). Rows are keyed by
  `LogEntry.id` with `findChildIndexCallback`, and `LogViewer.didUpdateWidget` clears the
  selection before a rebuild drops a built row (`BuiltRowRegistry`; FLUTTER-E). It measures
  rows lazily and estimates the rest (`LogRow.estimateHeight`), so `maxScrollExtent` is partly a guess.
  Auto-scroll glides to the tail frame by frame, re-reading `maxScrollExtent` each frame
  and never passing it, then lands with `LogController.listController.jumpToItem` — never
  `animateTo(maxScrollExtent)`, whose fixed target overshot into the blank pane behind the
  list after a burst and bounced back on macOS (`test/log_auto_scroll_test.dart`). The
  overview ruler beside the scrollbar (`LogOverviewRuler`) places its error / warning /
  search-match marks by line index for the same reason, recomputing at most every 250 ms.
- **Repeat collapsing:** the list draws `LogController.displayRows` (`LogDisplayList`,
  `features/logs/services/log_display_list.dart`), where a run of 3+ identical consecutive
  lines (same level, tag, pid and message; never a special entry) is one row with a "×N over
  2.1 s" chip that unfolds it in place. Every index the viewer handles — selection, the
  current search match, the overview ruler, scrolling — is a *row* index; copy, export,
  search, filters and the status bar counts stay on `filteredLogs`. Translate only through
  the display list (`startOf` / `lengthOf` / `rowOf`) and the controller's `*DisplayRow*`
  methods, never with index arithmetic of your own. A selected run selects all of its lines,
  so copy and export write every one; a run whose lines match a search is one stop for
  next/previous (`searchMatchRows`), landing on its row. Runs grow incrementally on append
  and rebuild only when the filtered list is replaced or loses lines. "Collapse repeats" is a
  per-tab toggle seeded from `PreferencesService.collapseRepeats` (Settings → Defaults for
  new tabs).
- **`LogEntry`:** `type == LogEntryType.log` is a real device line; all other types
  (`started`/`paused`/`stopped`/`resumed`/`notice`/`error`/`restarted`) are *special*
  entries rendered inline as dividers and skipped by copy/selection. Build them via
  `LogEntryUtils`; a new type needs a case in every switch on `LogEntryType` (accent and
  icon in `LogRow`, default messages in `LogEntryUtils` and `LogController`).
- **App restart markers (Android):** `AppRestartDetector` (`features/logs/services/`) reads
  ActivityManager's `Start proc <pid>:<process>/…` (and `… has died` / `Killing …` deaths)
  and queues a `restarted` divider — "com.example.notes restarted · pid 4121 → 4188" —
  right before the new pid's first line, only for a process whose earlier pid logged in
  this capture. Filters treat a marker as its process: package, pid, age and framework
  terms apply; level, tag, message and raw terms don't. Markers are left out of exports
  (`entriesForExport`) and derived again on import; they aren't counted in
  `receivedLineCount` or sent on `appendedLogs`. iOS has no reliable launch signal and is
  skipped.
- **Stall recovery (LogController):** the live stream can die silently (logcat EOF) or
  wedge (no EOF, device still listed). Detection = `onDone`/`onError` + an Android-only
  watchdog that actively probes (`service.pingDevice()`). Recovery is **tiered**: gentle
  restart → `adb reconnect` → full-width warning banner with Restart/New-tab. Recovery
  **preserves** captured logs; only a fresh user `startLogcat()` clears them. iOS relies on
  stream EOF (no cheap liveness probe).
- **Device statuses:** Android is connected only when `adb` status == `device` (offline/
  unauthorized ⇒ disconnected). iOS presence in `idevice_id -l` / `list_ios_devices` ⇒ connected;
  that list includes iPhones reached over a Wi-Fi tunnel (`IosDevice.isWireless`, below).
- **Wireless iOS (iOS 27+, Rust only):** the wireless dialog's iPhone pane pairs (the *phone*
  connects to us and we show its setup code); after that `rust/src/ios_wireless.rs` finds the
  phone on the network and holds a remote-pairing tunnel to it, and every iOS call falls back to
  that tunnel when usbmuxd does not know the UDID. Unlike Android a UDID says nothing about the
  transport, so `IosDeviceService.networkDeviceIds` carries it into `IosDevice.isWireless`. Read
  the wireless section of **docs/IOS_RUST_MIGRATION.md** before touching either half.
- **iPhones that reconnect by themselves:** a past USB "Trust" leaves usbmuxd a pairing record,
  and the phone's Wi-Fi switches (Xcode's "Connect via network") let usbmuxd reach it over
  Wi-Fi from then on — nothing of Eagly's is involved. *Stop Wi-Fi connections* and *Forget*
  (device tab menu, device home ⋮) undo that through `IosDeviceTrustService`; see "Cutting a
  device off" in **docs/IOS_RUST_MIGRATION.md**.
- **Windows VC++ runtime:** release builds use `windows-latest` (VS 2026), so `eagly.exe`
  needs `msvcp140.dll` 14.40+; an older System32 copy crashes in `mtx_do_lock`
  (FLUTTER-M2/M7, microsoft/STL#4730). `windows/CMakeLists.txt` ships the `Microsoft.VC*.CRT`
  DLLs next to the exe and defines `_DISABLE_CONSTEXPR_MUTEX_CONSTRUCTOR` for every Windows
  C++ target; the release job checks the installed setup.exe and the .msix with
  `scripts/check_windows_vc_runtime.ps1`. Keep fastforge's targets in `exe,msix` order — the
  msix step deletes the runtime DLLs from `build/`.
- **App updates:** `AppUpdateChip` wraps `updat` — keep `openOnDownload: false`; nothing installs
  until the user confirms Restart — and `AppUpdateService` supplies the release metadata,
  verification and install. The release payload is fetched once and memoised
  (`_releaseCacheTtl`), and read for the platform asset's `size` and optional `digest`
  (`sha256:<hex>`); `verifyDownload` checks both (streaming the hash) on every platform before
  anything quits. A failed check deletes the file, re-runs the chip's check so the pill goes back
  to "Update", and says the download was incomplete — it never quits. A macOS download goes to
  `~/Library/Caches/<bundle id>/updates/` (the user never needs the file); Windows and Linux keep
  `~/Downloads`. On macOS the confirm first runs a pre-flight (`hdiutil verify`, current-bundle
  detection) and then starts `AppUpdateService.macosHelperScript` (a Dart string, so it ships in
  the binary and is testable) detached: it waits for the pid to exit, mounts the DMG read-only,
  validates the new app (bundle id, version, `codesign --verify --deep --strict`, and the Team ID
  when the old app has one), stages a verified copy next to the old bundle on the same volume,
  swaps with two renames behind a rollback, and reopens it. An app running translocated or from
  `/Volumes` cannot be replaced, and a folder this user may not write would need root, so both
  fall back to opening the DMG after quitting — Eagly has no privileged helper (see
  **plan/APP_UPDATES.md**).
  Every failure leaves the old bundle in place and opens the DMG for a manual update; the helper
  logs to `~/Library/Logs/Eagly/updater.log`. The script is exercised for real by
  `test/macos_updater_integration_test.dart` (ad-hoc-signed dummy app in a DMG built with
  `hdiutil`), and `test/app_update_service_test.dart` covers the parsing and verification. See
  **docs/APP_UPDATES.md** for the full design and its known limitations.
- **Sentry breadcrumbs:** on macOS each Dart breadcrumb is synced to sentry-cocoa on the main
  thread, and storms of them hung the app (FLUTTER-M3/M4/M5). `SentryBreadcrumbFilter`
  (`options.beforeBreadcrumb`) collapses identical ones to one per 30 s (`repeated: n`),
  rate-limits each category (`rate_limited: n`), drops console and debug ones, and passes
  untouched the native copies `LoadContextsIntegration` replays through it. Native scope sync
  stays on: native hang and crash reports get the trail and user only through it.
  `AppBreadcrumbs.action`/`navigation` and `ui.*` taps are never collapsed. Add new producers
  through `AppBreadcrumbs`, not `Sentry.addBreadcrumb` directly.
- **iOS on Windows without Apple's software:** usbmuxd ships with Apple Mobile Device
  Support (the Apple Devices app or iTunes), not with Eagly, yet File Explorer shows an
  iPhone without it. While usbmuxd is unreachable, `WindowsAppleUsbProbe`
  (`services/ios/apple_usb_probe.dart`) reads the present USB devices from cfgmgr32 —
  `USB\VID_05AC&PID_12xx\<serial>`, usbmuxd's product-id range — into
  `DevicesRepository.unreachableIosDevices`. The home screen's `IosSupportNotice` then
  names the device, and `HomeScreen` asks to install Apple Devices once per device per run
  (`IosSupportPromptDialog`; "Don't ask again" sets `PreferencesService.skipIosSupportPrompt`).
  The probe only runs while usbmuxd is down, so machines with Apple's software never pay
  for it.
- **Device labels:** anything that *shows* an id goes through `shownId` / `Device.presentId`,
  never raw `id`; tools and copy buttons keep the real `id`. Under `--record-mode`
  (`RecordMode.anonymizeDevices`) `presentId` returns a stable stand-in and `Device.shortNames`
  names devices by brand and model alone — no serial, no owner-given name — in tabs, titles and
  messages; a tab then adds its serial only when another would read the same
  (`DeviceTabStrip.ambiguousLabels`). Outside record mode labels are unchanged.
- **Trailer mode** (`lib/main_trailer.dart`, fakes in `lib/trailer/`): for videos and
  screenshots without real devices or anyone's details. It sets `ServiceOverrides`
  (`services/service_overrides.dart`) to an invented iPhone (logs, crash reports), an adb that
  lists emulators only, and a `SharedPreferences` prefix so everyday recent files and layouts
  stay out. Nothing outside `lib/trailer/` may import it, and only `main_trailer.dart` may set
  `ServiceOverrides`: `test/trailer_isolation_test.dart` enforces both, and the release workflow
  runs `scripts/check_no_trailer_code.sh` on the built app. Fake data must stay invented;
  `test/trailer_fixtures_test.dart` scans it for personal details.
- **Device model names:** iOS `ProductType`s map through `utils/apple_device_mapping.dart`;
  Android `brand`/`ro.product.device`/`ro.product.model` map to a marketing name ("Galaxy
  S23", not `SM-S911B`) through Google Play's supported-devices CSV
  (`utils/android_device_mapping.dart`, cached in the app support dir via write-then-rename,
  refreshed after 30 days; a failed download retries on a timer, not on the next lookup).
  Its parsing runs in `Isolate.run` from *static* helpers — a closure built in an instance
  method captures `this`, whose timer and listeners can't cross isolates. A device's own
  `ro.product.marketname` (`AndroidDevice.marketName`) wins over the list, which is only
  consulted without one. The Android lookup never waits — not on the download, and not on
  reading the cached copy either (a ~5 MB parse): devices first show their raw model, and `AndroidMarketingNames` notifies `DevicesRepository` to re-describe them when
  the list lands. `DevicesRepository.forTesting` has no lookup unless a test passes one.
- **Hidden columns persist across tabs and launches** unless the user opts out
  (`PreferencesService.rememberHiddenColumns`, default on; toggled from the column popup's
  last row and in Settings). The write happens in `LogViewer`'s popup handler, not in
  `LogController` — the controller only holds per-tab state. Opting back in saves the
  current tab's set; opting out leaves the stored default alone.
- **Log filter row:** `LogFilterArea` puts the filter on the left and the always-visible
  search (`LogSearchField`: highlight and step through matches, hides nothing) on the right,
  so neither is buried; the toolbar has no search button and there is no floating search
  box. ⌘F focuses search through `LogController.searchFocusNode`; ⌘L focuses the filter
  field (`LogController.activateFilterInput`). There is one filter bar — the inline
  `key:value` bar and its mode toggle / Settings choice are gone; don't bring back a second
  one.
- **Log filter bar:** it edits one `LogFilters` (per-field `FilterTerm` lists — each
  term has a match mode and negation, all ANDed — plus level and age). `LogFilterBar` /
  `LogFilterController` hold one `FilterCondition` pill per term — typed bare words
  are *any-field* terms and become "Any field" pills, never message pills. A pill with a
  blank value is a draft and contributes no term. The pills live inside one type-to-filter
  field serving both audiences: focusing it opens a "Filter by…" menu (pick a field, get a
  draft pill and its editor), and typed syntax (`tag:Auth`, `-message~:^x`, `level:e`)
  becomes pills on Space / ↵ through `applyTyped` (`LogFilters.parse`). Its popovers are
  `AnchoredPopover`s, which
  don't nest (a click in a second one counts as outside the first), so choices inside a card
  — the operator list — open inline rather than as a menu. `AnchoredPopover` positions its
  card with `OverlayPortal.overlayChildLayoutBuilder`; don't reach for
  `CompositedTransformFollower` for overlays — a `Tooltip` (or anything else on the layout
  builder) inside a follower asserts and paints Flutter's red error box. Text fields in a
  card or its anchor pass `AnchoredPopover.textContextMenuBuilder`, or Paste in their
  right-click menu closes the card.
- **Framework filters:** chips right beside the filter field (`LogFrameworkChips`; in the
  wide row between the filter and search, in the stacked layout on the filter's own line and
  compact when narrow; capped at a third of the width in both, scrolling sideways past it by
  trackpad, mouse drag or plain mouse wheel; with more than two chips
  (`LogFrameworkChips.labelledUpTo`) every chip shows its logo only, the labels sliding out
  and back in rather than snapping) isolate or hide a framework's lines: a click
  toggles *show only*, the right-click menu hides or clears. Each chip draws its framework's
  official logo (SVGs in `assets/logos/frameworks/`, sources and attribution in its README,
  path from `LogFramework.logoAsset`): Simple Icons glyphs tinted with the accent, and
  Defold's own full-colour logo drawn untinted (`logoHasOwnColours`). Solar2D and Kivy have
  no usable official SVG, so their `logoAsset` is null and the chip draws a glyph of its own
  per framework (`FrameworkLogo.fallbackIcon`); a hidden chip keeps the logo, dimmed and
  struck through.
  Recognised: Flutter, React Native, Unity, Unreal Engine, Godot, .NET (MAUI/Xamarin),
  Capacitor, Cordova, Cocos, GameMaker, Defold, Solar2D, Kivy (tag `python`; NativeScript is
  left out: its `JS` tag is too generic). They are `LogFilters.frameworks` /
  `excludedFrameworks`, ANDed with everything else, typed as `framework:flutter` /
  `-framework:react-native` (tokens and aliases in `LogFramework.fromToken`);
  `LogFilterController._buildState` must carry them or a pill edit drops them. Which lines
  count is a heuristic on the tag in `LogFramework.matches` (`data/models/log_framework.dart`,
  plain string compares only). On iOS the tag is the image, so `Runner(Flutter)` is
  `Flutter`, and only frameworks shipped as dynamic images are seen: Unreal, Godot, .NET,
  Cocos, GameMaker, Defold, Solar2D and Kivy link statically and are never recognised there,
  and React Native mostly
  isn't either (React links statically by default and `RCTLog` writes to an os_log subsystem
  the relay doesn't carry). A chip only shows once `LogController` has seen that framework's
  lines (detection runs on each flush and on a replaced buffer, and resets on clear and on a
  fresh capture) or while its filter is set; it stays after the app stops logging, so it
  never vanishes under the cursor. Accents are one map, `EaglyTheme.frameworkAccentColors`,
  read through `frameworkColor`; `test/framework_accent_test.dart` holds each to 4.5:1.
- **Multiple log tabs** per device via `LogSessionManager` (first live tab is permanent;
  extra live + imported tabs allowed).
- **Screen captures:** screenshots and `screenrecord` videos taken from the mirror pane
  go straight to a capture folder — `CaptureStorage` (`features/mirror/services/`), default
  `<Pictures>/Eagly`, overridable in Settings — under a timestamped, de-duplicated name.
  No save dialog unless `PreferencesService.captureAskEveryTime` is on. The confirmation
  uses `showSavedFileSnackBar`, whose Open / Show-in-folder actions go through
  `utils/file_reveal.dart` (`open -R` / `explorer /select,` / `xdg-open` on the parent).
  While a recording runs, `RecordingGlow` rims the picture through `ScrcpyView.overlay`:
  a faint outline and a glow outside the picture that beats, pointer-transparent, held
  still at the time limit or with reduced motion. Stopping shows a "Saving recording…"
  snack bar with an indeterminate bar that stays until the saved (or failed) one replaces
  it — neither save path reports progress.
- **Mirror input (Android):** touches, keys and clipboard all ride the scrcpy *control*
  socket (`ScrcpyControl`, opened only when `ScrcpyVideoOptions.control`). Keyboard
  forwarding is **focus-gated**: `MirrorController.keyboardFocusNode` is handed to
  `ScrcpyView`, clicking the surface takes focus, and only then do key events go to
  the device — that focus is also what stops the host beeping at "unhandled" keys,
  since a forwarded key is reported as `KeyEventResult.handled`.
  `ScrcpyKeyboardTranslator` decides *how* each key travels: a printable character
  goes as **INJECT_TEXT** (the desktop keymap already resolved the layout, so a
  non-QWERTY host types what its keys say), everything else as an **INJECT_KEYCODE**
  down/up pair carrying an Android `META_*` bitmask. It remembers what it pressed so
  a key-up is only sent for a key-down it actually sent, and `releaseAll()` unsticks
  held keys when focus is lost. On macOS ⌘ stands in for the device's Ctrl, but only
  for `{A, C, V, X, Z}` — every other ⌘ chord is returned as *unhandled* so ⌘Q/⌘W
  still belong to the app. ⌘/Ctrl+V pushes the *desktop* clipboard with
  `SET_CLIPBOARD(paste: true)` rather than injecting a keycode; the device would
  otherwise paste its own clipboard. Server-side payload caps are real and differ
  (clipboard 262130 bytes, inject-text 300 — longer text is chunked on UTF-8
  boundaries). Device→desktop clipboard mirroring stays on by default, minus the
  echo of our own push.
- **iPhone mirror:** **read docs/IOS_SCREEN_MIRROR.md before touching it.** `MirrorController`
  hands an iPhone to an `IosMirrorSession` (`features/mirror/ios/`). The picture is QuickTime's
  capture route on macOS (`macos/Runner/IosScreenCapturePlugin.swift`, camera permission) or
  CoreDevice screenshots elsewhere. Input goes through the CoreDevice HID services in Xcode's
  developer disk image (`rust/src/api/ios_mirror.rs`). The rules most easily broken:
  - **Picture first, then input.** Starting the QuickTime route re-enumerates the phone on USB,
    which cuts every usbmux connection once. An input tunnel opened before the first frame dies.
  - **Touch takes the panel's portrait frame**, in fractions. A landscape picture is mapped back
    through SpringBoard's interface orientation (`toPanel`).
  - **A still finger has to wobble.** The input worker re-sends a held touch with a ±1-pixel
    wobble every 16 ms. Without it, a drag that stops and then lets go flings the page.
  - **Send calls stay synchronous** (`#[frb(sync)]`), so touches reach the worker in order.
  - **Pinch is two fingers in one frame** (`send_ios_touches`): an Option-drag or a trackpad
    pinch in `ScrcpyView`, which only calls `onMultiTouch` where the iPhone surface passes it.
    A frame names every finger still down and lifts each one once.
  - **A session is handed out 300 ms after it connects.** The phone creates its virtual
    touchscreen per session and drops or bunches up events sent before it opens.
  - **iOS 27 drops HID events unless a `displayservice` stream is open**, so `start_ios_input`
    opens one and drains it. iOS 26.6 takes them without.
  - Spawned futures that connect an RSD service go through the `connect!` macro. A generic helper
    fails to compile ("implementation of `RsdService` is not general enough"). The macro and the
    `Tunnel` live in `rust/src/tunnel.rs`, shared with app control (`api/ios_app_control.rs`).
- **App install & drag-and-drop:** `DeviceSessionController.handleDroppedPaths()` routes
  dropped paths — installable bundles (`.apk` on Android / `.ipa` on iOS, classified by
  `AppInstallService.inferSupportedPlatform`) go to `installAppFromPath()`; everything else
  is copied onto the device via `FileManagerController.copyExternalFiles()`. Installs run
  one-at-a-time behind a per-device guard. While one runs, the rail's Install button spins
  and `InstallProgressBanner` floats over the panes (app, device, elapsed time). The tools
  report no percentage, so progress is indeterminate; `installStartedAt` lives on the
  controller so the elapsed time survives switching tabs.
  - **Dropping onto the Files pane** copies into the folder it shows instead, and an
    installable for this device first asks *Install* or *Copy*; other-platform installables
    are copied there rather than rejected. The pane is a `DropZone`
    (`presentation/components/drop_zone.dart`), **not** a second `DropTarget`: desktop_drop
    broadcasts each event to every mounted target containing the pointer, so nested targets
    would both act on one drop. `DeviceScreen`'s single target hit-tests for the zone under
    the pointer (`DropZone.at`, via `MetaData`) and hands it the drop — which is also why
    the screen-wide `DropOverlay` sits in an `IgnorePointer`.
  - **Android failure text:** `describeAdbInstallFailure` (`services/tools/adb_install_failure.dart`)
    reduces adb's output to the package manager's `INSTALL_FAILED_*` code, explained with a
    fix for the common ones (downgrade, signature mismatch, minSdk, storage…) and passed
    through as `CODE: first line` otherwise. That sentence is what the snackbar shows; the raw
    output still goes to the log. Add a case there when a new code shows up as unreadable.
  - **Conflicting installed copy:** a signature mismatch or a downgrade is not a snackbar.
    `adbInstallConflict` spots it, the package comes from adb's detail or the APK's manifest
    (`ApkIconExtractor.readPackageName`), and it rides `AppInstallResult.conflict` to
    `presentAppInstallResult` (`presentation/components/install_conflict_dialog.dart`), which
    warns that the app's data goes and offers *Uninstall and install*
    (`forceInstallAppFromPath`). Every install entry point reports through it; drops collect
    these in `DropHandlingResult.conflicts` and ask once each, after the summary.
- **Apps pane names:** Android's package manager reports no app names, so the label is
  read out of the same pulled APK as the icon (`ApkIconExtractor.extractDetails`, default
  locale first) and cached across sessions by `AppIconCache` (`app_labels.json`). A label
  that arrives mid-session renames the tile *without* re-sorting (tiles must not jump under
  the cursor); the next refresh sorts by the new names. The Logs filter bar's package
  suggestions (Android only) draw the same cached icons through `PackageIcon`
  (`presentation/components/package_icon.dart`), which only ever *reads* the cache: a
  fetch pulls the whole APK over the adb connection logcat is streaming on, so a log view
  must never trigger one. iOS icons come from SpringBoard (`fetch_ios_app_icon`, a plain
  lockdown service: no tunnel or disk image) through the same lazy queue and cache, with
  no label, since the installer reports names; the CLI backend has no icon call, so its
  tiles keep their initials. iOS log lines carry the executable's name, not the bundle id,
  so *View Logs* filters by `AppInfo.logProcessName` (`CFBundleExecutable` on iOS; the
  CLI backend doesn't read it and falls back to the bundle id, which matches nothing).
  The *System apps* toggle works on iOS too (Rust backend): installation_proxy's `Any`
  lists ~250 system apps, but most are UI services tagged `hidden` in `SBAppTags`; only
  the ~50 with a home-screen icon are kept. *Open* and *Force Stop* work on an iPhone through
  CoreDevice's app service (`api/ios_app_control.rs`), so like the mirror's input they need
  Developer Mode and Xcode's developer disk image; `AppsController` asks on every refresh
  (`canControlApps`) and offers them only while the phone says yes. Force Stop kills every
  process running out of the app's bundle, extensions included, found through
  installation_proxy's `Path`: the app service's own `listapps` is refused on iOS 27 by
  idevice 0.1.65. *Clear Data* works on an iPhone only for a debug build (`AppInfo.isDebuggable`,
  signed `get-task-allow`): house_arrest opens no other app's container, so the menu item is
  disabled with a reason for the rest. It stops the app if it can, then empties `Documents`,
  `Library` and `tmp`, keeping the folders iOS makes at install; keychain items survive.
  *App Info* stays Android only. Grid/list mode and icon size are
  global preferences, and the controller — not the view — owns the search text, so a
  reopened pane re-seeds its field from it.
- **Utilities feature:** a declarative catalog (`features/utilities/data/utility_catalog.dart`)
  of curated `adb` / `adb shell` commands with a libimobiledevice equivalent where one
  exists. Each `UtilityCommand` owns its label, params, confirmation text and a
  **per-platform builder** returning a `UtilityInvocation` (tool + args) or `null` when
  that platform has no equivalent — that null is the *only* platform switch in the
  feature, so `UtilitiesController` and the view never mention a command or a platform.
  Invocations run through `DeviceSessionRepository.runUtility()`, which prepends the
  tool's device selector (`adb -s` / `idevice* -u`) and runs it via
  `ToolProcessRunner.runTextWithTimeout` (killable, unlike `Process.run`). Adding a
  command = one entry in the catalog. `adb shell` scripts are sent as a single argument
  and evaluated by the *device's* `sh` (no host shell); quote user input with
  `shellQuote()`. Running one from outside the pane (command palette, Apps
  menu) never opens the pane: `runUtilityCommand(showResultInDialog: true)` puts
  the output — and any failure — in a result dialog instead
  (`components/utility_result_dialog.dart`). Two optional fields make a command *app-targeted*:
  `packageParamKey` names the param that takes a package name, which is what
  puts the command on the Apps pane's right-click menu (pre-filled with the
  clicked app — see `features/apps/components/app_utility_menu.dart`), and
  `systemAppSafe` opts it in for preinstalled packages. It defaults to false,
  so a new app command is refused on system apps until it says otherwise;
  only read-only ones opt in. Params whose useful values are known but not
  exhaustive (permissions, `dumpsys` services, screen sizes) use
  `UtilityParam.suggestion` with a list from
  `features/utilities/data/utility_suggestions.dart` — rendered as a `ComboField`
  (`presentation/components/combo_field.dart`): a searchable, keyboard-driven
  dropdown over a text field, never a whitelist.
- **Terminal feature:** free-form `adb` / libimobiledevice command entry, multi-tab like
  Logs (`TerminalSessionManager`; first tab permanent). Each `TerminalController` owns a
  scrollback, a history and a *target device*, and the point of the feature is that the
  device selector is implicit: `features/terminal/data/terminal_tools.dart` holds the table
  of dispatchable CLIs (executable, `deviceFlag`, the flags that already select a device,
  and the host-side subcommands that take none), and `TerminalTool.argumentsFor()` prepends
  `-s <serial>` / `-u <udid>` unless the line already targets something. A line naming no
  known tool becomes `adb shell <line>` on Android (one argument, evaluated by the
  *device's* `sh`); iOS has no shell so the user is pointed at `tools`. `@<device> <cmd>`
  aims one line elsewhere, `use <device>` pins the whole tab. Built-ins (`help`, `clear`,
  `devices`, `use`, `tools`, `history`) never start a process. Processes run through
  `DeviceSessionRepository.startTerminalProcess()`, which owns startup/merging/teardown
  only — no timeout (`adb logcat` may stream forever), stdin is writable, and cancellation
  is the caller's job. Adding a dispatchable binary = one entry in `terminalTools`.
  Find (⌘F, the toolbar's search button) is per tab (`TerminalController.find`, a
  `TerminalFind`) and draws the shared `FindBar` that `CodeView` uses too. It is not a
  `CodeView`: that re-sets and re-highlights its whole text on every change and has no
  per-line colours. Matches are collected again on each flush, and the current one is held
  by its line, so streaming output doesn't move it; the scrollback is a `SuperSliverList` in a
  `CustomScrollView` so a match's line can be scrolled to by index, with the same selection
  safeguards as the log list (`layoutKeptAliveChildren`, rows keyed by line number,
  `BuiltRowRegistry`).
- **Wireless pairing:** one dialog (`features/wireless_connection/`) with two panes — **Pair a
  device** (QR card pinned on top, discovered devices scrolling under it) and **Manual
  entry**. The whole pane is driven by *one* background mDNS scan
  (`WirelessConnectionController._runScanLoop`) that both refreshes the nearby list and
  watches for the QR code being scanned; there is no separate "discover" action.
  - **How QR pairing actually works:** the payload `WIFI:T:ADB;S:<name>;P:<password>;;` is
    generated *by us* — a random service name and password, no device involved. After the
    device scans it, it starts advertising an mDNS **pairing** service whose name equals
    the name we embedded; the scan loop matches on that name and calls
    `adb pair <host:port> <password>`. So generating a code is pure local computation and
    must never be gated on discovery — that was the original bug.
  - **Gotcha — the retry loop:** `DevicesRepository.discoverMdnsServices()` defaults to
    `retry: true`, polling up to `_mdnsRetryCountMax × _mdnsRetryInterval` (20 × 500 ms ≈
    10 s) until something appears. Right for a one-shot; fatal inside a poll loop. The scan
    loop passes `retry: false` and paces itself with
    `WirelessConnectionController.scanInterval`.
  - **Gotcha — `isWirelessBusy` must stay narrow:** it means *pairing, connecting or
    restarting adb* only.
    Folding the passive scan back into it re-creates the original starvation (a discovery
    in flight refusing QR generation for ~10 s). The scan loop instead *skips a pass* while
    busy, so two adb invocations never contend.
  - The QR code has no server-side expiry (it is our own random string), so there is no
    scan timeout — only leaving the pane or an adb failure stops the loop. It *is*
    single-use: after a pair attempt consumes it, `regenerateQrCode()` publishes a new one
    unless the flow reached a connected device.
  - `_scanGeneration` invalidates in-flight loops: `stopScanning()`/`dispose()` bump it so a
    loop parked in `Future.delayed(scanInterval)` returns instead of resuming. The dialog
    **must** dispose the controller (it did not before) or the loop outlives it.
  - The loop notifies listeners only when the service list actually changed — at ~1 Hz an
    unconditional `notifyListeners()` rebuilds the dialog (and its text fields) constantly.
  - Pairing yields a *pairing* port; connecting needs the separate *connect* port, resolved
    from the same mDNS snapshot (`_resolveWirelessConnectAddresses`). Pair auto-continues
    into connect when a connect endpoint is known, which is why `WirelessPairResult`
    distinguishes `paired` from `autoConnected`.
  - Device-side realities worth telling the user (the `HintNote`s do): the device's pairing
    screen must stay open or it stops advertising, and client-isolating networks (guest or
    public Wi-Fi) block mDNS entirely — Manual entry is the escape hatch. Some phones
    (seen on a Samsung SM-E236B) never advertise `_adb-tls-*` at all, even on a healthy
    network, and the connect port changes every time Wireless debugging is turned on.
  - **Failures are explained, not echoed** (`data/wireless_adb_failure.dart`): a failed pair
    or connect runs adb's output through `diagnoseWirelessAdbFailure`, and the banner shows
    the explanation, the raw adb line, and "Restart adb and retry" / "Open Local Network
    settings" where they apply. For ambiguous errors ("No route to host", time-outs, adb
    pair's "Unable to start pairing client") Eagly first opens a TCP socket to the address
    itself (`probeWirelessAddress`): if *Eagly* gets through where adb did not, the adb
    server is the problem.
  - **Gotcha — macOS Local Network permission belongs to whoever started the adb
    server.** A server another tool launched (and macOS doesn't allow on the local network)
    keeps working over USB but fails every Wi-Fi connect with "No route to host" — for days,
    since the server outlives the app that started it. `AdbTool.restartServer()` kills it
    and starts one from Eagly, which inherits Eagly's permission
    (`NSLocalNetworkUsageDescription` in `macos/Runner/Info.plist`). It drops every adb
    connection, so the dialog confirms first.
- **Emulator manager:** `EmulatorManagerController` (feature `emulator_manager/`) lists the
  located SDK's AVDs, launches them, stops them over the adb console, and can create or delete
  one. The dialog is reachable from four places (header action, header context menu, landing
  card, command palette) and **must** dispose the controller.
  - **Two-tier refresh:** `refresh()` re-reads the SDK — `emulator -list-avds` plus one
    `config.ini` per AVD — and runs only on open, on Refresh, and after a mutation. The ~2 s
    poll (`pollInterval`) re-reads *runtime* state only: the devices `DevicesRepository` already
    tracks, plus one `adb emu avd name` per unresolved emulator serial (cached in
    `_serialAvdNames`, pruned when a serial disappears). Folding the SDK read into the poll
    would re-stat every AVD twice a second.
  - **Gotcha — `starting` is our own record, not something adb reports:**
    `DevicesRepository._mergeDevices` downgrades any Android device whose `status != 'device'`
    to `disconnected`, so a mid-boot emulator is indistinguishable from a stopped one. The
    `starting` state therefore comes from `_pendingLaunches` (name → launch time, expiring at
    `launchTimeout`), which is why an emulator someone started in Android Studio stays
    `stopped` here until it finishes booting.
  - **Gotcha — `isBusy` must stay narrow:** it means a launch or stop *command* is in flight —
    never the poll, never the boot. Same starvation lesson as `isWirelessBusy`: a three-minute
    boot must not disable the whole dialog.
  - Launching uses `ProcessStartMode.detached` (the emulator has to outlive Eagly), which costs
    the exit code and stdio — so a name is validated *before* the spawn
    (`AvdManagerTool.describeInvalidName`) and the boot is observed through `adb devices`.
    Detached children are deliberately excluded from `ToolProcessRunner._liveProcesses`.
  - `_pollGeneration` invalidates in-flight loops the way `_scanGeneration` does, and a tick
    notifies only when the runtime state actually changed. Both the tick and the
    `onEmulatorReady` callback are wrapped in try/catch: an exception escaping the `while`
    would leave `_polling` true and the loop permanently unrestartable.
  - AVD metadata is read straight off the INI files (`~/.android/avd/<name>.ini` points at
    `<name>.avd/config.ini`; `AvdMetadataReader`) rather than from `avdmanager list avd` — no
    JVM to start, and it is what each tile's API / device / ABI line is built from.
  - **Gotcha — `avdmanager` realities:** `create avd` asks on stdin whether to build a custom
    hardware profile, so it hangs forever on a pipe that never closes —
    `runTextWithTimeout(…, closeStdin: true)` makes it take its own default instead. It reports
    problems on an `Error:` line and prints a literal `null` line (`describeFailure` handles
    both), accepts only `[A-Za-z0-9._-]` in a name, and spends ~1.5 s just starting the JVM
    (hence the 90 s timeout). A system image's tag must match the device profile's tag —
    untagged profiles are phones/tablets, and an unknown image tag is treated as handheld.
  - Creating is gated on `canManageAvds` (the SDK must actually ship `avdmanager`), deleting is
    refused while the AVD is running, and both finish with `refresh(clearFeedback: false)` so
    the failure message survives the reload that follows it.
  - **Start with host DNS** (tile menu, stopped only) cold-boots with `-dns-server` set to the
    host's current resolvers (`HostDnsReader`: `scutil --dns` / `/etc/resolv.conf` /
    `Get-DnsClientServerAddress` on connected interfaces, IPv4 only, read at launch so a Wi-Fi/VPN switch is picked up).
    It is the fix for an emulator that is online but resolves nothing behind a VPN or local
    resolver. Boot-time only: modern images ignore `setprop net.dns1`, so a running emulator must
    be stopped first. Loopback servers work because the emulator forwards lookups via the host.
    Split DNS is not carried over: domain-scoped `scutil` resolvers are left out, since the
    guest treats its servers as interchangeable.
  - Not covered, deliberately: iOS simulators (`xcrun simctl`), system-image downloads
    (`sdkmanager`, licence prompts, multi-GB fetches) and hardware-profile editing.
- **Device workspace (pane layout):** the open feature panes are an fl_panel docking tree
  owned by `WorkspaceLayout` (`session.workspaceLayout`) — split, stacked or grouped into
  tabs by dragging a pane's header, resized by the dividers. **Read docs/WORKSPACE_LAYOUT.md
  before touching it.** The rules most easily broken: the tree *is* the open/closed state
  (`isLogsOpen` asks it; there are no per-pane flags), and `WorkspaceLayout` notifies only
  when the set of open panes changes — divider drags and tab switches go to
  `layout.panels`, which only the view listens to; pane content is never reparented, so it
  needs no `GlobalKey` to survive a move; and where a pane reopens comes from
  `WorkspaceLayoutMemory` (one remembered tree for every device, persisted as
  `PreferencesService.workspaceLayout`). Which panes a device *opens with* is separate: the
  user's saved layout (View → Save Layout, or the header's "Save layout" text button, hidden
  while the open panes already match it;
  `WorkspaceLayoutMemory.saved`, `PreferencesService.savedWorkspaceLayout`), applied on a
  session's first `activate()` and cut down to the panes `DeviceSessionController.supportsPane`
  allows — Crash Reports is iOS-only, Mirror needs a host that can mirror the platform. Adding a
  pane is a `WorkspacePane` value plus a case in `_Workspace` (`device_screen_content.dart`) and
  in `supportsPane` — the doc has the checklist.
- **Imported logs workspace:** opening a log file with no device hosts it in a single
  synthetic `DeviceSessionController` (`isImportedWorkspace`, id `__imported-logs__`); each
  file becomes a sub-tab. It appears as a tab but is excluded from the landing-screen
  device list.
- **Network inspector (#72):** **read docs/NETWORK_INSPECTOR.md before any network-capture
  work.** It covers Eagly as the desktop viewer for
  [Inspektor](https://github.com/ShreyashKore/inspektor), the device↔desktop protocol, and the
  phases that have landed. Phases 3–5, risks, spikes and research notes on deferred routes are
  in plan/NETWORK_INSPECTOR.md; dropped routes are in plan/NETWORK_INSPECTOR_DROPPED_ROUTES.md.
  When a phase lands, move it from the plan into the docs file.
  - **Phase 1 is in `features/network/`:** the pane, the model and store, HAR open/export, and
    the Inspektor protocol client (`InspektorSource`).
  - **Phase 2 on Android:** while the pane is open, `InspektorWatcher` finds apps through
    `DeviceSessionRepository.findInspektorEndpoints`, which runs one `adb shell grep` over
    `/proc/net/unix`. It tunnels to each with `adb forward` and attaches it under its store's key
    (`inspektor:<app>:<store>`), so a restarted app continues its list instead of repeating it.
  - **Phase 2 on iOS:** the same watcher, with `IosNetworkService` (Rust only,
    `rust/src/api/ios_network.rs`) probing ports 38470–38477 over usbmux and forwarding to the
    open ones. A port with a tunnel isn't probed again: each probe is a connection the app sees.
    A connection that ends is dropped, so the next poll reconnects; on iOS a restarted app usually
    takes the same port.
  - **Authentication (protocol 2):**
    - On Android, the app checks the peer's uid itself, and `hello` says `"auth": "none"`.
    - On iOS, `hello` says `"auth": "token"`. The token appears only in the app's device-log line
      `listening on 127.0.0.1:<port>, token <hex>`.
    - So the watcher asks `DeviceSessionRepository.listenForInspektorToken` for an
      `InspektorTokenListener` before it opens the tunnel. That is a syslog stream of its own,
      outside the log tabs. iOS relays only live lines, and the app repeats its line as it
      accepts the connection.
    - `InspektorSource` sends `auth` before `subscribe`, and the listener stops once the source
      is ready.
  - **Device tests:** `EAGLY_TEST_ANDROID_SERIAL=<serial> fvm flutter test
    test/device/network_inspektor_device_test.dart`, with Inspektor's sample app (dev flavour)
    running; `EAGLY_TEST_IOS_UDID=<udid> EAGLY_TEST_INSPEKTOR_BUNDLE=<bundle id>` for
    `network_inspektor_ios_device_test.dart`, after `cargo build --release` in `rust/`.
  - **Sources implement `NetworkSource`.** The controller files each one's transactions under
    its own key, because ids are only unique within a source.
  - **The pane is laid out like DevTools' Network panel.** It has a filter bar, a timeline
    overview, a sortable table and detail tabs; docs/NETWORK_INSPECTOR.md §3.7 maps them.
    - The filter is one `NetworkFilter` on the controller. The table reads
      `visibleEntries` and the overview reads `timelineEntries`.
    - The query syntax lives in `data/network_filter.dart`. Its suggestions and syntax help are
      built from `networkFilterKeys`, so add a key there.
    - Row menus narrow the list by adding a query term, never hidden state.
    - Bodies render in `CodeView` (see the convention below), which highlights and folds in
      an isolate. Widget tests therefore assert on `CodeEditor.controller.text`.
    - Opening an exchange must not remount the list, or it loses its scroll position and any
      open menu.
  - **The empty pane is a set-up guide** (`components/network_empty_guide.dart`), written for
    testers as much as developers. It links to the user guide, docs/NETWORK_PANE.md, and to
    anchors in Inspektor's README (`NetworkGuideLinks`). When Inspektor's set-up or a README
    heading changes, update the guide's snippets, its links and docs/NETWORK_PANE.md together.
  - **Decode frames with `const InspektorFrameDecoder().bind(stream)`, never
    `socket.transform(…)`.** A `Socket` is a `Stream<Uint8List>`, and `transform` fails the
    runtime type check.
- **MCP server:** **read docs/MCP_SERVER.md §0 before any MCP or agent integration work.**
  `features/mcp/` serves read-only tools to coding agents over Streamable HTTP on
  `127.0.0.1:9311/mcp`; it is off until turned on in Settings. The protocol is hand-written and
  dual-era (2026-07-28 per-request `_meta`, or a legacy `initialize`), so check both eras when you
  change it. Tools go through the session's controllers and never through `AdbTool` or
  `services/ios/*`, so an agent sees what the user sees. They must not change the user's layout,
  selection or filters (they call `NetworkController.holdWatching()` instead of opening the
  pane). Unlike the Inspektor socket, the server refuses anything a web page can send: it checks
  Host and Origin and requires a JSON content type, and a bearer token can be required too.
  Phase 2 (actions), the rest of the work list and the open questions are in plan/MCP_SERVER.md.

- **Layout inspector:** **read docs/LAYOUT_INSPECTOR.md §0 before touching it.** The Layout pane
  (`features/layout_inspector/`, Android only) captures the screen as an accessibility tree with a
  screenshot, joins in the real View classes from `dumpsys activity top`, and recaptures live.
  Captures go through an on-device helper (`inspector_helper/`, a dex run with `app_process` like
  scrcpy's server, committed as `assets/inspector/eagly-inspector.jar`; after changing the Java,
  rebuild with `scripts/build_inspector_helper.sh` and commit the source and the jar together, or
  the app ships a stale helper) and fall back to `uiautomator dump`. The rule most easily
  broken: **Android allows one UI Automation connection at a time**, so the helper locks out UI
  tests, Appium, Maestro and `uiautomator` while it runs. It is kept only while Live is on and
  for `LayoutInspectorController.helperLinger` after a capture, and released when the pane closes.
  Work paused after phase 2; open points and what to check first are in §8 of
  plan/LAYOUT_INSPECTOR.md, with the Flutter and iOS plans.

## Conventions

- **Agent skills live in `.agents/skills/<name>/SKILL.md`** — that directory is
  the source of truth, and `.claude/skills` is a symlink to it so Claude Code
  reads the same files with nothing to sync. Wire a new agent up with another
  symlink (`ln -s ../.agents/skills .<agent>/skills`); never copy the files.
  See `.agents/skills/README.md`.
- **This file is the only copy of the project instructions.** `CLAUDE.md` is a
  nine-line pointer to it — write changes here, and never copy content back
  there. The two were byte-copies once and drifted 35 lines apart before anyone
  noticed.
- **`docs/` describes what is built; `plan/` holds plans, explorations and future work**
  (see `plan/README.md`). A doc for something partly built is split: the built part in
  `docs/`, the rest in a `plan/` file of the same name. When planned work lands, move its part
  into `docs/` and trim or delete the plan file. Keep the section numbers that code comments
  cite (`docs/NETWORK_INSPECTOR.md §4.3` and the like).
- Match surrounding style: terse doc comments on public/non-obvious members, `// ──` section
  dividers, private helpers prefixed `_`, `unawaited(...)` for fire-and-forget futures.
- Theme tokens come from the `EaglyTheme` extension: `context.eaglyTheme.<token>` (status
  colors, `warningColor`, `inlineNotice*`). Don't hardcode colors.
- **One accent, from the logo.** `colorScheme.primary` is the beak's amber (`AppTheme.beakAmber`
  in dark, the darker `beakAmberDeep` in light) on near-black ink surfaces in the dark theme.
  Use it for what is active or chosen — primary buttons, selection, toggles, the live dot — not
  as decoration; debug log lines have their own blue for that reason. Warnings and the paused
  state are orange so they never read as the accent (`test/accent_colors_test.dart`).
- **Text emphasis has three tiers**, so a row reads in order of importance: primary
  (`onSurface`, the default) for names and values, `eaglyTheme.secondaryTextColor` for
  supporting text (descriptions, a package under an app name), `tertiaryTextColor` for
  metadata (versions, dates, counts, legends, echoed command lines). Both are alpha over
  `onSurface`, and `test/text_emphasis_test.dart` keeps them apart and above WCAG AA. Prefer
  them to `colorScheme.onSurfaceVariant`: in the light theme that is `#262626` against
  `#181818` text — no visible step. Views are being moved over one at a time (Apps, Utilities,
  Device home's Quick access, Logs, Files, Terminal, Emulators, Wireless pairing, Settings so far).
  `ListTile` subtitles default to `onSurfaceVariant` too; Settings overrides them with a
  `ListTileTheme.merge`. Keep color for meaning (destructive, status), not for every row's
  icon — a log row carries its level color on the badge (a 12% tint behind the letter,
  `EaglyTheme.logBadgeFill`; `test/log_level_badge_test.dart` holds each letter to AA) and the
  message only; package/tag are secondary, timestamp and PID/TID tertiary (`LogRow._cellStyle`).
  The timestamp cell draws only the time of day (`LogTimestampParts`, `utils/log_timestamp.dart`)
  and the header names the top visible row's date; the date stays in the cell's text at zero
  size, like the cell separators, so a selection still copies the timestamp whole. Copy, export,
  search and filters read `LogEntry.timestamp` and never see the split.
- Icon-only buttons are `AppIconButton` (`presentation/components/app_icon_button.dart`),
  never Material's `IconButton` — `test/app_icon_button_test.dart` fails on one in `lib/`.
  Icons follow the app zoom, and `IconButton`'s theme-clamped box pushed a zoomed glyph
  right and down; `AppIconButton` scales its box with the zoom and centres the icon, and
  has the tooltip, focus ring, Enter/Space activation, `busy` and `isActive` built in.
- **Pane chrome is one design, not one per pane.** Every feature pane is a `FeaturePane`
  (`presentation/components/feature_view.dart`): a `FeatureViewHeader`, an optional
  `FeatureSubBar` under it, the body, an optional `FeatureStatusBar`. Don't draw a header
  of your own — `test/pane_chrome_test.dart` fails on a `*_feature_view.dart` without a
  `FeaturePane`, and on `PaneGrip` / `PaneDragArea` / `WorkspacePaneScope.showsOwn*` used
  anywhere in `lib/features/` outside `home_screen/`. The header's slots run
  `grip · leading · title (or tabs) · primary | actions · ⋯ · trailing · ×`, and what goes
  where is the rule that keeps panes alike:
  - `leading` — navigation only (back, up), before the title.
  - `title` — the pane's name, or the item drilled into (with a back button in `leading`,
    as Crash reports and Network do). Logs and Terminal pass their session tabs as `tabs`,
    which take the title's place; the title still names the pane in its tab chip.
  - `primary` — what drives the pane: start/stop, pause, refresh, capture, clear. Pinned at
    the start of the right-hand group; never collapses.
  - `actions` — everything else, view toggles included, least important last; they fold
    into the overflow menu as the pane narrows.
  - `trailing` — only for a control that can't become a menu entry (its own popup).
  - Buttons are `ToolbarAction`s, so the header draws them all at
    `FeatureViewHeader.iconSize`; a `trailing` widget uses that size too.
  The `FeatureSubBar` holds search, filters, breadcrumbs, a find bar, and filters on the
  list (Apps' system-apps switch, Files' sort menu) — on the header's surface, so the two
  read as one block of chrome. A field on that chrome is filled with
  `EaglyTheme.chromeFieldColor`, a step off the bar (`FeatureSubBar` makes it the default
  for `TextField`s inside it; the Logs filter controls take it from `FilterControlStyle`,
  the find bar sets it itself) — the theme's own field fill is the bar's colour, and a
  field filled with it disappears into the bar. In the device workspace the header is the pane's title bar:
  the grip leads it, the title slot (tabs included) drags the pane, and in a tab group the
  chip takes over the title and close. Device home, a dashboard that is never hosted as a
  workspace pane, is the one view without this chrome. See docs/WORKSPACE_LAYOUT.md.
- Read-only text worth searching — a body, a crash report — goes in `CodeView`
  (`presentation/components/code_view.dart`): `re_editor` with `re_highlight` grammars, line
  numbers, folding, wrap, a ⌘F find bar and copy, under a toolbar that takes a `leading`
  widget and extra `actions`. A short snippet shown whole uses `HighlightedCodeText` instead.
  The editor needs a bounded height, so it doesn't suit a panel that shrinks to its text.
- Reach for the shared pieces before writing another copy. In `presentation/components/`:
  `showConfirmDialog` (Cancel + confirm, `destructive:` for the red button),
  `showMessageSnackBar` / `copyWithToast` (`snack_bars.dart`), `MenuRow` + `menuPositionAt`
  for context menus (`context_menu.dart`), `PaneSearchField` (clear button, Esc), `BusyOverlay`, `PaneTabStrip` / `PaneTabChip` (Logs and Terminal tabs), `RetryButton`
  under a `CenteredStateMessage`, `ToolbarAction.busy` for a spinner in a toolbar, and
  `HoverBuilder` for a widget whose only state is whether it is hovered. In
  `utils/`: `pluralize`, `shellQuote`, `firstNonBlank`, `parseColonSeparated` (`utils.dart`),
  `formatDateTime` / `formatTimeOfDay` / `fileNameTimestamp` (`timestamp_utils.dart`), and
  `FileDialogDirectory` for where a host file dialog opens. A pane with its own tabs extends
  `TabListManager` (`session/`); a tool that streams log lines uses
  `ToolProcessRunner.streamLogLines`.
- Explanations for a user who looks stuck go in a `HintNote`
  (`presentation/components/hint_note.dart`) wrapped in a `DelayedReveal`
  (`presentation/components/delayed_reveal.dart`): the note is not built at all until the
  operation has visibly dragged on, so the common path stays uncluttered.
- Tests live in `test/` (mirrors feature names). Shared fakes in
  `test/support/session_test_support.dart` (`FakeSessionService`, `FakeAdbTool`, …). Tunable
  timing constants are exposed as `@visibleForTesting static` fields (e.g.
  `LogController.recoveryBackoff`) — set in `setUp`, reset in `tearDown`.
- Widget-testing anything with a spinner or a background poll (see
  `test/wireless_connection_dialog_test.dart`): `pumpAndSettle` **never** returns while a
  `CircularProgressIndicator` is on screen — advance with explicit `pump(duration)`. The
  pending-timer check runs when the test *body* ends, before `tearDown`, so tear the widget
  down inside the body and pump past any parked interval. `AnimatedSection` keeps its child
  mounted at `heightFactor: 0`, so `find.text` still matches a "hidden" child — hide by not
  building the child (what `DelayedReveal` does via `AnimatedContent`).
  Never `await repository.refreshDevices(force: true)` from a test body while a
  `DeviceSessionManager` is alive: it hands back the manager's parked start-up
  `_reloadDevicesWith(retry: true)` future and the test deadlocks — set the fake tool's device
  list and `pump` past the retry delay instead.
- Commit/push only when asked; branch off `main` first.
- Never discard uncommitted working-tree changes you didn't just make (`git checkout --`,
  `git restore`, `stash drop`, etc.) — even if they look stray or unrelated to the current
  task. Treat any pre-existing uncommitted edit as the user's in-progress work; ask before
  touching it. (Incident: `README.md` edits were wiped twice this way and nearly lost.)
