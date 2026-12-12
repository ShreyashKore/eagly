import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:eagly/constants/app_constants.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

import '../features/app_log/app_logger.dart';
import 'tools/tool_process_runner.dart';

/// One downloadable asset of a GitHub release.
///
/// [size] and [sha256] come from the release API's asset entry (`size` and the
/// `digest` field GitHub started returning in June 2025). Both are optional on
/// purpose: older releases and API changes may omit them, and a missing check
/// must not block an update — a wrong one must.
class const ReleaseAsset({final int? size, final String? sha256});

/// How the macOS updater can put the new version where the running one is.
enum UpdateInstallMode {
  /// The app's folder is writable by this user: the helper swaps in place.
  silent,

  /// The app's folder needs root: the helper asks for an admin password.
  admin,

  /// The running bundle cannot be replaced (read-only volume, translocation):
  /// open the DMG after quitting, as before.
  fallback,
}

/// What the user is told when a download can't be trusted.
const String updateDownloadDamagedMessage =
    'The update download was incomplete or damaged. Download it again.';

/// The downloaded installer is missing, truncated or does not match the
/// release's published size / sha256.
class const UpdateDownloadDamagedException() implements Exception {
  @override
  String toString() =>
      'UpdateDownloadDamagedException: $updateDownloadDamagedMessage';
}

/// GitHub-releases-backed update source consumed by `UpdatWidget`.
///
/// It reads the latest published release from the GitHub API and maps it onto
/// the stable-named artifacts produced by the release workflow
/// (`.github/workflows/release.yml`): `eagly-macos.dmg`,
/// `eagly-windows-setup.exe`, and `eagly-linux.deb`. Because those names are
/// identical on every release, the download URL only needs the tag.
///
/// The one release payload is also the source of the installer's expected size
/// and sha256, which [verifyDownload] checks before anything quits, and of the
/// macOS helper script that replaces the app bundle in place.
class const AppUpdateService._() {
  /// Auto-update only makes sense on the packaged desktop builds we ship.
  static bool get isSupported =>
      Platform.isMacOS || Platform.isWindows || Platform.isLinux;

  /// Bundle identifier of the packaged macOS app; the helper refuses an app
  /// inside the DMG that carries a different one.
  static const macosBundleId = 'com.gyanoba.eagly';

  static const _latestReleaseApi =
      'https://api.github.com/repos/${AppConstants.repoOwner}/'
      '${AppConstants.repoName}/releases/latest';

  static const _headers = {
    'Accept': 'application/vnd.github+json',
    // GitHub rejects API requests that omit a User-Agent.
    'User-Agent': '${AppConstants.repoName}-app',
  };

  static final AppLogger _log = AppLogger(source: 'Updater');

  // ── Release metadata ───────────────────────────────────────────────────────

  /// How long a fetched release payload is reused. The widget asks for the
  /// version, the changelog and the asset within a moment of each other, so
  /// they share one request instead of paying for the API three times.
  static const _releaseCacheTtl = Duration(minutes: 10);

  static Map<String, dynamic>? _cachedRelease;
  static DateTime? _cachedReleaseAt;
  static Future<Map<String, dynamic>>? _releaseInFlight;

  /// Drops the memoised release payload, so the next lookup asks GitHub again.
  /// The chip calls this after a damaged download: a release published since
  /// then would make the memoised size and digest stale.
  static void resetReleaseCache() {
    _cachedRelease = null;
    _cachedReleaseAt = null;
    _releaseInFlight = null;
  }

  static Future<Map<String, dynamic>> _fetchLatestRelease({
    bool forceRefresh = false,
  }) {
    final cached = _cachedRelease;
    final cachedAt = _cachedReleaseAt;
    if (!forceRefresh &&
        cached != null &&
        cachedAt != null &&
        DateTime.now().difference(cachedAt) < _releaseCacheTtl) {
      return Future.value(cached);
    }

    final inFlight = _releaseInFlight;
    if (!forceRefresh && inFlight != null) return inFlight;

    final request = http
        .get(Uri.parse(_latestReleaseApi), headers: _headers)
        .then((res) {
          if (res.statusCode != 200) {
            throw Exception('GitHub release lookup failed (${res.statusCode})');
          }
          final payload = jsonDecode(res.body);
          if (payload is! Map<String, dynamic>) {
            throw Exception(
              'GitHub release lookup returned an unexpected payload.',
            );
          }
          _cachedRelease = payload;
          _cachedReleaseAt = DateTime.now();
          return payload;
        });
    _releaseInFlight = request;
    return request.whenComplete(() {
      if (identical(_releaseInFlight, request)) _releaseInFlight = null;
    });
  }

