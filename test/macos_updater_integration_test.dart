import 'dart:convert';
import 'dart:io';

import 'package:eagly/services/app_update_service.dart';
import 'package:flutter_test/flutter_test.dart';

/// Runs the real macOS helper script (`AppUpdateService.macosHelperScript`)
/// against a real, ad-hoc-signed app inside a real DMG, installed into a temp
/// folder. Only macOS has `hdiutil`, `codesign` and `ditto`, so it is skipped
/// everywhere else.
void main() {
  const bundleId = 'com.gyanoba.eagly';
  const newVersion = '1.2.3';

  late Directory work;
  late String scriptPath;
  late File goodDmg;
  late File tamperedDmg;
  late File truncatedDmg;
  late int deadPid;
  var installCounter = 0;

  /// A private copy of the good DMG, because a successful install deletes it.
  Future<File> freshGoodDmg(String name) async {
    final copy = File(_join(work.path, 'eagly-$name.dmg'));
    await goodDmg.copy(copy.path);
    return copy;
  }

  Future<Directory> freshInstall(String version) async {
    final name = 'install-${installCounter++}-${version.replaceAll('.', '-')}';
    final installDir = await _directory(work, name);
    await _buildApp(
      parent: installDir,
      version: version,
      marker: 'old',
      bundleId: bundleId,
    );
    return installDir;
  }

  Future<ProcessResult> runHelper({
    required String target,
    required File dmg,
    String version = newVersion,
    String withBundleId = bundleId,
    bool swapOnly = false,
    bool admin = false,
    bool relaunch = false,
    String? logFile,
    Map<String, String>? environment,
  }) {
    return Process.run('/bin/bash', [
      scriptPath,
      if (!swapOnly) ...['--pid', '$deadPid'],
      '--dmg',
      dmg.path,
      '--target',
      target,
      '--version',
      version,
      '--bundle-id',
      withBundleId,
      '--log',
      logFile ?? _join(work.path, 'updater.log'),
      if (!relaunch) '--no-relaunch',
      '--no-fallback-open',
      if (swapOnly) '--swap-only',
      if (admin) '--admin',
    ], environment: environment);
  }

  String logTail() {
    final log = File(_join(work.path, 'updater.log'));
    if (!log.existsSync()) return '(no updater log)';
    final lines = log.readAsLinesSync();
    return lines.skip(lines.length > 12 ? lines.length - 12 : 0).join('\n');
  }

  group(
    'macOS updater helper',
    skip: Platform.isMacOS ? false : 'macOS-only integration test',
    () {
      setUpAll(() async {
        // A space in the path keeps the helper's quoting honest.
        work = await Directory.systemTemp.createTemp('eagly updater test');
        scriptPath = _join(work.path, 'update.sh');
        await File(scriptPath)
            .writeAsString(AppUpdateService.macosHelperScript);

        final goodApp = await _buildApp(
          parent: await _directory(work, 'dmg-good'),
          version: newVersion,
          marker: 'new',
          bundleId: bundleId,
        );
        goodDmg = await _createDmg(work, goodApp, 'eagly-macos.dmg');

        final tamperedApp = await _buildApp(
          parent: await _directory(work, 'dmg-tampered'),
          version: newVersion,
          marker: 'new',
          bundleId: bundleId,
        );
        // Alter a sealed resource after signing: `codesign --verify --strict`
        // must refuse it.
        await File(_join(tamperedApp, 'Contents/Resources/marker.txt'))
            .writeAsString('tampered\n');
        tamperedDmg = await _createDmg(work, tamperedApp, 'eagly-tampered.dmg');

        // A download cut short: the UDIF trailer is gone, so it cannot mount.
        final goodBytes = await goodDmg.readAsBytes();
        truncatedDmg = File(_join(work.path, 'eagly-truncated.dmg'));
        await truncatedDmg.writeAsBytes(goodBytes.sublist(0, 4096));

        // An already-exited process id: the helper must not wait for it.
        final exited = await Process.start('sh', ['-c', 'exit 0']);
        await exited.exitCode;
        deadPid = exited.pid;
      });

      tearDownAll(() async {
        if (await work.exists()) await work.delete(recursive: true);
      });

      slowTest(
        'installs the new version, cleans up and detaches the image',
        () async {
          final installDir = await freshInstall('0.0.1');
          final target = _join(installDir.path, 'Fake.app');
          final dmg = await freshGoodDmg('install');

          final result = await runHelper(target: target, dmg: dmg);
          expect(result.exitCode, 0, reason: logTail());

          expect(await _versionOf(target), newVersion);
          expect(
            File(_join(target, 'Contents/Resources/marker.txt'))
                .readAsStringSync()
                .trim(),
            'new',
          );

          expect(_leftoverNames(installDir), isEmpty);
          // The helper is done with the image: deleted and no longer mounted.
          expect(dmg.existsSync(), isFalse);
          expect(_isImageAttached(dmg.path), isFalse);
          expect(logTail(), contains('the update to $newVersion finished'));
        },
      );

      slowTest('refuses an app with a different bundle id', () async {
        final installDir = await freshInstall('0.0.1');
        final target = _join(installDir.path, 'Fake.app');
        final dmg = await freshGoodDmg('bundle-id');

        final result = await runHelper(
          target: target,
          dmg: dmg,
          withBundleId: 'com.example.other',
        );
        expect(result.exitCode, isNot(0), reason: logTail());

        expect(await _versionOf(target), '0.0.1');
        expect(_leftoverNames(installDir), isEmpty);
        expect(dmg.existsSync(), isTrue, reason: 'kept for the fallback');
        expect(_isImageAttached(dmg.path), isFalse);
      });

      slowTest('refuses an app with a different version', () async {
        final installDir = await freshInstall('0.0.1');
        final target = _join(installDir.path, 'Fake.app');
        final dmg = await freshGoodDmg('version');

        final result = await runHelper(
          target: target,
          dmg: dmg,
          version: '9.9.9',
        );
        expect(result.exitCode, isNot(0), reason: logTail());

        expect(await _versionOf(target), '0.0.1');
        expect(_leftoverNames(installDir), isEmpty);
        expect(_isImageAttached(dmg.path), isFalse);
      });

      slowTest('refuses an app altered after it was signed', () async {
        final installDir = await freshInstall('0.0.1');
        final target = _join(installDir.path, 'Fake.app');

        final result = await runHelper(target: target, dmg: tamperedDmg);
        expect(result.exitCode, isNot(0), reason: logTail());

        expect(await _versionOf(target), '0.0.1');
        expect(_leftoverNames(installDir), isEmpty);
        expect(_isImageAttached(tamperedDmg.path), isFalse);
      });

      slowTest('refuses a truncated disk image', () async {
        final installDir = await freshInstall('0.0.1');
        final target = _join(installDir.path, 'Fake.app');

        final result = await runHelper(target: target, dmg: truncatedDmg);
        expect(result.exitCode, isNot(0), reason: logTail());

        expect(await _versionOf(target), '0.0.1');
        expect(_leftoverNames(installDir), isEmpty);
        expect(truncatedDmg.existsSync(), isTrue);
      });

      slowTest(
        'the privileged child (--swap-only) installs the update',
        () async {
          final installDir = await freshInstall('0.0.1');
          final target = _join(installDir.path, 'Fake.app');
          final dmg = await freshGoodDmg('swap-only');

          final result = await runHelper(
            target: target,
            dmg: dmg,
            swapOnly: true,
          );
          expect(result.exitCode, 0, reason: logTail());

          expect(await _versionOf(target), newVersion);
          expect(_leftoverNames(installDir), isEmpty);
        },
      );

      slowTest('the privileged child logs to stdout, never to --log', () async {
        final installDir = await freshInstall('0.0.1');
        final target = _join(installDir.path, 'Fake.app');
        final dmg = await freshGoodDmg('swap-only-log');
        // A same-user process could symlink this; the root child must not
        // append to it.
        final logPath = _join(work.path, 'swap-only-must-not-exist.log');

        final result = await runHelper(
          target: target,
          dmg: dmg,
          swapOnly: true,
          logFile: logPath,
        );
        expect(result.exitCode, 0, reason: logTail());

        expect(await _versionOf(target), newVersion);
        expect(File(logPath).existsSync(), isFalse);
        expect(result.stdout, contains('[eagly-updater]'));
        expect(result.stdout, contains('the swap finished'));
      });

      slowTest(
        'admin mode quotes the paths and leaves the app when cancelled',
        () async {
          final installDir = await freshInstall('0.0.1');
          final target = _join(installDir.path, 'Fake.app');
          final dmg = await freshGoodDmg('admin');
          final stubDir = await _directory(work, 'bin-cancel');
          final recorded = _join(work.path, 'osascript.txt');
          // Behaves like a user cancelling the password prompt.
          await _writeStub(
            stubDir,
            'osascript',
            '#!/bin/bash\n'
                'printf "%s\\n" "\$@" >"\$EAGLY_OSASCRIPT_LOG"\n'
                'exit 1\n',
          );

          final result = await runHelper(
            target: target,
            dmg: dmg,
            admin: true,
            environment: {
              'PATH': '${stubDir.path}:${Platform.environment['PATH']}',
              'EAGLY_OSASCRIPT_LOG': recorded,
            },
          );
          expect(result.exitCode, isNot(0), reason: logTail());

          expect(await _versionOf(target), '0.0.1');
          expect(_leftoverNames(installDir), isEmpty);

          final script = File(recorded).readAsStringSync();
          expect(script, contains('with administrator privileges'));
          expect(script, contains('--swap-only'));
          expect(script, contains('quoted form of "$target"'));
          expect(script, contains('quoted form of "${dmg.path}"'));

          // The parent logs the attempt; the child never wrote to --log.
          final log = File(_join(work.path, 'updater.log')).readAsStringSync();
          expect(log, contains('asking for administrator privileges'));
          expect(log, isNot(contains('the privileged helper said:')));
        },
      );

      slowTest(
        'admin mode mounts once: the privileged child really installs',
        () async {
          final installDir = await freshInstall('0.0.1');
          final target = _join(installDir.path, 'Fake.app');
          final dmg = await freshGoodDmg('admin-run');
          final stubDir = await _directory(work, 'bin-admin');
          final recorded = _join(work.path, 'osascript.txt');
          // Runs the generated AppleScript for real, minus the password prompt:
          // the child then re-mounts the image the parent had to detach.
          await _writeStub(
            stubDir,
            'osascript',
            '#!/bin/bash\n'
                'printf "%s\\n" "\$@" >"\$EAGLY_OSASCRIPT_LOG"\n'
                'script=""\n'
                'while [[ \$# -gt 0 ]]; do\n'
                '  case "\$1" in\n'
                '    -e) script="\$2"; shift 2 ;;\n'
                '    *) shift ;;\n'
                '  esac\n'
                'done\n'
                'exec /usr/bin/osascript -e '
                '"\${script% with administrator privileges}"\n',
          );

          final result = await runHelper(
            target: target,
            dmg: dmg,
            admin: true,
            environment: {
              'PATH': '${stubDir.path}:${Platform.environment['PATH']}',
              'EAGLY_OSASCRIPT_LOG': recorded,
            },
          );
          expect(result.exitCode, 0, reason: logTail());

          expect(await _versionOf(target), newVersion);
          expect(
            File(_join(target, 'Contents/Resources/marker.txt'))
                .readAsStringSync()
                .trim(),
            'new',
          );
          expect(_leftoverNames(installDir), isEmpty);
          expect(_isImageAttached(dmg.path), isFalse);
          expect(dmg.existsSync(), isFalse);
          expect(
            File(recorded).readAsStringSync(),
            contains('with administrator privileges'),
          );

          // The privileged child's stdout (it logs there instead of to --log)
          // is appended to the parent's log.
          final log = File(_join(work.path, 'updater.log')).readAsStringSync();
          expect(log, contains('the privileged helper said:'));
          expect(log, contains('the swap finished'));
        },
      );

      slowTest('a root copy is handed back to the app\'s owner', () async {
        final installDir = await freshInstall('0.0.1');
        final target = _join(installDir.path, 'Fake.app');
        final dmg = await freshGoodDmg('chown');
        final stubDir = await _directory(work, 'bin-chown');
        final chownRecord = _join(work.path, 'chown.txt');
        final owner = _ownerOf(target);

        // Pretend to be root so the script takes its chown path; the real
        // `chown` stays untouched by recording the call instead.
        await _writeStub(
          stubDir,
          'id',
          '#!/bin/bash\n'
              'if [[ "\${1:-}" == "-u" ]]; then echo 0; exit 0; fi\n'
              'exec /usr/bin/id "\$@"\n',
        );
        await _writeStub(
          stubDir,
          'chown',
          '#!/bin/bash\n'
              'printf "%s\\n" "\$*" >"\$EAGLY_CHOWN_LOG"\n'
              'exit 0\n',
        );

        final result = await runHelper(
          target: target,
          dmg: dmg,
          environment: {
            'PATH': '${stubDir.path}:${Platform.environment['PATH']}',
            'EAGLY_CHOWN_LOG': chownRecord,
          },
        );
        expect(result.exitCode, 0, reason: logTail());

        expect(await _versionOf(target), newVersion);
        expect(_ownerOf(target), owner, reason: 'owner must survive the swap');
        final chownCall = File(chownRecord).readAsStringSync().trim();
        expect(
          chownCall,
          startsWith('-R $owner '),
          reason: 'chown must get -R and the old app\'s owner',
        );
        expect(chownCall, contains('.eagly-update-'));
      });

      slowTest('retries reopening the app once after the swap', () async {
        final installDir = await freshInstall('0.0.1');
        final target = _join(installDir.path, 'Fake.app');
        final dmg = await freshGoodDmg('relaunch');
        final stubDir = await _directory(work, 'bin-relaunch');
        final openCount = _join(work.path, 'open-count.txt');

        // The first `open` fails, the second succeeds.
        await _writeStub(
          stubDir,
          'open',
          '#!/bin/bash\n'
              'count=0\n'
              'if [[ -f "\$EAGLY_OPEN_COUNT" ]]; then count="\$(cat "\$EAGLY_OPEN_COUNT")"; fi\n'
              'count=\$((count + 1))\n'
              'printf "%s\\n" "\$count" >"\$EAGLY_OPEN_COUNT"\n'
              'if [[ "\$count" -eq 1 ]]; then exit 1; fi\n'
              'exit 0\n',
        );

        final result = await runHelper(
          target: target,
          dmg: dmg,
          relaunch: true,
          environment: {
            'PATH': '${stubDir.path}:${Platform.environment['PATH']}',
            'EAGLY_OPEN_COUNT': openCount,
          },
        );
        expect(result.exitCode, 0, reason: logTail());

        expect(await _versionOf(target), newVersion);
        expect(File(openCount).readAsStringSync().trim(), '2');
        expect(logTail(), isNot(contains('could not reopen')));
      });

      slowTest('puts the old app back when both renames fail', () async {
        final installDir = await freshInstall('0.0.1');
        final target = _join(installDir.path, 'Fake.app');
        final dmg = await freshGoodDmg('mv-retry');
        final stubDir = await _directory(work, 'bin-mv-retry');
        final mvCount = _join(work.path, 'mv-count.txt');

        await _writeMvStub(stubDir, target, mvCount, failures: 2);

        final result = await runHelper(
          target: target,
          dmg: dmg,
          environment: {
            'PATH': '${stubDir.path}:${Platform.environment['PATH']}',
            'EAGLY_TARGET_PATH': target,
            'EAGLY_MV_COUNT': mvCount,
            'EAGLY_MV_FAILURES': '2',
          },
        );
        expect(result.exitCode, isNot(0), reason: logTail());

        // The swap and its inline rollback fail; the exit trap manages one
        // more attempt and that one works.
        expect(await _versionOf(target), '0.0.1');
        expect(
          File(_join(target, 'Contents/Resources/marker.txt'))
              .readAsStringSync()
              .trim(),
          'old',
        );
        expect(_leftoverNames(installDir), isEmpty);
        final log = File(_join(work.path, 'updater.log')).readAsStringSync();
        expect(log, contains('put the previous app back at $target'));
        expect(log, isNot(contains('could not put the previous app back')));
      });

      slowTest('names the old copy when the recovery fails too', () async {
        final installDir = await freshInstall('0.0.1');
        final target = _join(installDir.path, 'Fake.app');
        final dmg = await freshGoodDmg('mv-stuck');
        final stubDir = await _directory(work, 'bin-mv-stuck');
        final mvCount = _join(work.path, 'mv-stuck-count.txt');

        await _writeMvStub(stubDir, target, mvCount, failures: 99);

        final result = await runHelper(
          target: target,
          dmg: dmg,
          environment: {
            'PATH': '${stubDir.path}:${Platform.environment['PATH']}',
            'EAGLY_TARGET_PATH': target,
            'EAGLY_MV_COUNT': mvCount,
            'EAGLY_MV_FAILURES': '99',
          },
        );
        expect(result.exitCode, isNot(0), reason: logTail());

        expect(
          FileSystemEntity.typeSync(target, followLinks: false),
          FileSystemEntityType.notFound,
        );
        expect(
          _leftoverNames(installDir)
              .where((name) => name.startsWith('.eagly-old-')),
          isNotEmpty,
        );
        final log = File(_join(work.path, 'updater.log')).readAsStringSync();
        expect(
          log,
          contains(
            RegExp(
              r'could not put the previous app back; it is at .*\.eagly-old-',
            ),
          ),
        );
      });

      slowTest('a failed chown leaves the old app in place', () async {
        final installDir = await freshInstall('0.0.1');
        final target = _join(installDir.path, 'Fake.app');
        final dmg = await freshGoodDmg('chown-failure');
        final stubDir = await _directory(work, 'bin-chown-failure');

        await _writeStub(
          stubDir,
          'id',
          '#!/bin/bash\n'
              'if [[ "\${1:-}" == "-u" ]]; then echo 0; exit 0; fi\n'
              'exec /usr/bin/id "\$@"\n',
        );
        await _writeStub(stubDir, 'chown', '#!/bin/bash\nexit 1\n');

        final result = await runHelper(
          target: target,
          dmg: dmg,
          environment: {
            'PATH': '${stubDir.path}:${Platform.environment['PATH']}',
          },
        );
        expect(result.exitCode, isNot(0), reason: logTail());

        expect(await _versionOf(target), '0.0.1');
        expect(
          File(_join(target, 'Contents/Resources/marker.txt'))
              .readAsStringSync()
              .trim(),
          'old',
        );
        expect(_leftoverNames(installDir), isEmpty);
        expect(dmg.existsSync(), isTrue);
        expect(_isImageAttached(dmg.path), isFalse);
      });
    },
  );
}

