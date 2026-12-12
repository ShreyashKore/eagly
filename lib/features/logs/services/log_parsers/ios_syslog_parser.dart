import 'dart:convert';

import '../../../../data/device.dart';
import '../../data/models/log_entry.dart';
import '../../data/models/log_level.dart';
import 'log_line_parser.dart';
import '../../../../utils/timestamp_utils.dart';

/// Parses `idevicesyslog` output into [LogEntry] objects.
///
/// The Rust relay writes the same lines with the emitting thread's ID after
/// the pid, `process[pid:tid]` as NSLog does; `idevicesyslog` has none.
///
/// iOS syslog entries can span multiple lines: a header line carries the
/// timestamp, process, pid and level, and any following non-header lines are
/// continuations of the same message, so an entry is only known to be complete
/// when the next header arrives — see [LogLineParser].
class IosSyslogParser({DateTime Function()? now}) implements LogLineParser {
  this : _now = now ?? DateTime.now;

  /// Status lines `idevicesyslog` prints itself — `[connected:<udid>]` when it
  /// attaches and `[disconnected:<udid>]` if the device drops mid-stream.
  static final RegExp _toolStatusPattern = RegExp(
    r'^\[(?:dis)?connected:[^\]]*\]$',
  );

  /// Groups: 1 the timestamp to the second, 2 its fraction, 3 the process
  /// label, 4 pid, 5 tid (Rust relay only), 6 level, 7 the message.
  static final RegExp _headerPattern = RegExp(
    r'^([A-Z][a-z]{2}\s+\d{1,2}\s+\d\d:\d\d:\d\d)(?:\.(\d+))?\s+(.+?)\[(\d+)(?::(\d+))?\]\s+<([^>]+)>:\s?(.*)$',
  );

  static final RegExp _secondsPattern = RegExp(
    r'^([A-Z][a-z]{2})\s+(\d{1,2})\s+(\d\d):(\d\d):(\d\d)$',
  );

  static const Map<String, int> _monthNumbers = {
    'Jan': 1,
    'Feb': 2,
    'Mar': 3,
    'Apr': 4,
    'May': 5,
    'Jun': 6,
    'Jul': 7,
    'Aug': 8,
    'Sep': 9,
    'Oct': 10,
    'Nov': 11,
    'Dec': 12,
  };

  final DateTime Function() _now;
  _IosSyslogEntryBuilder? _currentEntry;

  /// The last header's time to the second, as read and as normalised. A busy
  /// device logs thousands of entries a second, all sharing it, and
  /// normalising goes through a local [DateTime] — too slow to repeat for
  /// each (Sentry FLUTTER-AR).
  String? _lastRawSeconds;
  String? _lastNormalizedSeconds;

  /// The header of the entry [flush] last handed over, for continuation lines
  /// that turn up after it. Cleared by the next header.
  _IosSyslogEntryBuilder? _flushedHeader;

  @override
  List<LogEntry> addLine(String line) {
    // Not a device line: it ends the entry before it rather than being taken
    // as one of its continuation lines, and is dropped.
    if (line.startsWith('[') && _toolStatusPattern.hasMatch(line)) {
      final previousEntry = _currentEntry?.build();
      _currentEntry = null;
      _flushedHeader = null;
      return [?previousEntry];
    }

    final normalizedLine = _decodeMetaEscapes(line);
    final parsedHeader = _tryParseHeader(normalizedLine);
    if (parsedHeader != null) {
      final previousEntry = _currentEntry?.build();
      _currentEntry = parsedHeader;
      _flushedHeader = null;
      return [?previousEntry];
    }

    final entry = _currentEntry ??= _flushedHeader?.resumed();
    entry?.appendContinuation(normalizedLine);
    return const [];
  }

  /// A syslog entry has no end marker: the header line already carries the
  /// first line of the message, and any continuation is only extra.
  @override
  PendingEntryStatus get pendingEntryStatus => _currentEntry == null
      ? PendingEntryStatus.none
      : PendingEntryStatus.complete;

  @override
  LogEntry? flush() {
    final entry = _currentEntry;
    if (entry == null) return null;
    _currentEntry = null;
    _flushedHeader = entry;
    return entry.build();
  }

  _IosSyslogEntryBuilder? _tryParseHeader(String line) {
    final match = _headerPattern.firstMatch(line);
    if (match == null) return null;

    final timestamp = _normalizeTimestamp(match.group(1)!, match.group(2));
    if (timestamp == null) return null;

    return _IosSyslogEntryBuilder(
      timestamp: timestamp,
      processLabel: match.group(3)!.trim(),
      pid: match.group(4)!,
      // idevicesyslog prints no thread ID: '0' marks it missing.
      tid: match.group(5) ?? '0',
      level: LogLevel.normalizeIosStoredLevel(match.group(6)!),
      message: match.group(7) ?? '',
    );
  }

  /// `Nov 15 14:03:07` + `250117` → `2026-11-15 14:03:07.250`, in the current
  /// year; null for a month that isn't one.
  String? _normalizeTimestamp(String rawSeconds, String? fraction) {
    if (rawSeconds != _lastRawSeconds) {
      _lastRawSeconds = rawSeconds;
      _lastNormalizedSeconds = _normalizeSeconds(rawSeconds);
    }
    final seconds = _lastNormalizedSeconds;
    if (seconds == null) return null;
    // The first three digits are the milliseconds; the rest is dropped.
    final millis = switch (fraction?.length ?? 0) {
      0 => '000',
      < 3 => fraction!.padRight(3, '0'),
      3 => fraction!,
      _ => fraction!.substring(0, 3),
    };
    return '$seconds.$millis';
  }