  /// Latest published release as a bare semantic version (leading `v` stripped),
  /// e.g. `1.1.6`. `updat` parses this with `pub_semver`, which rejects a `v`
  /// prefix. Returns `null` when the payload can't be understood so the widget
  /// stays quiet instead of surfacing an error.
  static Future<String?> getLatestVersion() async {
    final payload = await _fetchLatestRelease();
    final tag = payload['tag_name'];
    if (tag is! String || tag.isEmpty) return null;
    return _stripV(tag);
  }

  /// Release notes body of the latest release, shown in the update dialog.
  static Future<String?> getChangelog(
    String latestVersion,
    String appVersion,
  ) async {
    final Map<String, dynamic> payload;
    try {
      payload = await _fetchLatestRelease();
    } on Object catch (error) {
      _log.warning('Could not read the release notes', detail: '$error');
      return null;
    }
    final body = payload['body'];
    return body is String && body.trim().isNotEmpty ? body : null;
  }

  /// The asset published for this platform in the release of [version], or
  /// `null` when that release can't be read or lists no asset of ours.
  ///
  /// The memoised *latest* release is read first. A newer release may have come
  /// out since the download, so when its tag doesn't match [version] this asks
  /// GitHub for that exact tag instead of giving up on the checks.
  static Future<ReleaseAsset?> releaseAssetForVersion(String version) async {
    Map<String, dynamic>? payload;
    try {
      payload = await _fetchLatestRelease();
    } on Object catch (error) {
      _log.warning(
        'Could not read the release asset for v$version',
        detail: '$error',
      );
    }

    if (payload != null) {
      final asset = assetInRelease(payload, version: version);
      if (asset != null) return asset;
      final tag = payload['tag_name'];
      if (tag is String && _stripV(tag) == version) {
        // This *is* the release we downloaded, and it lists no usable asset of
        // ours: nothing better to look at.
        return null;
      }
    }

    final tagged = await _fetchTaggedRelease(version);
    if (tagged == null) return null;
    return assetInRelease(tagged, version: version);
  }

  /// The release of the exact tag `v$version`, for when the latest release has
  /// moved on since the download. `null` when the lookup fails.
  static Future<Map<String, dynamic>?> _fetchTaggedRelease(
    String version,
  ) async {
    final url =
        'https://api.github.com/repos/${AppConstants.repoOwner}/'
        '${AppConstants.repoName}/releases/tags/v$version';
    try {
      final res = await http.get(Uri.parse(url), headers: _headers);
      if (res.statusCode != 200) {
        _log.warning(
          'GitHub release lookup for v$version failed (${res.statusCode})',
        );
        return null;
      }
      final payload = jsonDecode(res.body);
      if (payload is! Map<String, dynamic>) {
        _log.warning(
          'GitHub release lookup for v$version returned an unexpected payload.',
        );
        return null;
      }
      return payload;
    } on Object catch (error) {
      _log.warning(
        'Could not read the release for v$version',
        detail: '$error',
      );
      return null;
    }
  }

  /// Parses the asset entry for [assetName] (the platform's stable artifact)
  /// out of a GitHub release payload.
  ///
  /// A `digest` that isn't a sha256, and a `size` that isn't a positive int,
  /// are dropped rather than trusted: they only weaken the check, they never
  /// pass it.
  @visibleForTesting
  static ReleaseAsset? assetInRelease(
    Map<String, dynamic> payload, {
    required String version,
    String? assetName,
  }) {
    final tag = payload['tag_name'];
    if (tag is String && _stripV(tag) != version) return null;

    final assets = payload['assets'];
    if (assets is! List) return null;

    final name = assetName ?? _assetName;
    for (final entry in assets) {
      if (entry is! Map) continue;
      if (entry['name'] != name) continue;
      final size = entry['size'];
      return ReleaseAsset(
        size: size is int && size > 0 ? size : null,
        sha256: _sha256FromDigest(entry['digest']),
      );
    }
    return null;
  }

  static final RegExp _sha256DigestPattern = RegExp(
    r'^sha256:([0-9a-fA-F]{64})$',
  );

  static String? _sha256FromDigest(Object? digest) {
    if (digest is! String) return null;
    return _sha256DigestPattern
        .firstMatch(digest.trim())
        ?.group(1)
        ?.toLowerCase();
  }

  // ── Download verification ─────────────────────────────────────────────────

  /// Checks the downloaded installer against [asset]'s published length and
  /// sha256. Throws [UpdateDownloadDamagedException] when it can't be trusted.
  ///
  /// The sha256 is read in chunks, so a full DMG is never held in memory.
  static Future<void> verifyDownload(File file, ReleaseAsset asset) async {
    final FileSystemEntityType type;
    try {
      type = await FileSystemEntity.type(file.path);
    } on FileSystemException {
      throw const UpdateDownloadDamagedException();
    }
    if (type != FileSystemEntityType.file) {
      throw const UpdateDownloadDamagedException();
    }

    final expectedSize = asset.size;
    if (expectedSize != null) {
      final int length;
      try {
        length = await file.length();
      } on FileSystemException {
        throw const UpdateDownloadDamagedException();
      }
      if (length != expectedSize) {
        _log.warning(
          'Update download has $length bytes, expected $expectedSize',
        );
        throw const UpdateDownloadDamagedException();
      }
    }

    final expectedHash = asset.sha256;
    if (expectedHash != null) {
      final actualHash = await _sha256Of(file);
      if (actualHash == null ||
          actualHash.toLowerCase() != expectedHash.toLowerCase()) {
        _log.warning('Update download does not match the release digest');
        throw const UpdateDownloadDamagedException();
      }
    }
  }