/// These drive `hdiutil` and `codesign`, which are slower than a unit test's
/// 30 s budget.
void slowTest(String description, Future<void> Function() body) {
  test(description, body, timeout: const Timeout(Duration(minutes: 3)));
}

/// A `mv` that refuses to put anything at the app's path for the first
/// [failures] attempts, then behaves normally.
Future<void> _writeMvStub(
  Directory directory,
  String target,
  String countFile, {
  required int failures,
}) {
  return _writeStub(
    directory,
    'mv',
    '#!/bin/bash\n'
        'if [[ "\${2:-}" == "\$EAGLY_TARGET_PATH" ]]; then\n'
        '  count=0\n'
        '  if [[ -f "\$EAGLY_MV_COUNT" ]]; then count="\$(cat "\$EAGLY_MV_COUNT")"; fi\n'
        '  count=\$((count + 1))\n'
        '  printf "%s\\n" "\$count" >"\$EAGLY_MV_COUNT"\n'
        '  if [[ "\$count" -le \$EAGLY_MV_FAILURES ]]; then\n'
        '    printf "mv: simulated failure\\n" >&2\n'
        '    exit 1\n'
        '  fi\n'
        'fi\n'
        'exec /bin/mv "\$@"\n',
  );
}

Future<void> _writeStub(
  Directory directory,
  String name,
  String contents,
) async {
  final file = File(_join(directory.path, name));
  await file.writeAsString(contents);
  await Process.run('chmod', ['700', file.path]);
}