  /// Through a local [DateTime], which normalises what a calendar can't hold,
  /// such as a time in a DST gap.
  String? _normalizeSeconds(String rawSeconds) {
    final match = _secondsPattern.firstMatch(rawSeconds);
    if (match == null) return null;
    final month = _monthNumbers[match.group(1)!];
    if (month == null) return null;

    final timestamp = DateTime(
      _now().year,
      month,
      int.parse(match.group(2)!),
      int.parse(match.group(3)!),
      int.parse(match.group(4)!),
      int.parse(match.group(5)!),
    );
    return formatDateTime(timestamp, precision: TimePrecision.second);
  }

  /// Temporary workaround to decode special characters
  static String _decodeMetaEscapes(String line) {
    if (!line.contains(r'\M')) {
      return line;
    }

    final bytes = <int>[];
    var changed = false;
    var index = 0;

    while (index < line.length) {
      if (line.startsWith(r'\M', index)) {
        final decoded = _decodeMetaEscapeToken(line, index);
        if (decoded != null) {
          bytes.add(decoded.byte);
          index = decoded.nextIndex;
          changed = true;
          continue;
        }
      }

      final codeUnit = line.codeUnitAt(index);
      if (codeUnit > 0x7f) {
        return line;
      }
      bytes.add(codeUnit);
      index += 1;
    }

    if (!changed) {
      return line;
    }

    try {
      return utf8.decode(bytes);
    } catch (_) {
      return line;
    }
  }

  static _DecodedMetaEscape? _decodeMetaEscapeToken(String line, int index) {
    var current = index + 2;
    if (current >= line.length) {
      return null;
    }

    if (line.codeUnitAt(current) == 0x2d) {
      current += 1;
      if (current >= line.length) {
        return null;
      }
    }

    if (line.codeUnitAt(current) == 0x5e) {
      if (current + 1 >= line.length) {
        return null;
      }
      final control = line.codeUnitAt(current + 1);
      return _DecodedMetaEscape(0x80 | (control & 0x1f), current + 2);
    }

    return _DecodedMetaEscape(0x80 | line.codeUnitAt(current), current + 1);
  }
}

class const _DecodedMetaEscape(final int byte, final int nextIndex);

class _IosSyslogEntryBuilder {
  new({
    required this.timestamp,
    required this.processLabel,
    required this.pid,
    required this.tid,
    required this.level,
    required String message,
  }) : _message = StringBuffer(message),
       isResumed = false;

  /// Carries on [flushed] under its header, for continuation lines that
  /// arrived after it was flushed; the message starts empty.
  new _resumed(_IosSyslogEntryBuilder flushed)
    : timestamp = flushed.timestamp,
      processLabel = flushed.processLabel,
      pid = flushed.pid,
      tid = flushed.tid,
      level = flushed.level,
      _message = StringBuffer(),
      isResumed = true;

  final String timestamp;
  final String processLabel;
  final String pid;
  final String tid;
  final String level;
  final StringBuffer _message;
  final bool isResumed;
  var _hasContinuation = false;

  _IosSyslogEntryBuilder resumed() => _IosSyslogEntryBuilder._resumed(this);

  void appendContinuation(String line) {
    // A resumed entry's first line opens the message instead of following
    // the header's text.
    if (!isResumed || _hasContinuation) _message.writeln();
    _message.write(line);
    _hasContinuation = true;
  }

  /// Returns null for a resumed entry holding nothing but blank lines, which
  /// would otherwise show as an empty row.
  LogEntry? build() {
    if (isResumed && _message.toString().trim().isEmpty) return null;

    // idevicesyslog line format (group 2 of the header pattern):
    //   <processName>[(<variant>)]*(<category>)
    // Examples:
    //   "Runner (R14)(CoreFoundation)" → process: "Runner",        category: "CoreFoundation"
    //   "runningboardd(RunningBoard)"  → process: "runningboardd", category: "RunningBoard"
    //   "AssetCacheLocatorService"     → process: "AssetCacheLoc…", category: falls back to full label
    final processName = _compactProcessName(processLabel);
    final tag = _extractCategory(processLabel) ?? processLabel;
    return LogEntry(
      timestamp: timestamp,
      pid: pid,
      tid: tid,
      level: level,
      tag: tag,
      message: _message.toString(),
      packageName: processName,
      processName: processLabel,
      platform: DevicePlatform.ios,
    );
  }

  // Returns the text inside the last (...) group of rawLabel, which iOS uses
  // as the subsystem/category (e.g. "CoreFoundation", "RunningBoard").
  static final RegExp _categoryPattern = RegExp(r'\(([^)]+)\)\s*$');

  String? _extractCategory(String rawLabel) {
    final match = _categoryPattern.firstMatch(rawLabel.trim());
    return match?.group(1);
  }

  // Returns everything before the first '(' (trimmed), which is the bare
  // process name (e.g. "Runner", "runningboardd"). Falls back to the full
  // label when nothing precedes the first parenthesis.
  String _compactProcessName(String rawLabel) {
    final separatorIndex = rawLabel.indexOf('(');
    final compact = separatorIndex < 0
        ? rawLabel.trim()
        : rawLabel.substring(0, separatorIndex).trim();
    return compact.isEmpty ? rawLabel.trim() : compact;
  }
}