  static Future<String?> _sha256Of(File file) async {
    final collector = _DigestCollector();
    try {
      final hasher = sha256.startChunkedConversion(collector);
      await for (final chunk in file.openRead()) {
        hasher.add(chunk);
      }
      hasher.close();
    } on FileSystemException catch (error) {
      _log.warning('Could not read the update download', detail: '$error');
      return null;
    }
    return collector.digest?.toString();
  }

  // ── Download location ─────────────────────────────────────────────────────

  /// Download URL of this platform's installer for [version] — the bare semver
  /// handed back by [getLatestVersion]. Release tags follow the `v<semver>`
  /// convention (`release.yml` triggers on `v*`), so the tag is `v$version`.
  static Future<String> getBinaryUrl(String? version) async {
    return '${AppConstants.repoUrl}/releases/download/v$version/$_assetName';
  }

  /// The stable download location shared with `updat`.
  ///
  /// Keeping the location under our control lets us launch the installer only
  /// after this process has quit, rather than opening it while Eagly still has
  /// its application bundle in use. On macOS it sits in the app's cache folder:
  /// the helper consumes the file, so there is nothing for the user to see in
  /// Downloads.
  static Future<File> getDownloadFileLocation(String? version) async {
    final fileName = '${AppConstants.appName}-$version.$_assetExtension';

    if (Platform.isMacOS) {
      final cacheDirectory = await getApplicationCacheDirectory();
      final directory = Directory(
        '${cacheDirectory.path}${Platform.pathSeparator}updates',
      );
      // `updat` writes straight to the final path; the folder must exist.
      await directory.create(recursive: true);
      return File('${directory.path}${Platform.pathSeparator}$fileName');
    }

    final downloadsDirectory = await getDownloadsDirectory();
    if (downloadsDirectory == null) {
      throw StateError('Unable to find the Downloads folder.');
    }
    return File('${downloadsDirectory.path}${Platform.pathSeparator}$fileName');
  }

  // ── Installing ────────────────────────────────────────────────────────────

  /// Verifies the downloaded installer, then installs it and quits.
  ///
  /// Throws [UpdateDownloadDamagedException] — after deleting the bad file —
  /// when the download is missing or can't be trusted. Nothing quits in that
  /// case, so the chip can reset itself and ask the user to download it again.
  static Future<void> quitAndInstall(String version) async {
    final installer = await getDownloadFileLocation(version);
    if (!await installer.exists()) {
      // The cache may have been cleared since the download; that is a broken
      // download like any other and must send the chip back to "Update".
      _log.warning('The downloaded installer is gone', detail: installer.path);
      throw const UpdateDownloadDamagedException();
    }
    await _verifyInstaller(installer, version);

    if (Platform.isMacOS) {
      await _startMacInstaller(installer, version);
    } else {
      await _openInstallerAfterExit(installer);
    }

    // `exit` skips the lifecycle listener that normally does this.
    await ToolProcessRunner.terminateAllProcesses();
    exit(0);
  }

  static Future<void> _verifyInstaller(File installer, String version) async {
    final asset = await releaseAssetForVersion(version);
    if (asset == null) {
      // No release payload (offline, API drift, a newer release): fall back to
      // the pre-downloader check that the file exists and isn't empty.
      int length;
      try {
        length = await installer.length();
      } on FileSystemException {
        length = 0;
      }
      if (length == 0) {
        await _discard(installer);
        throw const UpdateDownloadDamagedException();
      }
      _log.info('No published digest for v$version; skipping the checksum');
      return;
    }

    try {
      await verifyDownload(installer, asset);
    } on UpdateDownloadDamagedException {
      await _discard(installer);
      rethrow;
    }
  }

  /// Invalidates a damaged download so the next attempt starts clean.
  static Future<void> _discard(File file) async {
    try {
      if (await file.exists()) await file.delete();
    } on FileSystemException catch (error) {
      _log.warning('Could not delete the damaged download', detail: '$error');
    }
  }