String _ownerOf(String path) {
  final result = Process.runSync('/usr/bin/stat', ['-f', '%u:%g', path]);
  return (result.stdout as String).trim();
}

String _join(String parent, String child) {
  return '$parent${Platform.pathSeparator}$child';
}

Future<Directory> _directory(Directory parent, String name) async {
  final directory = Directory(_join(parent.path, name));
  await directory.create(recursive: true);
  return directory;
}

/// Builds a minimal, real `.app`: an Info.plist, a marker file and a Mach-O
/// executable (`/usr/bin/true`, re-signed) so `codesign` accepts the bundle.
Future<String> _buildApp({
  required Directory parent,
  required String version,
  required String marker,
  required String bundleId,
}) async {
  final app = _join(parent.path, 'Fake.app');
  final macOs = Directory(_join(app, 'Contents/MacOS'));
  final resources = Directory(_join(app, 'Contents/Resources'));
  await macOs.create(recursive: true);
  await resources.create(recursive: true);

  await File('/usr/bin/true').copy(_join(macOs.path, 'Fake'));
  await File(_join(resources.path, 'marker.txt')).writeAsString('$marker\n');
  await File(_join(app, 'Contents/Info.plist')).writeAsString('''
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>$bundleId</string>
  <key>CFBundleShortVersionString</key><string>$version</string>
  <key>CFBundleExecutable</key><string>Fake</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleName</key><string>Fake</string>
</dict>
</plist>
''');

  await _run('codesign', ['--force', '--deep', '--sign', '-', app]);
  await _run('codesign', ['--verify', '--deep', '--strict', app]);
  return app;
}

