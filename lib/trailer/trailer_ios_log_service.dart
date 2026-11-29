import 'dart:async';
import 'dart:math';

import '../features/logs/data/models/log_entry.dart';
import '../features/logs/services/log_parsers/ios_syslog_parser.dart';
import '../features/logs/services/log_parsers/log_line_parser.dart';
import '../services/ios/ios_log_service.dart';
import '../services/tools/tool_process_runner.dart';
import 'trailer_marker.dart';
import 'trailer_script.dart';

/// A live-looking syslog for the stand-in iPhone: [kettleStory] on a loop,
/// with [systemChatter] between its lines. Lines are written the way
/// `idevicesyslog` prints them and go through the real [IosSyslogParser], so
/// they look exactly like a real device's.
///
/// Timing comes from a fixed seed, so every take paces the same.
class TrailerIosLogService implements IosLogService {
  TrailerIosLogService() {
    noteStandIn('IosLogService');
  }

  static const _kettlePid = 812;
  static const _firstOrder = 4821;

  @override
  ToolStreamSession<LogEntry> startSyslog({
    required String deviceId,
    required String processName,
  }) {
    final random = Random(7);
    final pids = <String, int>{};
    var storyIndex = 0;
    var chatterIndex = 0;
    var order = _firstOrder;
    Timer? timer;

    late final StreamController<String> records;

    String record(TrailerLine line) {
      final pid = line.process == 'Kettle'
          ? _kettlePid
          : pids.putIfAbsent(line.process, () => 90 + pids.length * 37);
      final label = line.category == null
          ? line.process
          : '${line.process}(${line.category})';
      final message = line.message.replaceAll('{o}', 'ORD-$order');
      return '${_stamp(DateTime.now())} $label[$pid] '
          '<${line.level.label}>: $message';
    }

    void tick() {
      // Two or three chatter lines, then the next line of the story.
      final chatter = 1 + random.nextInt(3);
      for (var i = 0; i < chatter; i++) {
        records.add(
          record(systemChatter[chatterIndex++ % systemChatter.length]),
        );
      }
      records.add(record(kettleStory[storyIndex]));
      storyIndex++;
      if (storyIndex == kettleStory.length) {
        storyIndex = 0;
        order++;
      }
      timer = Timer(Duration(milliseconds: 380 + random.nextInt(420)), tick);
    }

    records = StreamController<String>(
      onListen: () => timer = Timer(const Duration(milliseconds: 300), tick),
      onCancel: () => timer?.cancel(),
    );

    final entries = parseLogRecords(records.stream, IosSyslogParser());
    return ToolStreamSession<LogEntry>(
      stream: entries,
      onStop: () async {
        timer?.cancel();
        await records.close();
      },
    );
  }

  static const _months = [
    'Jan',
    'Feb',
    'Mar',
    'Apr',
    'May',
    'Jun',
    'Jul',
    'Aug',
    'Sep',
    'Oct',
    'Nov',
    'Dec',
  ];

  /// `Nov 29 10:00:01.123456`, as `idevicesyslog` prints it.
  static String _stamp(DateTime t) {
    String two(int v) => v.toString().padLeft(2, '0');
    final micros = (t.millisecond * 1000 + t.microsecond).toString().padLeft(
      6,
      '0',
    );
    return '${_months[t.month - 1]} ${t.day.toString().padLeft(2)} '
        '${two(t.hour)}:${two(t.minute)}:${two(t.second)}.$micros';
  }
}
