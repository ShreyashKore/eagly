import 'dart:async';

import 'package:flutter_rust_bridge/flutter_rust_bridge.dart';

import '../../features/app_log/app_logger.dart';
import '../../features/logs/data/models/log_entry.dart';
import '../../features/logs/services/log_parsers/ios_syslog_parser.dart';
import '../../features/logs/services/log_parsers/log_line_parser.dart';
import '../../src/rust/api/ios.dart' as rust;
import '../../utils/log_entry_utils.dart';
import '../tools/tool_process_runner.dart';
import 'ios_log_service.dart';

/// [IosLogService] backed by the `idevice` crate's `os_trace_relay` client.
///
/// Rust emits one string per relay record — a whole message, embedded newlines
/// included, formatted into the line `idevicesyslog` prints — and the same
/// [IosSyslogParser] turns them into [LogEntry]s for both backends, via
/// [parseLogRecords] rather than the CLI's line-by-line [parseLogLines]. The
/// parser (`\M-` meta-escapes, header parsing) is well tested, so moving it
/// across the bridge would buy nothing and risk a lot.
class RustIosLogService implements IosLogService {
  static int _nextSessionId = 0;

  final AppLogger _logger = AppLogger(source: 'RustIosLogService');

  @override
  ToolStreamSession<LogEntry> startSyslog({
    required String deviceId,
    required String processName,
  }) {
    // Rust keys its cancellation registry by this id rather than by UDID, so
    // that two tabs on one device stop independently.
    final sessionId = '$deviceId-${_nextSessionId++}';

    late final StreamController<LogEntry> controller;
    StreamSubscription<LogEntry>? subscription;
    var stopped = false;
    var ended = false;

    Future<void> stop() async {
      if (stopped) return;
      stopped = true;
      await subscription?.cancel();
      // Cancelling the Dart subscription alone does not stop the Rust task —
      // flutter_rust_bridge does not propagate cancellation — so the tokio task
      // and its lockdown session leak without this. Only for a stream that was
      // started and is still live: Rust keeps a stop with no start to claim it.
      if (subscription != null && !ended) {
        await rust.stopIosSyslog(sessionId: sessionId);
      }
    }

    controller = StreamController<LogEntry>(
      onListen: () {
        _logger.info('Starting iOS syslog stream for $processName');
        subscription =
            parseLogRecords(
              // Rust sends records in batches, in order: one bridge message
              // per record kept the main thread busy enough to hang the app
              // on a busy iPhone (Sentry FLUTTER-AR).
              rust
                  .startIosSyslog(udid: deviceId, sessionId: sessionId)
                  .expand((records) => records),
              IosSyslogParser(),
            ).listen(
              controller.add,
              onError: (Object error) {
                // Connecting failed (locked, gone): Rust sends the reason
                // through the stream as an `AnyhowException`.
                final reason = error is AnyhowException
                    ? error.message
                    : '$error';
                _logger.error(
                  'iOS syslog stream failed for $processName',
                  detail: reason,
                );
                controller.add(
                  LogEntryUtils.buildToolError(
                    message: 'idevice syslog error: $reason',
                    tag: 'idevice',
                    processName: processName,
                  ),
                );
              },
              onDone: () async {
                // The Rust task has already dropped its registry entry.
                ended = true;
                _logger.info('iOS syslog stream ended for $processName');
                await stop();
                await controller.close();
              },
            );
      },
      onCancel: stop,
    );

    return ToolStreamSession(stream: controller.stream, onStop: stop);
  }
}