Future<File> _createDmg(Directory work, String appPath, String fileName) async {
  final source = await _directory(
    work,
    'dmg-source-${fileName.replaceAll('.', '-')}',
  );
  await _run('ditto', [appPath, _join(source.path, 'Fake.app')]);
  final dmg = File(_join(work.path, fileName));
  await _run('hdiutil', [
    'create',
    '-volname',
    'Eagly',
    '-srcfolder',
    source.path,
    '-ov',
    '-format',
    'UDZO',
    dmg.path,
  ]);
  return dmg;
}

Future<ProcessResult> _run(String executable, List<String> arguments) async {
  final result = await Process.run(executable, arguments);
  if (result.exitCode != 0) {
    throw StateError(
      '$executable ${arguments.join(' ')} failed (${result.exitCode}): '
      '${result.stdout}\n${result.stderr}',
    );
  }
  return result;
}

Future<String> _versionOf(String appPath) async {
  final result = await Process.run('/usr/libexec/PlistBuddy', [
    '-c',
    'Print :CFBundleShortVersionString',
    _join(appPath, 'Contents/Info.plist'),
  ]);
  return (result.stdout as String).trim();
}

List<String> _leftoverNames(Directory directory) {
  return directory
      .listSync()
      .map((entity) => entity.path.split('/').last)
      .where((name) => name.startsWith('.eagly'))
      .toList();
}

bool _isImageAttached(String dmgPath) {
  final info = Process.runSync(
    'hdiutil',
    ['info'],
    stdoutEncoding: utf8,
    stderrEncoding: utf8,
  );
  expect(info.exitCode, 0, reason: 'hdiutil info failed: ${info.stderr}');
  return (info.stdout as String).contains(dmgPath);
}
