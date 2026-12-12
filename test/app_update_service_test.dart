import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:eagly/constants/app_constants.dart';
import 'package:eagly/services/app_update_service.dart';
import 'package:flutter_test/flutter_test.dart';

String _repeat(String unit, int count) => List.filled(count, unit).join();

void main() {
  group('AppUpdateService.getBinaryUrl', () {
    test('points at the versioned GitHub release-download path', () async {
      final url = await AppUpdateService.getBinaryUrl('1.2.3');
      expect(
        url,
        startsWith('${AppConstants.repoUrl}/releases/download/v1.2.3/'),
      );
    });

    test('targets the current platform\'s stable-named artifact', () async {
      final url = await AppUpdateService.getBinaryUrl('1.2.3');
      // Names must match the stable artifacts uploaded by release.yml.
      final expectedAsset = Platform.isMacOS
          ? 'eagly-macos.dmg'
          : Platform.isWindows
          ? 'eagly-windows-setup.exe'
          : 'eagly-linux.deb';
      expect(url, endsWith('/$expectedAsset'));
    });
  });

  test('isSupported is true on the desktop platforms we ship', () {
    expect(
      AppUpdateService.isSupported,
      Platform.isMacOS || Platform.isWindows || Platform.isLinux,
    );
  });

  group('Windows installer launcher', () {
    test('passes the pid and installer path through the environment', () {
      const installerPath = r'C:\Users\me\Downloads\eagly-1.2.3.exe';
      final launcher = AppUpdateService.buildWindowsInstallerLauncher(
        processId: 4321,
        installerPath: installerPath,
      );

      expect(launcher.executable, 'powershell.exe');
      expect(launcher.environment, containsPair('EAGLY_UPDATER_PID', '4321'));
      expect(
        launcher.environment,
        containsPair('EAGLY_UPDATER_INSTALLER', installerPath),
      );

      final commandIndex = launcher.arguments.indexOf('-Command');
      expect(commandIndex, greaterThanOrEqualTo(0));
      final command = launcher.arguments[commandIndex + 1];
      // Nothing user-supplied is interpolated into the command text.
      expect(command, isNot(contains('4321')));
      expect(command, isNot(contains('eagly-1.2.3.exe')));
      expect(command, isNot(contains('param(')));
      expect(command, contains(r'[int]$env:EAGLY_UPDATER_PID'));
      expect(
        command,
        contains(r'Start-Process -FilePath $env:EAGLY_UPDATER_INSTALLER'),
      );
      // The values ride only in the environment, never as extra arguments.
      expect(launcher.arguments, isNot(contains('4321')));
      expect(launcher.arguments, isNot(contains(installerPath)));
    });
  });

  group('release asset parsing', () {
    const assetName = 'eagly-macos.dmg';
    const version = '1.8.5';

    Map<String, dynamic> payload({
      Object? size = 1234,
      Object? digest = 'sha256:abc',
      Object? tag = 'v1.8.5',
      Object? name = assetName,
    }) {
      final asset = <String, dynamic>{'name': name};
      if (size != null) asset['size'] = size;
      if (digest != null) asset['digest'] = digest;
      return {
        'tag_name': tag,
        'assets': [
          {'name': 'eagly-windows-setup.exe', 'size': 99},
          asset,
        ],
      };
    }

    test('reads the size and the sha256 digest', () {
      final sha = _repeat('a', 64);
      final asset = AppUpdateService.assetInRelease(
        payload(size: 4321, digest: 'sha256:$sha'),
        version: version,
        assetName: assetName,
      );
      expect(asset, isNotNull);
      expect(asset!.size, 4321);
      expect(asset.sha256, sha);
    });

    test('lower-cases the digest', () {
      final asset = AppUpdateService.assetInRelease(
        payload(digest: 'sha256:${_repeat('A', 64)}'),
        version: version,
        assetName: assetName,
      );
      expect(asset?.sha256, _repeat('a', 64));
    });

    test('a release without a digest still yields its size', () {
      final asset = AppUpdateService.assetInRelease(
        payload(digest: null),
        version: version,
        assetName: assetName,
      );
      expect(asset, isNotNull);
      expect(asset!.size, 1234);
      expect(asset.sha256, isNull);
    });

    test('a malformed digest is dropped, not trusted', () {
      for (final digest in <Object>[
        'md5:${_repeat('a', 32)}',
        'sha256:',
        'sha256:not-hex',
        'sha256:${_repeat('a', 63)}',
        'sha256:${_repeat('a', 65)}',
        _repeat('a', 64),
        42,
      ]) {
        final asset = AppUpdateService.assetInRelease(
          payload(digest: digest),
          version: version,
          assetName: assetName,
        );
        expect(asset, isNotNull, reason: 'digest: $digest');
        expect(asset!.sha256, isNull, reason: 'digest: $digest');
        expect(asset.size, 1234, reason: 'digest: $digest');
      }
    });

    test('a size that is not a positive int is dropped', () {
      for (final size in <Object>['4321', 0, -1, 1.5]) {
        final asset = AppUpdateService.assetInRelease(
          payload(size: size),
          version: version,
          assetName: assetName,
        );
        expect(asset, isNotNull, reason: 'size: $size');
        expect(asset!.size, isNull, reason: 'size: $size');
      }
    });

    test('only the payload of the requested version is used', () {
      final asset = AppUpdateService.assetInRelease(
        payload(tag: 'v1.9.0'),
        version: version,
        assetName: assetName,
      );
      expect(asset, isNull);
    });

    test('another platform\'s asset does not match', () {
      final asset = AppUpdateService.assetInRelease(
        payload(name: 'eagly-linux.deb'),
        version: version,
        assetName: assetName,
      );
      expect(asset, isNull);
    });

    test('a payload without assets yields nothing', () {
      expect(
        AppUpdateService.assetInRelease(
          {'tag_name': 'v1.8.5'},
          version: version,
          assetName: assetName,
        ),
        isNull,
      );
    });
  });

  group('verifyDownload', () {
    late Directory temp;

    setUp(() async {
      temp = await Directory.systemTemp.createTemp('eagly-verify-download');
    });

    tearDown(() async {
      if (await temp.exists()) await temp.delete(recursive: true);
    });

    Future<File> writeFile(List<int> bytes) async {
      final file = File('${temp.path}${Platform.pathSeparator}installer.dmg');
      await file.writeAsBytes(bytes, flush: true);
      return file;
    }

    test('accepts a file whose length and sha256 match', () async {
      final bytes = utf8.encode('a complete installer');
      final file = await writeFile(bytes);
      await AppUpdateService.verifyDownload(
        file,
        ReleaseAsset(
          size: bytes.length,
          sha256: sha256.convert(bytes).toString(),
        ),
      );
    });

    test('accepts a digest in upper case', () async {
      final bytes = utf8.encode('a complete installer');
      final file = await writeFile(bytes);
      await AppUpdateService.verifyDownload(
        file,
        ReleaseAsset(
          size: bytes.length,
          sha256: sha256.convert(bytes).toString().toUpperCase(),
        ),
      );
    });

    test('rejects a file of the wrong size', () async {
      final bytes = utf8.encode('a complete installer');
      final file = await writeFile(bytes);
      await expectLater(
        AppUpdateService.verifyDownload(
          file,
          ReleaseAsset(
            size: bytes.length + 1,
            sha256: sha256.convert(bytes).toString(),
          ),
        ),
        throwsA(isA<UpdateDownloadDamagedException>()),
      );
    });

    test('rejects a file whose sha256 does not match', () async {
      final bytes = utf8.encode('a complete installer');
      final file = await writeFile(bytes);
      await expectLater(
        AppUpdateService.verifyDownload(
          file,
          ReleaseAsset(size: bytes.length, sha256: _repeat('b', 64)),
        ),
        throwsA(isA<UpdateDownloadDamagedException>()),
      );
    });

    test('checks only the size when no digest is published', () async {
      final bytes = utf8.encode('a complete installer');
      final file = await writeFile(bytes);
      await AppUpdateService.verifyDownload(
        file,
        ReleaseAsset(size: bytes.length),
      );
      await expectLater(
        AppUpdateService.verifyDownload(
          file,
          ReleaseAsset(size: bytes.length + 10),
        ),
        throwsA(isA<UpdateDownloadDamagedException>()),
      );
    });

    test('accepts any length when the release reports neither', () async {
      final file = await writeFile(utf8.encode('whatever'));
      await AppUpdateService.verifyDownload(file, const ReleaseAsset());
    });

    test('rejects a missing file', () async {
      final file = File('${temp.path}${Platform.pathSeparator}gone.dmg');
      await expectLater(
        AppUpdateService.verifyDownload(file, const ReleaseAsset(size: 1)),
        throwsA(isA<UpdateDownloadDamagedException>()),
      );
    });

    test('rejects a directory in place of the file', () async {
      final directory = Directory(
        '${temp.path}${Platform.pathSeparator}not-a-file.dmg',
      );
      await directory.create();
      await expectLater(
        AppUpdateService.verifyDownload(
          File(directory.path),
          const ReleaseAsset(),
        ),
        throwsA(isA<UpdateDownloadDamagedException>()),
      );
    });
  });

  group('macOS bundle handling', () {
    test('the bundle is found by walking up from the executable', () {
      expect(
        AppUpdateService.bundlePathFor(
          '/Applications/Eagly.app/Contents/MacOS/eagly',
        ),
        '/Applications/Eagly.app',
      );
      expect(
        AppUpdateService.bundlePathFor('/Users/me/Eagly.app/Contents/MacOS/x'),
        '/Users/me/Eagly.app',
      );
    });

    test('an executable outside a bundle has no bundle', () {
      expect(AppUpdateService.bundlePathFor('/usr/local/bin/eagly'), isNull);
      expect(AppUpdateService.bundlePathFor('/'), isNull);
    });

    test('a translocated app cannot be replaced in place', () {
      expect(
        AppUpdateService.installModeFor(
          '/private/var/folders/xy/abc/T/AppTranslocation/'
          '1234-5678-90ab-cedf/d/Eagly.app',
        ),
        UpdateInstallMode.fallback,
      );
    });

    test('an app running from a mounted image cannot be replaced', () {
      expect(
        AppUpdateService.installModeFor('/Volumes/Eagly/Eagly.app'),
        UpdateInstallMode.fallback,
      );
    });

    test('a writable folder allows a silent swap', () async {
      final temp = await Directory.systemTemp.createTemp('eagly-install-mode');
      addTearDown(() => temp.delete(recursive: true));
      expect(
        AppUpdateService.installModeFor(
          '${temp.path}${Platform.pathSeparator}Eagly.app',
        ),
        UpdateInstallMode.silent,
      );
    }, skip: Platform.isWindows ? 'installModeFor uses /bin/sh' : false);

    test('a folder this user cannot write falls back to the DMG', () async {
      final temp = await Directory.systemTemp.createTemp(
        'eagly-install-mode-readonly',
      );
      addTearDown(() async {
        await Process.run('chmod', ['700', temp.path]);
        await temp.delete(recursive: true);
      });
      // `test -w` is always true for root, so the mode cannot be set up there.
      if (Process.runSync('id', ['-u']).stdout.toString().trim() == '0') {
        return;
      }
      await Process.run('chmod', ['500', temp.path]);
      expect(
        AppUpdateService.installModeFor(
          '${temp.path}${Platform.pathSeparator}Eagly.app',
        ),
        UpdateInstallMode.fallback,
      );
    }, skip: Platform.isWindows ? 'installModeFor uses /bin/sh' : false);
  });

  group(
    'macOS helper script',
    skip: Platform.isWindows ? 'bash is not available on Windows' : false,
    () {
      test('is a syntactically valid bash script', () async {
        final temp = await Directory.systemTemp.createTemp('eagly-updater');
        addTearDown(() => temp.delete(recursive: true));
        final script = File('${temp.path}${Platform.pathSeparator}update.sh');
        await script.writeAsString(AppUpdateService.macosHelperScript);

        final result = await Process.run('bash', ['-n', script.path]);
        expect(result.exitCode, 0, reason: '${result.stderr}');
      });

      test('is defensive by default', () {
        final script = AppUpdateService.macosHelperScript;
        expect(script, contains('set -euo pipefail'));
        expect(script, contains('trap cleanup EXIT'));
        // No privileged path: the script never asks for root.
        expect(script, isNot(contains('osascript')));
        expect(script, isNot(contains('--swap-only')));
        // The old app is moved aside only after the new one was validated.
        expect(
          script.indexOf('validate_app "\$SOURCE_APP"'),
          lessThan(script.indexOf('stage_and_swap "\$SOURCE_APP"')),
        );
      });
    },
  );
}
