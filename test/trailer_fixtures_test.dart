import 'dart:io';

import 'package:eagly/features/logs/data/models/log_entry.dart';
import 'package:eagly/trailer/trailer_devices.dart';
import 'package:eagly/trailer/trailer_ios_crash_report_service.dart';
import 'package:eagly/trailer/trailer_ios_device_service.dart';
import 'package:eagly/trailer/trailer_ios_log_service.dart';
import 'package:flutter_test/flutter_test.dart';

/// Trailer mode exists to make videos and screenshots without anyone's
/// details in them, so its invented data is checked for the shapes personal
/// details take. A hit here means something real was pasted in.
void main() {
  final sources = {
    for (final file in Directory('lib/trailer').listSync().whereType<File>())
      file.path: file.readAsStringSync(),
  };

  group('trailer data has nothing personal', () {
    final patterns = <String, RegExp>{
      // Only the demo app's own domain.
      'email address': RegExp(r'[\w.+-]+@(?!kettle\.app\b)[\w-]+\.[\w.]+'),
      // Phone numbers and card or account numbers.
      'long number': RegExp(r'(?<![\w.])\+?\d[\d -]{8,}\d(?![\w.])'),
      'IPv4 address': RegExp(r'\b(?!203\.0\.113\.)\d{1,3}(\.\d{1,3}){3}\b'),
      'MAC address': RegExp(r'\b[0-9A-Fa-f]{2}([:-][0-9A-Fa-f]{2}){5}\b'),
      // A device named after its owner: "Sam's iPhone".
      'owner-named device': RegExp(
        r"\w+['’]s (iPhone|iPad|Mac|Pixel|Galaxy|phone)",
      ),
      'home folder path': RegExp(r'/(Users|home)/\w+'),
    };
    for (final entry in patterns.entries) {
      test('no ${entry.key}', () {
        final hits = [
          for (final source in sources.entries)
            for (final match in entry.value.allMatches(source.value))
              '${source.key}: ${match[0]}',
        ];
        expect(hits, isEmpty);
      });
    }

    test('the only UDID is the invented one', () {
      final udid = RegExp(r'\b[0-9A-F]{8}-[0-9A-F]{16}\b|\b[0-9a-f]{40}\b');
      final hits = {
        for (final source in sources.values)
          for (final match in udid.allMatches(source)) match[0]!,
      };
      expect(hits, {TrailerDevices.iphoneUdid});
    });
  });

  test('the stand-in iPhone is the only iPhone listed', () async {
    final service = TrailerIosDeviceService();
    expect(await service.listDeviceIds(), [TrailerDevices.iphoneUdid]);
    final info = await service.describeDevice(TrailerDevices.iphoneUdid);
    expect(info.isAvailable, isTrue);
  });

  test('the log stream parses into tagged entries at every level', () async {
    final session = TrailerIosLogService().startSyslog(
      deviceId: TrailerDevices.iphoneUdid,
      processName: 'iPhone',
    );
    final entries = <LogEntry>[];
    final sub = session.stream.listen(entries.add);
    await Future<void>.delayed(const Duration(seconds: 12));
    await sub.cancel();
    await session.stop();

    final kettle = entries.where((e) => e.packageName == 'Kettle').toList();
    expect(kettle.map((e) => e.tag), containsAll(['Payments', 'Checkout']));
    expect(
      kettle.map((e) => e.message),
      contains('Transaction failed — ORD-4821: INSUFFICIENT_FUNDS'),
    );
    expect(entries.map((e) => e.packageName), contains('SpringBoard'));
  }, timeout: const Timeout(Duration(seconds: 30)));

  test('three crash reports, newest first', () async {
    final result = await TrailerIosCrashReportService().pullReports(
      TrailerDevices.iphoneUdid,
    );
    addTearDown(() => result.outputDir.delete(recursive: true));
    expect(result.reports.map((r) => r.processName), [
      'Kettle',
      'JetsamEvent',
      'Kettle',
    ]);
  });
}
