import 'dart:convert';
import 'dart:io';

import '../features/app_log/app_logger.dart';
import '../services/ios/ios_crash_report_service.dart';
import 'trailer_devices.dart';
import 'trailer_marker.dart';

/// Three invented crash reports for the stand-in iPhone, written as `.ips`
/// files to a temp directory the way the real services leave them, and read
/// back with the real [collectCrashReports].
class TrailerIosCrashReportService implements IosCrashReportService {
  TrailerIosCrashReportService() {
    noteStandIn('IosCrashReportService');
  }

  final _logger = AppLogger(source: 'TrailerIosCrashReportService');

  @override
  Future<CrashReportPullResult> pullReports(String deviceId) async {
    final dir = await Directory.systemTemp.createTemp('eagly-trailer-crashes-');
    final now = DateTime.now();
    final reports = [
      (
        name: 'Kettle',
        bugType: '309',
        at: now.subtract(const Duration(minutes: 12)),
        body: _appCrash,
      ),
      (
        name: 'JetsamEvent',
        bugType: '298',
        at: now.subtract(const Duration(minutes: 47)),
        body: _jetsam,
      ),
      (
        name: 'Kettle',
        bugType: '309',
        at: now.subtract(const Duration(days: 1, hours: 2)),
        body: _appCrash,
      ),
    ];
    for (final report in reports) {
      final file = File(
        '${dir.path}/${report.name}-${_fileStamp(report.at)}.ips',
      );
      final header = {
        'app_name': report.name,
        'timestamp': _appleStamp(report.at),
        'bug_type': report.bugType,
        'os_version':
            'iPhone OS ${TrailerDevices.iosVersion} (${TrailerDevices.iosBuild})',
        'name': report.name,
      };
      await file.writeAsString(
        '${jsonEncode(header)}\n'
        '${const JsonEncoder.withIndent('  ').convert(report.body)}\n',
      );
    }
    return CrashReportPullResult(
      reports: await collectCrashReports(dir, _logger),
      outputDir: dir,
    );
  }

  static String _two(int v) => v.toString().padLeft(2, '0');

  static String _fileStamp(DateTime t) =>
      '${t.year}-${_two(t.month)}-${_two(t.day)}-'
      '${_two(t.hour)}${_two(t.minute)}${_two(t.second)}';

  static String _appleStamp(DateTime t) {
    final offset = t.timeZoneOffset;
    final sign = offset.isNegative ? '-' : '+';
    final minutes = offset.inMinutes.abs();
    return '${t.year}-${_two(t.month)}-${_two(t.day)} '
        '${_two(t.hour)}:${_two(t.minute)}:${_two(t.second)}.00 '
        '$sign${_two(minutes ~/ 60)}${_two(minutes % 60)}';
  }

  static const _appCrash = {
    'procName': 'Kettle',
    'bundleInfo': {
      'CFBundleIdentifier': 'com.kettle.shop',
      'CFBundleShortVersionString': '4.2.1',
    },
    'modelCode': TrailerDevices.iphoneProductType,
    'exception': {
      'type': 'EXC_BREAKPOINT',
      'signal': 'SIGTRAP',
      'codes': '0x0000000000000001, 0x00000001a0c5e3b4',
    },
    'termination': {
      'namespace': 'SIGNAL',
      'indicator': 'Trace/BPT trap: 5',
      'byProc': 'exc handler',
    },
    'faultingThread': 0,
    'threads': [
      {
        'triggered': true,
        'queue': 'com.apple.main-thread',
        'frames': [
          {'symbol': 'PaymentSheet.confirm(order:)', 'imageIndex': 0},
          {'symbol': 'CheckoutViewModel.pay()', 'imageIndex': 0},
          {'symbol': 'closure #1 in CheckoutView.body.getter', 'imageIndex': 0},
          {'symbol': 'UIApplicationMain', 'imageIndex': 1},
          {'symbol': 'main', 'imageIndex': 0},
        ],
      },
    ],
    'usedImages': [
      {'name': 'Kettle', 'arch': 'arm64'},
      {'name': 'UIKitCore', 'arch': 'arm64e'},
    ],
  };

  static const _jetsam = {
    'product': TrailerDevices.iphoneProductType,
    'largestProcess': 'Kettle',
    'memoryStatus': {'pageSize': 16384, 'compressorSize': 48211},
    'processes': [
      {'name': 'Kettle', 'rpages': 61440, 'reason': 'per-process-limit'},
      {'name': 'SpringBoard', 'rpages': 18022},
      {'name': 'backboardd', 'rpages': 4410},
    ],
  };
}