  /// Starts the installer so it opens right after this process exits. Used on
  /// Windows and Linux, and as the macOS fallback when the bundle can't be
  /// replaced in place.
  static Future<void> _openInstallerAfterExit(File installer) async {
    if (Platform.isWindows) {
      final launcher = buildWindowsInstallerLauncher(
        processId: pid,
        installerPath: installer.path,
      );
      await Process.start(
        launcher.executable,
        launcher.arguments,
        environment: launcher.environment,
        mode: ProcessStartMode.detached,
      );
      return;
    }

    final opener = Platform.isMacOS ? 'open' : 'xdg-open';
    await Process.start('/bin/sh', [
      '-c',
      'while kill -0 "\$1" 2>/dev/null; do sleep 0.1; done; '
          '"\$2" "\$3"',
      'eagly-updater',
      '$pid',
      opener,
      installer.path,
    ], mode: ProcessStartMode.detached);
  }

  /// How the Windows waiter is started: PowerShell, its fixed arguments, and the
  /// environment carrying the two values it needs.
  ///
  /// Windows PowerShell 5.1 only parses `param(...)` as a script's first
  /// statement, and extra `-Command` arguments are appended to the command text
  /// rather than bound to it — the old form was a parse error, so the installer
  /// never opened. Values go through the environment instead, which also keeps
  /// the path out of the command text.
  @visibleForTesting
  static ({
    String executable,
    List<String> arguments,
    Map<String, String> environment,
  })
  buildWindowsInstallerLauncher({
    required int processId,
    required String installerPath,
  }) {
    const pidVariable = 'EAGLY_UPDATER_PID';
    const installerVariable = 'EAGLY_UPDATER_INSTALLER';
    return (
      executable: 'powershell.exe',
      arguments: [
        '-NoProfile',
        '-NonInteractive',
        '-WindowStyle',
        'Hidden',
        '-Command',
        '\$appPid = [int]\$env:$pidVariable; '
            'while (Get-Process -Id \$appPid -ErrorAction SilentlyContinue) '
            '{ Start-Sleep -Milliseconds 100 }; '
            'Start-Process -FilePath \$env:$installerVariable',
      ],
      environment: {
        pidVariable: '$processId',
        installerVariable: installerPath,
      },
    );
  }

  // ── macOS in-place update ─────────────────────────────────────────────────

  /// The `.app` bundle containing [executablePath]
  /// (`…/eagly.app/Contents/MacOS/eagly` → `…/eagly.app`), or `null` when the
  /// path isn't inside a bundle (a `flutter run` from `build/`, say).
  @visibleForTesting
  static String? bundlePathFor(String executablePath) {
    var directory = File(executablePath).parent;
    while (true) {
      if (directory.path.toLowerCase().endsWith('.app')) return directory.path;
      final parent = directory.parent;
      if (parent.path == directory.path) return null;
      directory = parent;
    }
  }

  /// How the running bundle at [bundlePath] can be replaced.
  ///
  /// A quarantined app runs translocated from a random read-only folder, and an
  /// app opened straight from the DMG runs off `/Volumes`: neither can be
  /// renamed, so both keep the old "open the installer after quitting" path.
  @visibleForTesting
  static UpdateInstallMode installModeFor(String bundlePath) {
    final path = bundlePath.replaceAll('\\', '/');
    if (path.startsWith('/Volumes/')) return UpdateInstallMode.fallback;
    if (path.contains('/AppTranslocation/')) return UpdateInstallMode.fallback;
    return _isWritable(File(bundlePath).parent.path)
        ? UpdateInstallMode.silent
        : UpdateInstallMode.admin;
  }

  /// `test -w` rather than the mode bits: it resolves groups and ACLs the way
  /// the rename will.
  static bool _isWritable(String path) {
    try {
      final result = Process.runSync('/bin/sh', [
        '-c',
        'test -w "\$1"',
        'eagly-updater',
        path,
      ]);
      return result.exitCode == 0;
    } on ProcessException {
      return false;
    }
  }

  /// `hdiutil verify`: the UDIF checksums catch corruption a size check can't.
  ///
  /// Throws [UpdateDownloadDamagedException] only when hdiutil ran and reported
  /// damage. Not being able to start it at all is not the image's fault: that is
  /// logged and the image stays unverified, since the helper validates the app
  /// again after mounting it.
  static Future<void> verifyDiskImage(File dmg) async {
    final ProcessResult result;
    try {
      result = await Process.run(
        'hdiutil',
        ['verify', dmg.path],
        stdoutEncoding: null,
        stderrEncoding: null,
      );
    } on ProcessException catch (error) {
      _log.warning('Could not run hdiutil verify', detail: '$error');
      return;
    }
    if (result.exitCode != 0) {
      final stderr = result.stderr is List<int>
          ? const Utf8Decoder(allowMalformed: true)
                .convert(result.stderr as List<int>)
          : '${result.stderr}';
      _log.warning(
        'The downloaded disk image did not verify',
        detail: stderr.trim(),
      );
      throw const UpdateDownloadDamagedException();
    }
  }

  static Future<void> _startMacInstaller(File dmg, String version) async {
    try {
      await verifyDiskImage(dmg);
    } on UpdateDownloadDamagedException {
      // The size and digest matched (or weren't published), but the image's
      // own checksums don't: that file can only fail to install.
      _log.error('The downloaded disk image is damaged');
      await _discard(dmg);
      rethrow;
    }

    final bundlePath = bundlePathFor(Platform.resolvedExecutable);
    if (bundlePath == null) {
      _log.warning(
        'Eagly is not running from an app bundle; opening the installer instead',
      );
      await _openInstallerAfterExit(dmg);
      return;
    }

    var mode = UpdateInstallMode.fallback;
    try {
      mode = installModeFor(bundlePath);
    } on Object catch (error) {
      _log.warning(
        'Update pre-flight failed; opening the installer instead',
        detail: '$error',
      );
    }

    if (mode == UpdateInstallMode.fallback) {
      _log.info('Replacing $bundlePath in place is not possible');
      await _openInstallerAfterExit(dmg);
      return;
    }

    try {
      await _startMacHelper(
        dmg: dmg,
        target: bundlePath,
        version: version,
        mode: mode,
      );
    } on Object catch (error) {
      // The temp folder, the script write or the spawn failed. Let the user
      // finish by hand after Eagly quits; if that fails too the error
      // propagates, so nothing quits.
      _log.error(
        'Could not start the in-place updater; opening the installer instead',
        detail: '$error',
      );
      await _openInstallerAfterExit(dmg);
    }
  }

  /// Writes [macosHelperScript] to a private temp folder and starts it
  /// detached, so it outlives this process and can swap the bundle.
  static Future<void> _startMacHelper({
    required File dmg,
    required String target,
    required String version,
    required UpdateInstallMode mode,
  }) async {
    // `createTemp` is `mkdtemp`, i.e. a 0700 folder.
    final directory = await Directory.systemTemp.createTemp('eagly-updater');
    final script = File('${directory.path}/update.sh');
    await script.writeAsString(macosHelperScript, flush: true);
    await Process.run('chmod', ['700', script.path]);

    final arguments = [
      script.path,
      '--pid',
      '$pid',
      '--dmg',
      dmg.path,
      '--target',
      target,
      '--version',
      version,
      '--bundle-id',
      macosBundleId,
      '--log',
      await _updaterLogPath(),
      if (mode == UpdateInstallMode.admin) '--admin',
    ];

    _log.info(
      'Starting the macOS updater for v$version (${mode.name})',
      detail: 'target: $target',
    );
    await Process.start(
      '/bin/bash',
      arguments,
      mode: ProcessStartMode.detached,
    );
  }

  static Future<String> _updaterLogPath() async {
    final library = await getLibraryDirectory();
    return '${library.path}${Platform.pathSeparator}Logs'
        '${Platform.pathSeparator}${AppConstants.appName}'
        '${Platform.pathSeparator}updater.log';
  }

  /// The helper that replaces the running bundle once Eagly has quit.
  ///
  /// Kept in the binary (and exercised by
  /// `test/macos_updater_integration_test.dart`) rather than shipped as a
  /// resource. It is deliberately paranoid: it validates the new app before it
  /// touches the old one, stages on the same volume so the swap is two renames,
  /// and never leaves the old app removed without a working replacement.
  @visibleForTesting
  static const macosHelperScript = r'''#!/bin/bash
# Eagly's macOS updater. Started detached when the user presses Restart; it
# waits for Eagly to exit, mounts the downloaded DMG read-only, validates the
# app inside it, stages a copy next to the running bundle (same volume, so the
# swap is two renames), swaps it in and reopens it.
#
# The old bundle is never removed without a verified replacement: every check
# runs before the swap, a failed second rename puts the old app back, and on any
# failure the DMG is opened instead so the user can still update by hand.
set -euo pipefail

LOG_FILE="${HOME}/Library/Logs/Eagly/updater.log"
WAIT_SECONDS=60
START_ARGS="$*"

PID=""
DMG=""
TARGET=""
VERSION=""
BUNDLE_ID=""
RELAUNCH=1
FALLBACK_OPEN=1
ADMIN=0
SWAP_ONLY=0

MOUNT_DIR=""
STAGING_DIR=""
OLD_APP=""
SOURCE_APP=""
MOUNTED=0
SWAPPED=0

log() {
  local message
  message="$(date '+%Y-%m-%d %H:%M:%S') [eagly-updater] $*"
  # The --swap-only child runs as root with arguments a same-user process could
  # have planted, so it must not append to a path that process may have made a
  # symlink. It prints to stdout instead, and the parent adds that to its log.
  if [[ "$SWAP_ONLY" -eq 1 ]]; then
    printf '%s\n' "$message"
    return 0
  fi
  printf '%s\n' "$message" >>"$LOG_FILE" 2>/dev/null || true
}

fail() {
  log "ERROR: $*"
  exit 1
}

prepare_log_file() {
  local directory
  directory="$(dirname "$LOG_FILE")"
  if ! mkdir -p "$directory" 2>/dev/null; then
    LOG_FILE="/dev/null"
    return 0
  fi
  if ! : >>"$LOG_FILE" 2>/dev/null; then
    LOG_FILE="/dev/null"
  fi
}

# `hdiutil detach` can fail for a moment while the image's buffers flush; retry
# once. Returns non-zero when the image is still attached, which only matters
# before the admin path re-mounts it — everywhere else a still-mounted image is
# not a reason to leave the user without an app.
detach_image() {
  if [[ "$MOUNTED" -eq 1 && -n "$MOUNT_DIR" ]]; then
    log "detaching $MOUNT_DIR"
    if ! hdiutil detach "$MOUNT_DIR" -force >/dev/null 2>&1; then
      sleep 0.5
      if ! hdiutil detach "$MOUNT_DIR" -force >/dev/null 2>&1; then
        log "WARNING: could not detach $MOUNT_DIR"
        return 1
      fi
    fi
    MOUNTED=0
  fi
  if [[ -n "$MOUNT_DIR" && -d "$MOUNT_DIR" ]]; then
    rmdir "$MOUNT_DIR" 2>/dev/null || true
  fi
  return 0
}

cleanup() {
  local status=$?
  trap - EXIT

  # Put the old app back before anything that can block (a detach, a removal):
  # a second rename may have failed after the old app was moved aside, and the
  # user must never be left without an app because cleanup stalled first.
  if [[ "$status" -ne 0 && "$SWAPPED" -eq 0 && -n "$OLD_APP" &&
    -d "$OLD_APP" && ! -e "$TARGET" ]]; then
    local previous="$OLD_APP"
    if mv "$previous" "$TARGET"; then
      OLD_APP=""
      log "put the previous app back at $TARGET (it was at $previous)"
    else
      log "ERROR: could not put the previous app back; it is at $previous"
    fi
  fi

  detach_image || true
  if [[ -n "$STAGING_DIR" && -d "$STAGING_DIR" ]]; then
    rm -rf -- "$STAGING_DIR" || log "WARNING: could not remove $STAGING_DIR"
  fi

  if [[ "$status" -ne 0 ]]; then
    if [[ "$SWAPPED" -eq 1 ]]; then
      log "the update failed after the swap; reopening $TARGET"
      if [[ "$RELAUNCH" -eq 1 && "$SWAP_ONLY" -eq 0 && -d "$TARGET" ]]; then
        open "$TARGET" >/dev/null 2>&1 || true
      fi
    else
      if [[ -d "$TARGET" ]]; then
        log "the update failed; $TARGET was left untouched"
      else
        log "the update failed; there is no app at $TARGET"
      fi
      if [[ "$FALLBACK_OPEN" -eq 1 && "$SWAP_ONLY" -eq 0 && -f "$DMG" ]]; then
        log "opening $DMG so the update can be finished by hand"
        open "$DMG" >/dev/null 2>&1 || true
      fi
    fi
  fi

  exit "$status"
}
trap cleanup EXIT

require_value() {
  if [[ $# -lt 2 || -z "${2:-}" ]]; then
    printf 'eagly-updater: %s needs a value\n' "$1" >&2
    exit 2
  fi
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --pid)
      require_value "$@"
      PID="$2"
      shift 2
      ;;
    --dmg)
      require_value "$@"
      DMG="$2"
      shift 2
      ;;
    --target)
      require_value "$@"
      TARGET="$2"
      shift 2
      ;;
    --version)
      require_value "$@"
      VERSION="$2"
      shift 2
      ;;
    --bundle-id)
      require_value "$@"
      BUNDLE_ID="$2"
      shift 2
      ;;
    --log)
      require_value "$@"
      LOG_FILE="$2"
      shift 2
      ;;
    --no-relaunch)
      RELAUNCH=0
      shift
      ;;
    --no-fallback-open)
      FALLBACK_OPEN=0
      shift
      ;;
    --admin)
      ADMIN=1
      shift
      ;;
    --swap-only)
      SWAP_ONLY=1
      shift
      ;;
    *)
      printf 'eagly-updater: unknown argument %s\n' "$1" >&2
      exit 2
      ;;
  esac
done

# The privileged child ignores --log (see log()) and never writes to it.
if [[ "$SWAP_ONLY" -eq 1 ]]; then
  LOG_FILE="/dev/null"
else
  prepare_log_file
fi
log "started with: $START_ARGS"

[[ -n "$DMG" ]] || fail "--dmg is required"
[[ -n "$TARGET" ]] || fail "--target is required"
[[ -n "$VERSION" ]] || fail "--version is required"
[[ -n "$BUNDLE_ID" ]] || fail "--bundle-id is required"
[[ -f "$DMG" ]] || fail "the disk image was not found at $DMG"
[[ -d "$TARGET" ]] || fail "the app to replace was not found at $TARGET"
if [[ "$SWAP_ONLY" -eq 0 ]]; then
  [[ -n "$PID" ]] || fail "--pid is required"
fi

# Reads one key out of an app's Info.plist. A missing key (or an unreadable
# plist) prints nothing.
plist_value() {
  /usr/libexec/PlistBuddy -c "Print :$1" "$2/Contents/Info.plist" 2>/dev/null || true
}

# The TeamIdentifier of a signed bundle: `not set` for ad-hoc builds, empty when
# the bundle isn't signed at all.
team_identifier() {
  { codesign -dv --verbose=4 "$1" 2>&1 || true; } |
    awk -F= '/^TeamIdentifier=/{ print $2; exit }'
}

wait_for_exit() {
  local waited=0
  log "waiting for Eagly (pid $PID) to exit"
  while kill -0 "$PID" 2>/dev/null; do
    sleep 0.1
    waited=$((waited + 1))
    if [[ "$waited" -ge $((WAIT_SECONDS * 10)) ]]; then
      fail "Eagly (pid $PID) was still running after ${WAIT_SECONDS}s"
    fi
  done
  log "Eagly has exited"
  # Let the process settle so its bundle is no longer in use.
  sleep 0.2
}

mount_image() {
  local base="${TMPDIR:-/tmp}"
  base="${base%/}"
  MOUNT_DIR="$(mktemp -d "$base/eagly-update-mnt.XXXXXX")" ||
    fail "could not create a mount point"
  log "mounting $DMG at $MOUNT_DIR"
  if ! hdiutil attach -nobrowse -readonly -noautoopen -mountpoint "$MOUNT_DIR" \
    "$DMG" >/dev/null 2>&1; then
    hdiutil detach "$MOUNT_DIR" -force >/dev/null 2>&1 || true
    fail "the disk image could not be mounted"
  fi
  MOUNTED=1
}

find_app_in_image() {
  local candidate count
  count=0
  SOURCE_APP=""
  # A plain glob loop rather than an array: bash 3.2 trips over `${#arr[@]}`
  # under `set -u` when nothing matched.
  for candidate in "$MOUNT_DIR"/*.app; do
    [[ -d "$candidate" ]] || continue
    count=$((count + 1))
    SOURCE_APP="$candidate"
  done
  if [[ "$count" -ne 1 ]]; then
    fail "expected exactly one .app at the root of the disk image, found $count"
  fi
  log "found $SOURCE_APP in the disk image"
}

# All of this runs before the old app is touched.
validate_app() {
  local app="$1"
  local actual_id actual_version current_team new_team
  [[ -f "$app/Contents/Info.plist" ]] ||
    fail "$app has no Contents/Info.plist"

  actual_id="$(plist_value CFBundleIdentifier "$app")"
  [[ "$actual_id" == "$BUNDLE_ID" ]] ||
    fail "the app's bundle identifier is '${actual_id}', expected '$BUNDLE_ID'"

  actual_version="$(plist_value CFBundleShortVersionString "$app")"
  [[ "$actual_version" == "$VERSION" ]] ||
    fail "the app's version is '${actual_version}', expected '$VERSION'"

  if ! codesign --verify --deep --strict "$app" >/dev/null 2>&1; then
    fail "the app's code signature is not valid ($app)"
  fi

  # Release builds are ad-hoc signed, so this only bites once a Developer ID
  # build exists — and then it must not be downgraded by an ad-hoc update.
  current_team="$(team_identifier "$TARGET")"
  if [[ -n "$current_team" && "$current_team" != "not set" ]]; then
    new_team="$(team_identifier "$app")"
    [[ "$new_team" == "$current_team" ]] ||
      fail "the app was signed by '${new_team:-nobody}', expected Team ID '$current_team'"
  fi

  log "validated $app (bundle id $actual_id, version $actual_version)"
}

stage_and_swap() {
  local app="$1"
  local parent staging staged old owner
  parent="$(dirname "$TARGET")"
  [[ -d "$parent" ]] || fail "the folder $parent does not exist"

  log "staging $app next to $TARGET"
  staging="$(mktemp -d "$parent/.eagly-update-XXXXXX")" ||
    fail "could not create a staging folder in $parent"
  STAGING_DIR="$staging"

  staged="$staging/$(basename "$TARGET")"
  ditto "$app" "$staged" || fail "could not copy the new app to $staged"

  if ! xattr -dr com.apple.quarantine "$staged" >/dev/null 2>&1; then
    log "no quarantine attribute to strip from the staged copy"
  fi

  # Catches a bad copy (full disk, interrupted ditto) before the swap.
  if ! codesign --verify --deep --strict "$staged" >/dev/null 2>&1; then
    fail "the staged copy failed signature verification"
  fi
  log "staged a verified copy at $staged"

  # The admin path copies as root; without this the installed app would be
  # owned by root and every later update — or deleting it — would need admin
  # again. Read the owner from the app being replaced, before the swap.
  if [[ "$(id -u)" -eq 0 ]]; then
    owner="$(stat -f '%u:%g' "$TARGET")" ||
      fail "could not read the owner of $TARGET"
    chown -R "$owner" "$staged" ||
      fail "could not give the staged copy to $owner"
    log "handed the staged copy to $owner"
  fi

  old="$parent/.eagly-old-$$-$RANDOM"
  if [[ -e "$old" ]]; then
    fail "$old already exists"
  fi
  # Remembered for the exit trap: if the swap fails half-way and the rollback
  # below cannot run, cleanup() tries once more from this path.
  OLD_APP="$old"
  mv "$TARGET" "$old" || fail "could not move the current app aside"
  log "moved $TARGET to $old"

  if ! mv "$staged" "$TARGET"; then
    log "ERROR: could not put the new app in place; restoring the old one"
    mv "$old" "$TARGET" ||
      log "ERROR: could not restore the old app from $old"
    fail "the new app could not be moved into place"
  fi

  SWAPPED=1
  OLD_APP=""
  log "installed the new app at $TARGET"
  rm -rf -- "$old" || log "WARNING: could not remove the old copy at $old"
}

# AppleScript double-quoted string literal.
applescript_literal() {
  local value="${1//\\/\\\\}"
  value="${value//\"/\\\"}"
  printf '"%s"' "$value"
}

# The bundle's folder needs root: re-run this same script (same arguments) with
# --swap-only through `do shell script ... with administrator privileges`.
run_admin_swap() {
  local apple_expr argument output status
  # The privileged child mounts the image itself, and a second attach of an
  # image that is still mounted here fails with "Resource busy". Nothing below
  # needs the mount: the child re-validates from its own.
  detach_image ||
    fail "could not detach the disk image before asking for privileges"
  log "asking for administrator privileges to replace $TARGET"
  apple_expr='"/bin/bash"'
  for argument in "$0" "--swap-only" \
    "--dmg" "$DMG" \
    "--target" "$TARGET" \
    "--version" "$VERSION" \
    "--bundle-id" "$BUNDLE_ID" \
    "--log" "$LOG_FILE"; do
    apple_expr="$apple_expr & \" \" & quoted form of $(applescript_literal "$argument")"
  done

  status=0
  output="$(osascript -e "do shell script $apple_expr with administrator privileges" 2>&1)" ||
    status=$?
  # The child runs with --swap-only and logs to stdout; osascript hands that
  # back as its own output, so it ends up in this log after all.
  if [[ -n "$output" ]]; then
    log "the privileged helper said: $output"
  fi

  if [[ "$status" -eq 0 ]]; then
    if [[ "$(plist_value CFBundleShortVersionString "$TARGET")" == "$VERSION" ]]; then
      SWAPPED=1
      log "the privileged helper installed the update"
      return 0
    fi
    fail "the privileged helper finished but the app was not replaced"
  fi

  # A failed osascript is usually the user cancelling the password prompt. The
  # swap may still have happened, so check before declaring defeat.
  if [[ "$(plist_value CFBundleShortVersionString "$TARGET")" == "$VERSION" ]]; then
    SWAPPED=1
    log "the privileged helper reported a failure but the app was replaced"
    return 0
  fi
  fail "the privileged helper did not finish (cancelled or failed)"
}

if [[ "$SWAP_ONLY" -eq 0 ]]; then
  wait_for_exit
fi

mount_image
find_app_in_image
validate_app "$SOURCE_APP"

if [[ "$ADMIN" -eq 1 && "$SWAP_ONLY" -eq 0 ]]; then
  run_admin_swap
else
  stage_and_swap "$SOURCE_APP"
fi

if [[ "$SWAP_ONLY" -eq 1 ]]; then
  log "the swap finished"
  exit 0
fi

detach_image || log "WARNING: could not detach the disk image before quitting"
rm -f -- "$DMG" || log "WARNING: could not delete $DMG"
if [[ "$RELAUNCH" -eq 1 ]]; then
  log "reopening $TARGET"
  if ! open "$TARGET" >/dev/null 2>&1; then
    # The freshly swapped bundle can be briefly unavailable to LaunchServices.
    sleep 1
    open "$TARGET" >/dev/null 2>&1 ||
      log "WARNING: could not reopen $TARGET"
  fi
fi
log "the update to $VERSION finished"
''';

  static String get _assetName {
    if (Platform.isMacOS) return 'eagly-macos.dmg';
    if (Platform.isWindows) return 'eagly-windows-setup.exe';
    return 'eagly-linux.deb';
  }

  static String get _assetExtension => _assetName.split('.').last;

  static String _stripV(String tag) =>
      tag.startsWith('v') || tag.startsWith('V') ? tag.substring(1) : tag;
}

/// Collects the single [Digest] that `crypto`'s chunked conversion produces.
class _DigestCollector implements Sink<Digest> {
  Digest? digest;

  @override
  void add(Digest data) => digest = data;

  @override
  void close() {}
}
