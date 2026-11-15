import 'dart:async';
import 'dart:math' as math;

import 'package:collection/collection.dart';
import 'package:eagly/features/logs/data/models/recent_fliter_values.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:sentry_flutter/sentry_flutter.dart';
import 'package:super_sliver_list/super_sliver_list.dart';

import '../../data/device.dart';
import '../../services/app_breadcrumbs.dart';
import 'data/models/log_column.dart';
import 'data/models/log_entry.dart';
import 'data/models/log_filters.dart';
import 'data/models/log_framework.dart';
import 'data/models/log_level.dart';
import 'data/models/log_tab_settings.dart';
import 'services/app_restart_detector.dart';
import 'services/filter_utils.dart';
import 'services/log_display_list.dart';
import 'services/pid_package_index.dart';
import 'services/log_file_service.dart';
import '../../session/device_session_controller.dart';
import '../../session/feature_controller.dart';
import '../../utils/log_buffer.dart';
import '../../utils/log_entry_utils.dart';
import '../../utils/text_search_pattern.dart';
import 'presentation/components/log_filter_controller.dart';
import 'services/search_utils.dart';

enum LogcatState { stopped, running, paused }

/// Per-device logging feature: captures logcat / syslog, buffers + filters +
/// searches log entries, and manages row selection / copy / export. Holds no
/// device-selection or mirror state.
class LogController(super.session, {required LogTabSettings initialSettings})
    extends FeatureController {
  /// Upper bound for entries waiting for the next UI flush.  A full queue is
  /// flushed as one batch rather than appending the next entry immediately:
  /// immediate appends notify and rebuild the viewer once per log line.
  @visibleForTesting
  static int maxPendingLogs = 10000;

  /// Number of automatic recovery cycles attempted before the warning banner
  /// is surfaced for manual intervention.
  static const int _maxAutoRecoveryAttempts = 2;

  /// How long the live stream may go without emitting anything before the
  /// watchdog actively probes the device for liveness (Android only).
  @visibleForTesting
  static Duration streamStallThreshold = const Duration(seconds: 30);

  /// Watchdog poll interval while a tab is actively capturing.
  @visibleForTesting
  static Duration watchdogInterval = const Duration(seconds: 10);

  /// Delay before an automatic recovery attempt re-probes / re-attaches.
  @visibleForTesting
  static Duration recoveryBackoff = const Duration(seconds: 2);

  this
    : _settings = initialSettings,
      _logsBuffer = LogBuffer<LogEntry>(
        baseCapacity: initialSettings.logLinesLimit,
      ) {
    final initialState = LogFilters.empty(selectedLogLevel);
    final suggestions = LogFilterSuggestions(
      recentMessageFilters: () => _recentFilters.message,
      recentPackageFilters: () => _recentFilters.package,
      knownPackageFilters: () => knownPackageFilters,
      recentPidTidFilters: () => _recentFilters.pidTid,
      recentTagFilters: () => _recentFilters.tag,
    );
    filter = LogFilterController(
      initialState: initialState,
      suggestions: suggestions,
      onStateChanged: _applyFilterConfig,
      isIos: isIosLogContext,
    );
    _syncLogBufferFilter();
    _displayRows.collapse = initialSettings.collapseRepeats;
    _pidPackageUpdatesSub = service.pidToPackageUpdates.listen(
      _learnRefreshedPidPackages,
    );
    onCreated?.call(this);
  }

  /// Called with every new controller. Null in the shipped app; trailer mode
  /// (`lib/main_trailer.dart`) sets it to arrange filters and columns for a
  /// shot without typing into the window.
  static void Function(LogController controller)? onCreated;

  /// Whether [dispose] has run.
  bool get isDisposed => _disposed;

  /// Creates a controller pre-loaded with [entries] from a log file.
  /// Live capture, clear, and start/stop are disabled.
  factory imported(
    DeviceSessionController session, {
    required LogTabSettings initialSettings,
  }) {
    final ctrl = LogController(session, initialSettings: initialSettings);
    ctrl._isImported = true;
    return ctrl;
  }

  final ScrollController scrollController = ScrollController();

  /// Item-level control of the log list, which measures rows lazily and only
  /// estimates the rest — so it can scroll to a row exactly where
  /// [scrollController] can only aim at an estimated offset. See
  /// [_followTail].
  final ListController listController = ListController();

  /// Focus for the filter row's search field, so ⌘F can jump into it.
  final FocusNode searchFocusNode = FocusNode();

  /// The filter bar's pills, focus and debounce. It emits updated
  /// [LogFilters] state through [_applyFilterConfig].
  late final LogFilterController filter;

  LogBuffer<LogEntry> _logsBuffer;

  /// Entries waiting for the next flush; never more than [maxPendingLogs].
  /// A flush takes the list and starts a new one rather than copying it.
  var _pendingLogs = <LogEntry>[];
  final StreamController<List<LogEntry>> _appended = StreamController.broadcast(
    sync: true,
  );

  /// pid→package learned from entries that arrived with a resolved package, so
  /// a package filter still matches the entries whose mapping was missing.
  late final PidPackageIndex _pidPackages = PidPackageIndex(
    fallback: service.getProcessNameFromPid,
  );

  /// Marks an Android app's process coming back under a new pid; see
  /// [AppRestartDetector]. iOS lines pass through it untouched.
  late final AppRestartDetector _restarts = AppRestartDetector(
    packageForPid: _pidPackages.packageForPid,
  );

  /// Bumped only when a newly learned pid→package mapping could change what the
  /// *active* package filter matches. Folded into the filter signature so the
  /// filtered list is rebuilt then — and, crucially, not on every unrelated
  /// mapping: a fresh stream learns hundreds of PIDs, and rebuilding a 50k
  /// buffer for each of them would cost a full rescan per frame.
  int _packageIndexRelevance = 0;

  /// Set when a learned mapping left the buffer's retention flags stale.
  /// Re-flagging rescans every stored entry, so it waits for the next append
  /// rather than running once per learned PID.
  bool _logBufferFilterDirty = false;

  /// PIDs [_requestPackageForUnknownPid] has already asked about. One refresh
  /// per PID: if that didn't resolve it — the process exited first, or the
  /// device's `ps` can't list it (older Androids reject `-A`) — asking again
  /// would only repeat the same `ps -A` every second for as long as it logs.
  final Set<String> _pidsAskedToResolve = {};

  StreamSubscription<LogEntry>? _logSub;
  StreamSubscription<Map<String, String>>? _pidPackageUpdatesSub;
  Timer? _flushTimer;
  Timer? _filterSaveDebounceTimer;
  Timer? _inlineSearchDebounce;
  Timer? _watchdogTimer;
  Timer? _recoveryTimer;

  /// Set while a [_notify] is queued for the end of the current frame.
  bool _notifyScheduled = false;

  var logcatState = LogcatState.stopped;

  final RecentFilterValues _recentFilters = RecentFilterValues();
  List<String> _knownPackageFilters = const [];
  int _knownPackageFingerprintLength = -1;
  int? _knownPackageFingerprintFirstId;
  int? _knownPackageFingerprintLastId;

  var _searchBarVisible = false;
  var _inlineSearch = const TextSearchConfig();
  var _appliedInlineSearch = const TextSearchConfig();
  var _searchCurrentMatchIndex = 0;
  String? _selectedSearchText;
  var _rowSelectionMode = false;
  final Set<int> _selectedRowIndices = <int>{};
  int? _rowSelectionAnchorIndex;

  var _editingLogLinesLimit = false;
  var _logsMemoryBytes = 0;
  var _pendingLogsMemoryBytes = 0;
  var _logViewerRevision = 0;

  var _disposed = false;
  var _activated = false;
  var _isImported = false;

  /// Wall-clock time of the last entry received from the live stream. Drives
  /// the stall watchdog.
  DateTime? _lastStreamActivityAt;

  /// True when the live stream was lost and could not be resumed automatically;
  /// drives the warning banner.
  var _liveStreamInterrupted = false;

  /// True while an automatic recovery cycle is in flight.
  var _recovering = false;
  var _recoveryAttempts = 0;
  var _probeInFlight = false;
  String? _interruptionMessage;
  String? _importedFileName;
  LogTabSettings _settings;

  List<LogEntry>? _cachedFilteredLogs;

  /// [filteredLogs] as the list draws it, repeats folded; see [displayRows].
  final LogDisplayList _displayRows = LogDisplayList();
  List<int>? _cachedSearchMatchRows;
  List<int>? _smRowsSource;
  int _smRowsRevision = -1;
  String _lastAppliedFilterSignature = '';
  LogLevel _lastLogLevel = LogLevel.verbose;

  /// The filter configuration currently applied to the log buffer. The level is
  /// tracked separately in [_settings]; only the term lists here drive matching.
  LogFilters _appliedFilters = LogFilters.empty(LogLevel.verbose);

  List<int>? _cachedSearchMatchIndices;
  TextSearchConfig _smCacheSearch = const TextSearchConfig();
  Set<String> _smCacheHiddenCols = {};
  int _smCacheFilteredLen = -1;

  List<LogEntry> get logs => _logsBuffer.getLogs();

  /// Frameworks whose lines have shown up since the buffer was last cleared,
  /// which is what puts their chips on the filter row.
  final Set<LogFramework> _detectedFrameworks = {};

  /// Frameworks detected in the captured (or imported) logs since the last
  /// clear; see [LogFramework.matches].
  Set<LogFramework> get detectedFrameworks =>
      Set.unmodifiable(_detectedFrameworks);

  /// The entries each flush appends to [logs], oldest first — what the MCP
  /// server's `wait_for_log` watches instead of polling the buffer. Special
  /// entries, imports and replaced buffers aren't announced.
  Stream<List<LogEntry>> get appendedLogs => _appended.stream;

  /// The package Eagly has learned for [pid], for filtering by package the way
  /// the filter bar does.
  String? packageForPid(String pid) => _pidPackages.packageForPid(pid);

  /// Whether the buffer evicts lines that miss the active filter first, so
  /// lines outside it may be gone sooner than the line limit suggests.
  bool get isRetentionFilterActive => _logsBuffer.isFilterActive;

  set logs(List<LogEntry> value) {
    _replaceStoredLogs(value);
  }

  String get appLogSessionTag => device.id;
  bool get isImported => _isImported;

  /// Whether [activate] has run, so capture has been started once.
  bool get isActivated => _activated;
  String? get importedFileName => _importedFileName;

  bool get searchBarVisible => _searchBarVisible;
  int get searchCurrentMatch => _searchCurrentMatchIndex;
  String? get selectedSearchText => _selectedSearchText;
  bool get rowSelectionMode => _rowSelectionMode;
  Set<int> get selectedRowIndices => Set.unmodifiable(_selectedRowIndices);
  bool get hasSelectedRows => _selectedRowIndices.isNotEmpty;
  int get selectedRowCount => _selectedRowIndices.length;
  int? get rowSelectionAnchorIndex => _rowSelectionAnchorIndex;
  bool get editingLogLinesLimit => _editingLogLinesLimit;
  int get logViewerRevision => _logViewerRevision;
  bool get isRunning => logcatState != LogcatState.stopped;
  bool get isPaused => logcatState == LogcatState.paused;

  /// True when live capture was active but the stream dropped and could not be
  /// recovered automatically. The UI surfaces a warning banner while true.
  bool get liveLoggingInterrupted => _liveStreamInterrupted;

  /// True while the controller is automatically trying to re-establish a lost
  /// live stream.
  bool get isRecovering => _recovering;

  /// Human-readable explanation shown in the interruption banner.
  String? get liveLoggingInterruptionMessage => _interruptionMessage;

  bool get hasLogs => _logsBuffer.size > 0;
  int get logCount => _logsBuffer.size;

  /// Device lines taken into the buffer since this tab was created. Unlike
  /// [logCount] it only ever grows — clearing and the max-lines trim leave it
  /// alone — so the difference between two reads is the lines that arrived.
  int get receivedLineCount => _receivedLineCount ?? 0;

  /// Null until the first flush.
  int? _receivedLineCount;
  bool get hasAnyCachedLogs => hasLogs || _pendingLogs.isNotEmpty;

  /// How many entries are queued for the next flush.
  @visibleForTesting
  int get pendingLogCount => _pendingLogs.length;
  int get totalLogsMemoryBytes => _logsMemoryBytes + _pendingLogsMemoryBytes;
  TextSearchConfig get inlineSearch => _inlineSearch;
  TextSearchConfig get appliedInlineSearch => _appliedInlineSearch;
  TextSearchPattern get inlineSearchPattern =>
      TextSearchPattern.fromConfig(_appliedInlineSearch);
  bool get inlineSearchHasError => inlineSearchPattern.hasError;
  String? get inlineSearchErrorText => inlineSearchPattern.errorText;

  /// Recently applied filter values, surfaced as autocomplete suggestions via
  /// the [LogFilterSuggestions] passed to the filter controllers.
  @visibleForTesting
  RecentFilterValues get recentFilters => _recentFilters;

  List<String> get knownPackageFilters {
    final storedLogs = logs;
    final firstId = storedLogs.firstOrNull?.id;
    final lastId = storedLogs.lastOrNull?.id;
    if (_knownPackageFingerprintLength == storedLogs.length &&
        _knownPackageFingerprintFirstId == firstId &&
        _knownPackageFingerprintLastId == lastId) {
      return List.unmodifiable(_knownPackageFilters);
    }

    final counts = <String, int>{};
    for (final log in storedLogs) {
      final value = packageFilterValue(log).trim();
      if (value.isEmpty) continue;
      counts.update(value, (count) => count + 1, ifAbsent: () => 1);
    }

    final sortedValues = counts.keys.toList(growable: false)
      ..sort((left, right) {
        final countComparison = counts[right]!.compareTo(counts[left]!);
        if (countComparison != 0) return countComparison;
        return left.toLowerCase().compareTo(right.toLowerCase());
      });

    _knownPackageFilters = sortedValues;
    _knownPackageFingerprintLength = storedLogs.length;
    _knownPackageFingerprintFirstId = firstId;
    _knownPackageFingerprintLastId = lastId;
    return List.unmodifiable(_knownPackageFilters);
  }

  bool get wrapText => _settings.wrapText;
  bool get autoScroll => _settings.autoScroll;
  bool get collapseRepeats => _settings.collapseRepeats;
  LogLevel get selectedLogLevel => _settings.selectedLogLevel;
  int get logLinesLimit => _settings.logLinesLimit;
  Set<String> get hiddenColumns => _settings.hiddenColumns;
  Map<String, double> get columnWidths => _settings.columnWidths;

  bool get isIosLogContext => device is IosDevice;

  /// Notifies listeners, deferring to the end of the frame when we are inside
  /// one.
  ///
  /// Views call back into the controller from build-phase code paths (a
  /// [State.dispose] during `finalizeTree`, a `didUpdateWidget`, a selection
  /// callback fired from layout). Notifying there `setState()`s a locked or
  /// mid-build tree, which throws and — worse — loses the rebuild the
  /// notification was for.
  void _notify() {
    if (_disposed) return;
    if (SchedulerBinding.instance.schedulerPhase !=
        SchedulerPhase.persistentCallbacks) {
      notifyListeners();
      return;
    }
    if (_notifyScheduled) return;
    _notifyScheduled = true;
    SchedulerBinding.instance.addPostFrameCallback((_) {
      _notifyScheduled = false;
      if (!_disposed) notifyListeners();
    });
  }

  void _updateSettings(LogTabSettings settings) {
    _settings = settings;
    _notify();
  }

  /// Called when this device's tab is first activated. Starts log capture once.
  void activate() {
    if (_isImported || _disposed || _activated) return;
    _activated = true;
    if (isConnected) {
      unawaited(startLogcat());
    }
  }

  /// Replaces the log buffer with [entries] imported from a file.
  /// Only valid on controllers created via [LogController.imported].
  void loadImportedEntries(List<LogEntry> entries, String fileName) {
    assert(_isImported);
    _importedFileName = fileName;
    // Exports leave restart markers out (see [entriesForExport]), so an
    // imported Android log gets them back from its own ActivityManager lines.
    _replaceStoredLogs(AppRestartDetector().annotate(entries));
    _notify();
  }

  /// Sets the package/process filter to [packageName] and applies it
  /// immediately — used by the
  /// Apps feature's "View logs" action to jump straight to one app's lines.
  void applyPackageFilter(String packageName) {
    filter.setPackageFilter(packageName);
  }

  /// ⌘L: puts the caret in the filter field, which also opens its "Filter
  /// by…" menu.
  void activateFilterInput() => focusFilterInputs();

  void focusFilterInputs() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_disposed) return;
      filter.focusPrimaryField();
    });
  }

  void clearLogs() {
    clearSelectedRows(notify: false);
    _clearStoredLogs();
    _pendingLogs.clear();
    _pendingLogsMemoryBytes = 0;
    _notify();
  }

  /// Writes the [scope] of this tab's logs to a file the user picks, in
  /// [format]. With [visibleColumnsOnly], a plain-text export leaves out the
  /// columns hidden in the viewer.
  Future<LogExportResult> exportLogs({
    LogExportScope scope = LogExportScope.all,
    LogExportFormat format = LogExportFormat.androidStudio,
    bool visibleColumnsOnly = false,
  }) {
    return LogFileService.exportLogs(
      entriesForExport(scope),
      device,
      format: format,
      scope: scope,
      columns: visibleColumnsOnly && hiddenColumns.isNotEmpty
          ? visibleColumns.toSet()
          : null,
      isIos: isIosLogContext,
    );
  }

  /// The columns the viewer shows, in order.
  List<LogColumn> get visibleColumns => [
    for (final column in LogColumn.values)
      if (!hiddenColumns.contains(column.name)) column,
  ];

  /// A snapshot of the entries an export of [scope] writes: the whole buffer,
  /// what the filters show, or the selected rows in display order.
  ///
  /// Restart markers are left out: they are Eagly's reading of the
  /// ActivityManager lines around them, which are exported, and the file
  /// formats have no way to say a line is synthetic, so a marker would come
  /// back as a device line. An import derives them again. Session markers
  /// (Started, Paused, …) are written as before.
  List<LogEntry> entriesForExport(LogExportScope scope) {
    final List<LogEntry> entries;
    switch (scope) {
      case LogExportScope.all:
        entries = logs;
      case LogExportScope.filtered:
        entries = filteredLogs;
      case LogExportScope.selected:
        final filtered = filteredLogs;
        final indices =
            _selectedRowIndices
                .where((i) => i >= 0 && i < filtered.length)
                .toList()
              ..sort();
        entries = [for (final i in indices) filtered[i]];
    }
    return [
      for (final entry in entries)
        if (entry.type != LogEntryType.restarted) entry,
    ];
  }

  /// Glides to the newest row, as the scroll-to-end command.
  ///
  /// Not `ListController.animateToItem`: that asks for the same row index on
  /// every frame, and throws a RangeError when the list shrinks under it
  /// mid-glide — a clear or a narrower filter (FLUTTER-HS). [_glideToTail]
  /// aims at the end instead, re-read every frame.
  void scrollToEnd() {
    if (!scrollController.hasClients || !listController.isAttached) return;
    if (listController.numberOfItems == 0) return;
    final generation = ++_followGeneration;
    _glideToTail(scrollToEndDuration, () => _isGliding(generation));
  }

  static const Duration scrollToEndDuration = Duration(milliseconds: 300);

  /// How long following the tail glides for — well inside the 300 ms flush
  /// interval, so one glide finishes before the next batch lands.
  static const Duration followTailDuration = Duration(milliseconds: 150);

  /// Bumped by every [_followTail] and [scrollToEnd], so a glide still running
  /// when the next one starts hands over to it instead of fighting it.
  int _followGeneration = 0;

  /// Glides the newest row into view after an append, while auto-scroll is
  /// on.
  ///
  /// The list estimates the height of every row it has not laid out yet, so
  /// right after a burst `maxScrollExtent` is partly a guess, and it shrinks
  /// as the glide passes rows and they get measured. `animateTo` fixes its
  /// target up front: it overshot the real end, showed the blank pane behind
  /// the list, then bounced back. This glide re-reads the end every frame and
  /// never moves past it, then lands with [ListController.jumpToItem], which
  /// pins the last row to the bottom edge exactly.
  ///
  /// Under a steady stream that's a frame on every other vsync for as long as
  /// logs flow, so with Eagly in the background, where nobody is watching the
  /// list move, it lands straight away.
  void _followTail() {
    if (!autoScroll || !scrollController.hasClients) return;
    final generation = ++_followGeneration;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_isFollowing(generation)) return;
      if (!_isAppActive) {
        if (!scrollController.position.isScrollingNotifier.value) {
          _landOnTail();
        }
        return;
      }
      _glideToTail(followTailDuration, () => _isFollowing(generation));
    });
  }

  /// Eases the list from where it is to its end over [duration], then pins
  /// the newest row with [_landOnTail]. Stops on the first frame [keepGoing]
  /// is false, or something else — a drag or fling — is moving the list.
  ///
  /// It holds no row index, only the end, which it re-reads every frame, so
  /// rows measured, appended or removed mid-glide can't send it past the end
  /// or out of range.
  void _glideToTail(Duration duration, bool Function() keepGoing) {
    final start = scrollController.position.pixels;
    Duration? startedAt;

    void tick(Duration timestamp) {
      if (!keepGoing()) return;
      final position = scrollController.position;
      if (position.isScrollingNotifier.value) return;

      startedAt ??= timestamp;
      final elapsed = timestamp - startedAt!;
      final t = (elapsed.inMicroseconds / duration.inMicroseconds).clamp(
        0.0,
        1.0,
      );
      if (t >= 1.0) {
        _landOnTail();
        return;
      }
      final end = position.maxScrollExtent;
      final next = (start + (end - start) * Curves.easeOut.transform(t)).clamp(
        position.minScrollExtent,
        end,
      );
      if (next != position.pixels) position.jumpTo(next);
      SchedulerBinding.instance.scheduleFrameCallback(tick);
    }

    SchedulerBinding.instance.scheduleFrameCallback(tick);
  }

  bool get _isAppActive => switch (WidgetsBinding.instance.lifecycleState) {
    null || AppLifecycleState.resumed => true,
    _ => false,
  };

  bool _isFollowing(int generation) => autoScroll && _isGliding(generation);

  bool _isGliding(int generation) =>
      generation == _followGeneration &&
      !_disposed &&
      scrollController.hasClients &&
      listController.isAttached;

  void _landOnTail() {
    final count = listController.numberOfItems;
    if (count == 0) return;
    listController.jumpToItem(
      index: count - 1,
      scrollController: scrollController,
      alignment: 1.0,
    );
  }

  void disableAutoScroll() {
    if (!autoScroll) return;
    _updateSettings(_settings.copyWith(autoScroll: false));
  }

  void toggleRowSelectionMode() {
    setRowSelectionMode(!rowSelectionMode);
  }

  void setRowSelectionMode(bool value) {
    final modeChanged = _setRowSelectionModeInternal(value);
    if (!modeChanged) return;
    if (!value) {
      clearSelectedRows(notify: false);
    }
    _notify();
  }

  bool _setRowSelectionModeInternal(bool value) {
    if (_rowSelectionMode == value) return false;
    _rowSelectionMode = value;
    return true;
  }

  bool _enableRowSelectionMode() => _setRowSelectionModeInternal(true);

  bool isRowSelected(int filteredIndex) {
    return _selectedRowIndices.contains(filteredIndex);
  }

  bool _isSelectableFilteredIndex(
    int filteredIndex, [
    List<LogEntry>? snapshot,
  ]) {
    final filteredSnapshot = snapshot ?? filteredLogs;
    return filteredIndex >= 0 &&
        filteredIndex < filteredSnapshot.length &&
        filteredSnapshot[filteredIndex].isUserSelectable;
  }

  bool? beginRowSelectionGesture(
    int filteredIndex, {
    bool shiftPressed = false,
  }) {
    if (!_isSelectableFilteredIndex(filteredIndex)) return null;

    final modeChanged = _enableRowSelectionMode();

    if (shiftPressed) {
      selectRowRangeTo(filteredIndex, modeChanged: modeChanged);
      return null;
    }

    final shouldSelect = !_selectedRowIndices.contains(filteredIndex);
    final anchorChanged = _rowSelectionAnchorIndex != filteredIndex;
    _rowSelectionAnchorIndex = filteredIndex;
    final changed = shouldSelect
        ? _selectedRowIndices.add(filteredIndex)
        : _selectedRowIndices.remove(filteredIndex);
    final clearedMode = !shouldSelect && _selectedRowIndices.isEmpty
        ? _setRowSelectionModeInternal(false)
        : false;
    if (changed || anchorChanged || modeChanged || clearedMode) {
      _notify();
    }
    return shouldSelect;
  }

  void setRowSelected(int filteredIndex, bool selected) {
    if (!_isSelectableFilteredIndex(filteredIndex)) return;

    final modeChanged = selected ? _enableRowSelectionMode() : false;

    final changed = selected
        ? _selectedRowIndices.add(filteredIndex)
        : _selectedRowIndices.remove(filteredIndex);
    final clearedMode = !selected && _selectedRowIndices.isEmpty
        ? _setRowSelectionModeInternal(false)
        : false;
    if (changed || modeChanged || clearedMode) {
      _notify();
    }
  }

  void setSelectedRows(Set<int> indices) {
    final filteredSnapshot = filteredLogs;
    final next = indices
        .where((index) => _isSelectableFilteredIndex(index, filteredSnapshot))
        .toSet();
    if (const SetEquality<int>().equals(_selectedRowIndices, next)) {
      final modeChanged = _setRowSelectionModeInternal(next.isNotEmpty);
      if (modeChanged) {
        _notify();
      }
      return;
    }

    _selectedRowIndices
      ..clear()
      ..addAll(next);
    _setRowSelectionModeInternal(next.isNotEmpty);
    _notify();
  }

  void selectRowRangeTo(int filteredIndex, {bool modeChanged = false}) {
    final filteredSnapshot = filteredLogs;
    if (!_isSelectableFilteredIndex(filteredIndex, filteredSnapshot)) return;

    modeChanged = _enableRowSelectionMode() || modeChanged;

    if (_rowSelectionAnchorIndex == null) {
      final anchorChanged = _rowSelectionAnchorIndex != filteredIndex;
      _rowSelectionAnchorIndex = filteredIndex;
      final changed = _selectedRowIndices.add(filteredIndex);
      if (changed || anchorChanged || modeChanged) {
        _notify();
      }
      return;
    }

    final start = math.min(_rowSelectionAnchorIndex!, filteredIndex);
    final end = math.max(_rowSelectionAnchorIndex!, filteredIndex);
    var changed = false;
    for (var index = start; index <= end; index++) {
      if (!_isSelectableFilteredIndex(index, filteredSnapshot)) {
        continue;
      }
      changed = _selectedRowIndices.add(index) || changed;
    }
    if (changed || modeChanged) {
      _notify();
    }
  }

  void clearSelectedRows({bool notify = true}) {
    final changed =
        _selectedRowIndices.isNotEmpty ||
        _rowSelectionAnchorIndex != null ||
        _rowSelectionMode;
    if (!changed) return;
    _selectedRowIndices.clear();
    _rowSelectionAnchorIndex = null;
    _rowSelectionMode = false;
    if (notify) {
      _notify();
    }
  }

  Future<int> copyAllLogs() {
    return _copyLogsToClipboard(
      _currentLogsSnapshot.where((entry) => entry.isCopyable),
      format: LogCopyFormat.fullLine,
    );
  }

  Future<int> copyRowsForContextMenu({
    required int? clickedFilteredIndex,
    required LogCopyFormat format,
  }) {
    final selectedIndices = _selectionTargetIndicesForCopy(
      clickedFilteredIndex,
    );
    return copyFilteredRows(selectedIndices, format: format);
  }

  Future<int> copyFilteredRows(
    Iterable<int> filteredIndices, {
    required LogCopyFormat format,
  }) {
    final filteredSnapshot = List<LogEntry>.of(filteredLogs);
    final indices = filteredIndices.toSet().where((index) {
      return index >= 0 && index < filteredSnapshot.length;
    }).toList()..sort();

    if (indices.isEmpty) {
      return Future<int>.value(0);
    }

    final entries = [
      for (final index in indices)
        if (filteredSnapshot[index].isCopyable) filteredSnapshot[index],
    ];
    return _copyLogsToClipboard(entries, format: format);
  }

  void clearFilter() {
    _filterSaveDebounceTimer?.cancel();
    clearSelectedRows(notify: false);
    final defaultLevel = LogLevel.defaultSelectionForPlatform(
      isIos: isIosLogContext,
    );
    final cleared = LogFilters.empty(defaultLevel);
    filter.updateState(cleared);
    _settings = _settings.copyWith(selectedLogLevel: defaultLevel);
    _appliedFilters = cleared;
    _syncLogBufferFilter();
    _invalidateFilteredLogs();
    focusFilterInputs();
    _notify();
  }

  /// Applies a complete filter [configuration], updating the filter bar and
  /// the active filter. Interactive edits normally flow through the filter
  /// controllers; this is the single entry point for driving filters
  /// programmatically (tests and trailer mode).
  void applyFilters(LogFilters configuration) {
    filter.updateState(configuration);
    _applyFilterConfig(configuration);
  }

  void setSelectedLogLevel(LogLevel level) => filter.setLevel(level);

  void toggleWrapText() {
    _logViewerRevision++;
    _updateSettings(_settings.copyWith(wrapText: !wrapText));
  }

  void toggleAutoScroll() {
    _updateSettings(_settings.copyWith(autoScroll: !autoScroll));
  }

  /// Turns folding of repeated lines on or off for this tab. The current
  /// search match stays on the same line.
  void toggleCollapseRepeats() {
    _keepingCurrentMatch(() {
      _displayRows.collapse = !collapseRepeats;
      _settings = _settings.copyWith(collapseRepeats: !collapseRepeats);
    });
    _notify();
  }

  void setSelectedSearchText(String? value) {
    final normalized = value?.trim();
    final nextValue = normalized == null || normalized.isEmpty
        ? null
        : normalized;
    if (_selectedSearchText == nextValue) return;
    _selectedSearchText = nextValue;
    _notify();
  }

  void setHiddenColumns(Set<String> columns) {
    if (const SetEquality<String>().equals(hiddenColumns, columns)) return;
    _logViewerRevision++;
    _updateSettings(_settings.copyWith(hiddenColumns: Set.of(columns)));
    _invalidateSearchMatches();
  }

  void setColumnWidths(Map<String, double> widths) {
    if (const MapEquality<String, double>().equals(columnWidths, widths)) {
      return;
    }
    _updateSettings(_settings.copyWith(columnWidths: Map.of(widths)));
  }

  void setEditingLogLinesLimit(bool value) {
    _editingLogLinesLimit = value;
    _notify();
  }

  bool submitLogLinesLimit(int value) {
    if (value < 1000) {
      _editingLogLinesLimit = false;
      _notify();
      return false;
    }

    _editingLogLinesLimit = false;
    final storedLogs = logs;
    final previousCount = storedLogs.length;
    _updateSettings(_settings.copyWith(logLinesLimit: value));

    _replaceStoredLogs(storedLogs);
    if (_logsBuffer.size < previousCount) {
      clearSelectedRows(notify: false);
    }

    _notify();
    return true;
  }

  void toggleSearchBar() {
    if (_searchBarVisible) {
      closeSearchBar();
    } else {
      openSearchBar();
    }
  }

  void openSearchBar({String? query}) {
    _inlineSearchDebounce?.cancel();
    disableAutoScroll();

    if (query != null) {
      updateInlineSearch(
        _inlineSearch.copyWith(query: query),
        applyImmediately: true,
      );
    }

    if (!_searchBarVisible) {
      _searchBarVisible = true;
      _notify();
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_disposed && !searchFocusNode.hasFocus) {
        searchFocusNode.requestFocus();
      }
    });
  }

  void closeSearchBar() {
    if (!_searchBarVisible) return;

    _inlineSearchDebounce?.cancel();
    _searchBarVisible = false;
    _inlineSearch = _inlineSearch.copyWith(query: '');
    _appliedInlineSearch = _appliedInlineSearch.copyWith(query: '');
    _invalidateSearchMatches();
    _searchCurrentMatchIndex = 0;
    _notify();
  }

  void activateSearchFromSelection() {
    final selectedText = _selectedSearchText;
    if (selectedText != null) {
      unawaited(Clipboard.setData(ClipboardData(text: selectedText)));
      openSearchBar(query: selectedText);
      return;
    }

    openSearchBar();
  }

  @visibleForTesting
  void onInlineSearchOptionsChanged(TextSearchConfig value) {
    updateInlineSearch(
      _inlineSearch.copyWith(
        caseSensitive: value.caseSensitive,
        wholeWord: value.wholeWord,
        regex: value.regex,
      ),
      applyImmediately: true,
    );
  }

  void onSearchNext() {
    final matches = searchMatchRows;
    if (matches.isEmpty) return;
    disableAutoScroll();
    _searchCurrentMatchIndex = (_searchCurrentMatchIndex + 1) % matches.length;
    _notify();
  }

  void onSearchPrev() {
    final matches = searchMatchRows;
    if (matches.isEmpty) return;
    disableAutoScroll();
    _searchCurrentMatchIndex =
        (_searchCurrentMatchIndex - 1 + matches.length) % matches.length;
    _notify();
  }

  List<LogEntry> get filteredLogs {
    final appliedFilterSignature = _appliedFilterSignature;
    if (_cachedFilteredLogs != null &&
        _lastAppliedFilterSignature == appliedFilterSignature &&
        _lastLogLevel == selectedLogLevel) {
      return _cachedFilteredLogs!;
    }

    _lastAppliedFilterSignature = appliedFilterSignature;
    _lastLogLevel = selectedLogLevel;

    _cachedFilteredLogs = _logsBuffer.search(_matchesLogFilters);

    return _cachedFilteredLogs!;
  }

  /// Incrementally updates [_cachedFilteredLogs] after appending [added] (and
  /// any eviction that triggered, which may include some of [added]) instead
  /// of invalidating it, so a live-tail flush doesn't force a full rescan of
  /// the whole buffer. No-ops when the cache is already stale (filter/level
  /// changed since it was built) or unbuilt — the next [filteredLogs] access
  /// rebuilds it from scratch in that case.
  ///
  /// Takes a whole flush at once: checking staleness builds the filter
  /// signature, and doing that per entry cost real time on a busy iPhone
  /// (Sentry FLUTTER-AR).
  void _reconcileFilteredCache(List<LogEntry> added, List<LogEntry> evicted) {
    final cached = _cachedFilteredLogs;
    if (cached == null) return;
    if (_lastAppliedFilterSignature != _appliedFilterSignature ||
        _lastLogLevel != selectedLogLevel) {
      return;
    }

    final evictedIds = {for (final entry in evicted) entry.id};
    if (evictedIds.isNotEmpty) {
      cached.removeWhere((entry) => evictedIds.contains(entry.id));
    }

    for (final entry in added) {
      if (!evictedIds.contains(entry.id) && _matchesLogFilters(entry)) {
        cached.add(entry);
      }
    }
  }

  List<int> get searchMatchIndices {
    final filtered = filteredLogs;
    if (_cachedSearchMatchIndices != null &&
        _smCacheSearch == _appliedInlineSearch &&
        _smCacheHiddenCols.length == hiddenColumns.length &&
        _smCacheHiddenCols.containsAll(hiddenColumns) &&
        _smCacheFilteredLen == filtered.length) {
      return _cachedSearchMatchIndices!;
    }

    _smCacheSearch = _appliedInlineSearch;
    _smCacheHiddenCols = Set.of(hiddenColumns);
    _smCacheFilteredLen = filtered.length;
    _cachedSearchMatchIndices = computeSearchMatches(
      filtered,
      hiddenColumns,
      isIosLogContext,
      inlineSearchPattern,
    );
    return _cachedSearchMatchIndices!;
  }

  int currentSearchMatchLogIndex(List<int> matches) {
    if (matches.isEmpty) return -1;
    return matches[_searchCurrentMatchIndex.clamp(0, matches.length - 1)];
  }

  void _invalidateFilteredLogs() {
    _cachedFilteredLogs = null;
    _displayRows.invalidate();
    _invalidateSearchMatches();
  }

  void _invalidateSearchMatches() {
    _cachedSearchMatchIndices = null;
  }

  void updateInlineSearch(
    TextSearchConfig value, {
    bool applyImmediately = false,
  }) {
    final optionsChanged =
        value.caseSensitive != _inlineSearch.caseSensitive ||
        value.wholeWord != _inlineSearch.wholeWord ||
        value.regex != _inlineSearch.regex;
    final queryChanged = value.query != _inlineSearch.query;
    final appliedChanged = value != _appliedInlineSearch;
    if (!queryChanged &&
        !optionsChanged &&
        (!applyImmediately || !appliedChanged)) {
      return;
    }

    if (value.query.isNotEmpty || optionsChanged) {
      disableAutoScroll();
    }

    _inlineSearch = value;
    _searchCurrentMatchIndex = 0;

    _inlineSearchDebounce?.cancel();
    if (applyImmediately || optionsChanged) {
      _appliedInlineSearch = value;
      _invalidateSearchMatches();
      _notify();
      return;
    }

    _notify();
    _inlineSearchDebounce = Timer(const Duration(milliseconds: 300), () {
      if (_disposed) return;
      _appliedInlineSearch = value;
      _invalidateSearchMatches();
      _notify();
    });
  }

  /// Records the applied terms/level, schedules recording of recent values, and
  /// refreshes the filtered view. Does not touch the filter bars.
  void _applyFilterConfig(LogFilters configuration) {
    final packageTermsChanged =
        configuration.packageSignature != _appliedFilters.packageSignature;
    _appliedFilters = configuration;
    if (selectedLogLevel != configuration.level) {
      _settings = _settings.copyWith(selectedLogLevel: configuration.level);
    }
    clearSelectedRows(notify: false);

    _filterSaveDebounceTimer?.cancel();
    _filterSaveDebounceTimer = Timer(const Duration(milliseconds: 1000), () {
      _recentFilters.rememberFrom(configuration);
    });
    _syncLogBufferFilter();
    _invalidateFilteredLogs();
    _notify();

    // A package filter that just settled resolves against the processes
    // running now, rather than at the next poll or the next unresolved line.
    if (packageTermsChanged &&
        configuration.packageTerms.isNotEmpty &&
        isRunning) {
      service.requestPidToPackageRefresh();
    }
  }

  /// The applied filter's signature, extended with the pid→package index
  /// version while a package filter is active: learning a new mapping can make
  /// the same filter match entries it previously missed, so the cached filtered
  /// list has to be rebuilt.
  String get _appliedFilterSignature {
    final signature = _appliedFilters.signature;
    if (_appliedFilters.packageTerms.isEmpty) return signature;
    return '$signature|pp:$_packageIndexRelevance';
  }

  /// Records what [entry] teaches us about its PID, and marks the filtered list
  /// stale only when that mapping bears on the package terms in force — for a
  /// negated term too, where learning a mapping *hides* entries rather than
  /// revealing them.
  void _learnPidPackage(LogEntry entry) {
    final learned = _pidPackages.record(entry);
    if (learned != null && _bearsOnPackageFilter(learned)) {
      _packageIndexRelevance++;
      _logBufferFilterDirty = true;
    }
  }

  /// The same, for the mappings a device-side refresh added or changed. Unlike
  /// [_learnPidPackage] nothing else notifies afterwards, so this does.
  void _learnRefreshedPidPackages(Map<String, String> updates) {
    if (_disposed) return;
    var relevant = false;
    for (final MapEntry(key: pid, value: package) in updates.entries) {
      final learned = _pidPackages.learn(pid, package);
      if (learned != null && _bearsOnPackageFilter(learned)) relevant = true;
    }
    if (!relevant) return;
    _applyRelevantPidPackage();
    _notify();
  }

  bool _bearsOnPackageFilter(String learned) => _appliedFilters.packageTerms
      .any((term) => term.matches(learned) != term.matches(''));

  void _applyRelevantPidPackage() {
    _packageIndexRelevance++;
    // The buffer flagged stored entries before this mapping was known; ones
    // it now matches would otherwise be evicted first. Same filter, so
    // capacity is unchanged and this only re-flags — it never evicts.
    _syncLogBufferFilter();
  }

  /// While a package filter is active, a line from a PID nothing has resolved
  /// asks the device for a fresh pid→package map instead of waiting for the
  /// next poll — the usual case being the filtered app (re)launching.
  void _requestPackageForUnknownPid(LogEntry entry) {
    if (_appliedFilters.packageTerms.isEmpty) return;
    final pid = entry.pid.trim();
    if (pid.isEmpty || packageFilterValue(entry).isNotEmpty) return;
    if (_pidPackages.packageForPid(pid) != null) return;
    // Capped; clearing only risks one more ask per PID.
    if (_pidsAskedToResolve.length >= 4096) _pidsAskedToResolve.clear();
    if (!_pidsAskedToResolve.add(pid)) return;
    service.requestPidToPackageRefresh();
  }

  bool _matchesLogFilters(LogEntry log) {
    return matchesLogFilters(
      log,
      _appliedFilters,
      selectedLogLevel,
      packageForPid: _pidPackages.packageForPid,
    );
  }

  bool get _hasActiveRetentionFilter =>
      _appliedFilters.hasActiveRetentionFilter(isIosLogContext);

  LogFilter<LogEntry>? get _retentionFilter =>
      _hasActiveRetentionFilter ? _matchesLogFilters : null;

  void _syncLogBufferFilter() {
    _logBufferFilterDirty = false;
    _logsBuffer.setFilter(_retentionFilter);
  }

  /// Re-flags stored entries before an append can evict by stale flags.
  void _syncLogBufferFilterIfDirty() {
    if (_logBufferFilterDirty) _syncLogBufferFilter();
  }

  void _replaceStoredLogs(Iterable<LogEntry> entries) {
    for (final entry in entries) {
      _pidPackages.record(entry);
    }
    final nextBuffer = LogBuffer<LogEntry>(baseCapacity: logLinesLimit);
    nextBuffer.setFilter(_retentionFilter);
    for (final entry in entries) {
      nextBuffer.append(entry);
    }
    nextBuffer.trimToCapacity();
    _logsBuffer = nextBuffer;
    _detectedFrameworks.clear();
    _detectFrameworks(entries, force: true);
    _logsMemoryBytes = estimateLogsBytes(_logsBuffer.getLogs());
    _invalidateFilteredLogs();
  }

  void _clearStoredLogs() {
    _logsBuffer.clear();
    _pidPackages.clear();
    _logsMemoryBytes = 0;
    _detectedFrameworks.clear();
    filter.updateDetectedFrameworks(const {});
    _displayRows.forgetExpanded();
    _invalidateFilteredLogs();
  }

  /// Adds the frameworks [entries] show to [_detectedFrameworks], stopping as
  /// soon as every framework is known, and tells the filter bar when the set
  /// grew (or, with [force], regardless).
  void _detectFrameworks(Iterable<LogEntry> entries, {bool force = false}) {
    final total = LogFramework.values.length;
    var grew = false;
    if (_detectedFrameworks.length < total) {
      for (final entry in entries) {
        for (final framework in LogFramework.values) {
          if (_detectedFrameworks.contains(framework)) continue;
          if (framework.matches(entry)) {
            _detectedFrameworks.add(framework);
            grew = true;
          }
        }
        if (_detectedFrameworks.length == total) break;
      }
    }
    if (grew || force) filter.updateDetectedFrameworks(_detectedFrameworks);
  }

  String _loggingSubjectLabel() {
    return device.displayLabel.primary;
  }

  LogEntry _buildSessionStateEntry(
    LogEntryType type, {
    String? message,
    String? tag,
  }) {
    final subject = _loggingSubjectLabel();
    final effectiveMessage = switch (type) {
      LogEntryType.started => message ?? 'Started capturing logs for $subject.',
      LogEntryType.resumed => message ?? 'Resumed live logging for $subject.',
      LogEntryType.paused => message ?? 'Paused live logging for $subject.',
      LogEntryType.stopped => message ?? 'Stopped capturing logs for $subject.',
      LogEntryType.error => message ?? 'A logging error occurred for $subject.',
      LogEntryType.notice => message ?? 'Logging state updated for $subject.',
      LogEntryType.restarted => message ?? 'An app restarted on $subject.',
      LogEntryType.log => message ?? '',
    };

    return LogEntryUtils.buildLoggingState(
      type: type,
      tag: tag ?? 'eagly session',
      message: effectiveMessage,
      packageName: device.id,
      processName: subject,
    );
  }

  void _appendImmediateLogEntry(LogEntry entry) {
    // Entries still queued for the periodic flush arrived first; appending
    // around them would put a separator or session marker ("paused",
    // "stopped") ahead of up to one flush interval of earlier logs — and
    // after a stop, whose flush timer is already gone, strand them.
    _flushPendingLogs();

    _syncLogBufferFilterIfDirty();
    final evictedLogs = _logsBuffer.append(entry);
    final addedBytes = estimateLogEntryBytes(entry);
    final evictedBytes = estimateLogsBytes(evictedLogs);

    _logsMemoryBytes += addedBytes - evictedBytes;
    if (_logsMemoryBytes < 0) {
      _logsMemoryBytes = 0;
    }

    if (evictedLogs.isNotEmpty) {
      clearSelectedRows(notify: false);
    }

    _reconcileFilteredCache([entry], evictedLogs);
    _invalidateSearchMatches();
    _notify();

    _followTail();
  }

  void _appendSessionStateEntry(
    LogEntryType type, {
    String? message,
    String? tag,
  }) {
    _appendImmediateLogEntry(
      _buildSessionStateEntry(type, message: message, tag: tag),
    );
  }

  // ── Display rows ───────────────────────────────────────────────────────────
  //
  // The list draws [displayRows], where a run of identical lines is one row,
  // so the viewer's indices — selection, the current match, the ruler,
  // scrolling — are row indices. The methods below take and give rows and
  // translate through [displayRows]; everything that reads entries (copy,
  // export, search, filters, counts) stays on [filteredLogs]. A selected run
  // selects all of its lines, so copying or exporting it writes every one.

  /// [filteredLogs] as the list draws it, brought up to date with it.
  LogDisplayList get displayRows {
    _displayRows.sync(filteredLogs);
    return _displayRows;
  }

  /// Unfolds the run [row] heads, or folds it back.
  void toggleRepeat(int row) {
    final rows = displayRows;
    var toggled = false;
    _keepingCurrentMatch(() => toggled = rows.toggleRepeat(row));
    if (toggled) _notify();
  }

  /// Runs [change] to the rows, then points the current search match at the
  /// row that now shows the line it was on.
  void _keepingCurrentMatch(void Function() change) {
    final before = searchMatchRows;
    final line = before.isEmpty
        ? null
        : displayRows.startOf(currentSearchMatchLogIndex(before));
    change();
    if (line == null) return;
    final after = searchMatchRows;
    final row = displayRows.rowOf(line);
    final index = after.indexOf(row);
    if (index >= 0) _searchCurrentMatchIndex = index;
  }

  /// The rows the search's matching lines are on, each once: a run whose
  /// lines match is one stop for next / previous, landing on its row.
  List<int> get searchMatchRows {
    final matches = searchMatchIndices;
    final rows = displayRows;
    if (!rows.collapse) return matches;
    if (_cachedSearchMatchRows != null &&
        identical(_smRowsSource, matches) &&
        _smRowsRevision == rows.revision) {
      return _cachedSearchMatchRows!;
    }
    final result = <int>[];
    for (final index in matches) {
      final row = rows.rowOf(index);
      if (result.isEmpty || result.last != row) result.add(row);
    }
    _smRowsSource = matches;
    _smRowsRevision = rows.revision;
    return _cachedSearchMatchRows = result;
  }

  /// The rows holding a selected line.
  Set<int> get selectedDisplayRows {
    final rows = displayRows;
    if (!rows.collapse) return selectedRowIndices;
    final count = filteredLogs.length;
    return {
      for (final index in _selectedRowIndices)
        if (index < count) rows.rowOf(index),
    };
  }

  /// The filtered indices [row] covers.
  Iterable<int> _linesOf(LogDisplayList rows, int row) {
    final start = rows.startOf(row);
    return Iterable.generate(rows.lengthOf(row), (i) => start + i);
  }

  /// [beginRowSelectionGesture] for a row: toggles every line it covers, and
  /// a shift-click extends to the far end of it.
  bool? beginDisplayRowSelection(int row, {bool shiftPressed = false}) {
    final rows = displayRows;
    if (row < 0 || row >= rows.length) return null;
    final start = rows.startOf(row);
    final end = start + rows.lengthOf(row) - 1;
    if (end == start || !_isSelectableFilteredIndex(start)) {
      return beginRowSelectionGesture(start, shiftPressed: shiftPressed);
    }
    if (shiftPressed) {
      final anchor = _rowSelectionAnchorIndex;
      selectRowRangeTo(anchor != null && anchor > end ? start : end);
      return null;
    }
    _enableRowSelectionMode();
    final shouldSelect = !_selectedRowIndices.contains(start);
    _rowSelectionAnchorIndex = start;
    if (shouldSelect) {
      _selectedRowIndices.addAll(_linesOf(rows, row));
    } else {
      _selectedRowIndices.removeAll(_linesOf(rows, row));
      if (_selectedRowIndices.isEmpty) _setRowSelectionModeInternal(false);
    }
    _notify();
    return shouldSelect;
  }

  /// [setRowSelected] for every line [row] covers.
  void setDisplayRowSelected(int row, bool selected) {
    final rows = displayRows;
    if (row < 0 || row >= rows.length) return;
    final next = Set.of(_selectedRowIndices);
    if (selected) {
      next.addAll(_linesOf(rows, row));
    } else {
      next.removeAll(_linesOf(rows, row));
    }
    setSelectedRows(next);
  }

  /// [setSelectedRows] from rows: the lines of every row in [selected].
  void setSelectedDisplayRows(Set<int> selected) {
    final rows = displayRows;
    setSelectedRows({
      for (final row in selected)
        if (row >= 0 && row < rows.length) ..._linesOf(rows, row),
    });
  }

  /// [copyRowsForContextMenu] for a clicked row: a folded run copies all of
  /// its lines.
  Future<int> copyDisplayRowsForContextMenu({
    required int? clickedRow,
    required LogCopyFormat format,
  }) {
    final rows = displayRows;
    final clicked =
        clickedRow != null && clickedRow >= 0 && clickedRow < rows.length
        ? clickedRow
        : null;
    return copyFilteredRows(
      _selectionTargetIndicesForCopy(
        clicked == null ? null : rows.startOf(clicked),
        clickedCount: clicked == null ? 1 : rows.lengthOf(clicked),
      ),
      format: format,
    );
  }

  Future<void> startLogcat() async {
    if (!isConnected) return;
    AppBreadcrumbs.action(
      'Started live logging for ${device.displayName}',
      category: 'logs.stream',
      data: {'deviceId': device.id},
    );

    await _stopLogcatInternal(resetState: false);
    if (_disposed) return;

    clearSelectedRows(notify: false);
    _clearStoredLogs();
    _restarts.reset();
    _pendingLogs.clear();
    _pendingLogsMemoryBytes = 0;
    logcatState = LogcatState.running;
    _liveStreamInterrupted = false;
    _recovering = false;
    _recoveryAttempts = 0;
    _interruptionMessage = null;
    _lastStreamActivityAt = DateTime.now();
    _appendSessionStateEntry(LogEntryType.started);
    _notify();

    _attachLogStream();
    _startFlushTimer();
    _startWatchdog();
  }

  /// Subscribes to a fresh live stream. The subscription is captured so that
  /// late `onDone` / `onError` callbacks from a stream we have already replaced
  /// (or cancelled ourselves) are ignored.
  void _attachLogStream() {
    late final StreamSubscription<LogEntry> sub;
    sub = service.startLogStream().listen(
      (logEntry) {
        if (_disposed) return;
        _lastStreamActivityAt = DateTime.now();
        if (_liveStreamInterrupted || _recovering || _recoveryAttempts > 0) {
          _markStreamRecovered();
        }
        _learnPidPackage(logEntry);
        if (logEntry.isSpecialEntry) {
          _appendImmediateLogEntry(logEntry);
          return;
        }
        if (logcatState == LogcatState.paused) {
          _restarts.observeSignalsOnly(logEntry);
          return;
        }
        _requestPackageForUnknownPid(logEntry);
        if (_pendingLogs.length >= maxPendingLogs) {
          // High-volume streams can fill this queue before the periodic
          // flush. Flush the whole queue once, rather than falling back to an
          // immediate append (and a widget rebuild) for every subsequent log.
          _flushPendingLogs();
        }
        // Queued, not appended at once: it belongs right before this line,
        // behind the lines still waiting for the flush.
        final restart = _restarts.observe(logEntry);
        if (restart != null) {
          _pendingLogs.add(restart);
          _pendingLogsMemoryBytes += estimateLogEntryBytes(restart);
        }
        _pendingLogs.add(logEntry);
        _pendingLogsMemoryBytes += estimateLogEntryBytes(logEntry);
      },
      onError: (Object error, StackTrace _) {
        if (_disposed || !identical(_logSub, sub)) return;
        unawaited(_onLiveStreamLost(reason: error.toString()));
      },
      onDone: () {
        if (_disposed || !identical(_logSub, sub)) return;
        unawaited(_onLiveStreamLost());
      },
      cancelOnError: true,
    );
    _logSub = sub;
  }

  void _startFlushTimer() {
    _flushTimer?.cancel();
    _flushTimer = Timer.periodic(const Duration(milliseconds: 300), (_) {
      _flushPendingLogs();
    });
  }

  void _flushPendingLogs() {
    if (_disposed || _pendingLogs.isEmpty) return;

    // The queue is replaced below, not cleared, so no copy is needed.
    final pendingLogs = _pendingLogs;
    // Restart markers ride the queue but aren't device lines.
    final deviceLines = [
      for (final entry in pendingLogs)
        if (entry.isActualLog) entry,
    ];
    _receivedLineCount = receivedLineCount + deviceLines.length;
    final pendingLogsMemoryBytes = _pendingLogsMemoryBytes;
    _pendingLogs = <LogEntry>[];
    _pendingLogsMemoryBytes = 0;
    _syncLogBufferFilterIfDirty();
    _detectFrameworks(pendingLogs);

    final evictedLogs = <LogEntry>[];
    for (final logEntry in pendingLogs) {
      evictedLogs.addAll(_logsBuffer.append(logEntry));
    }
    _reconcileFilteredCache(pendingLogs, evictedLogs);
    final didEvictStoredLogs = evictedLogs.isNotEmpty;
    final evictedMemoryBytes = estimateLogsBytes(evictedLogs);

    _logsMemoryBytes += pendingLogsMemoryBytes - evictedMemoryBytes;
    if (_logsMemoryBytes < 0) {
      _logsMemoryBytes = 0;
    }

    if (didEvictStoredLogs) {
      clearSelectedRows(notify: false);
    }

    _invalidateSearchMatches();
    _notify();
    if (_appended.hasListener) _appended.add(deviceLines);

    _followTail();
  }

  Future<void> stopLogcat() => _stopLogcatInternal(resetState: true);

  Future<void> _stopLogcatInternal({required bool resetState}) async {
    _flushTimer?.cancel();
    _flushTimer = null;
    _watchdogTimer?.cancel();
    _watchdogTimer = null;
    _recoveryTimer?.cancel();
    _recoveryTimer = null;

    // Cancelling our own subscription tears down just this tab's stream (its
    // tool process + the shared PID-cache poll's ref-count). Other live tabs on
    // the same device are untouched.
    await _logSub?.cancel();
    _logSub = null;

    if (resetState && !_disposed) {
      logcatState = LogcatState.stopped;
      _liveStreamInterrupted = false;
      _recovering = false;
      _recoveryAttempts = 0;
      _interruptionMessage = null;
      _appendSessionStateEntry(LogEntryType.stopped);
      _notify();
    }
  }

  // ── Stall detection & recovery ─────────────────────────────────────────────

  bool get _supportsStallWatchdog => device is AndroidDevice;

  void _startWatchdog() {
    _watchdogTimer?.cancel();
    if (!_supportsStallWatchdog) return;
    _watchdogTimer = Timer.periodic(watchdogInterval, (_) {
      unawaited(_checkStreamLiveness());
    });
  }

  /// Periodically verifies that a silently-idle live stream still has a
  /// responsive device behind it. A wedged adb transport keeps the device
  /// listed as connected while no logs (and no end-of-stream) ever arrive, so
  /// an active probe is the only reliable signal.
  Future<void> _checkStreamLiveness() async {
    if (_disposed || _probeInFlight) return;
    if (logcatState != LogcatState.running) return;
    if (_liveStreamInterrupted || _recovering) return;
    final lastActivity = _lastStreamActivityAt;
    if (lastActivity == null) return;
    if (DateTime.now().difference(lastActivity) < streamStallThreshold) return;

    _probeInFlight = true;
    try {
      final alive = await service.pingDevice();
      if (_disposed || logcatState != LogcatState.running) return;
      if (_liveStreamInterrupted || _recovering) return;
      if (alive) {
        // Healthy but genuinely idle — reset the baseline so we don't re-probe
        // every tick.
        _lastStreamActivityAt = DateTime.now();
        return;
      }
      await _onLiveStreamLost(stalled: true, reason: 'no response from device');
    } finally {
      _probeInFlight = false;
    }
  }

  /// Handles a live stream that ended/errored unexpectedly, or one the watchdog
  /// found wedged. Tears down the stream while preserving captured logs, then
  /// either schedules automatic recovery or surfaces the warning banner.
  Future<void> _onLiveStreamLost({String? reason, bool stalled = false}) async {
    if (_disposed || logcatState == LogcatState.stopped) return;
    AppBreadcrumbs.action(
      'Live log stream lost for ${device.displayName}',
      category: 'logs.stream',
      level: SentryLevel.warning,
      data: {
        if (reason != null) 'reason': reason,
        'stalled': stalled,
        'attempt': _recoveryAttempts,
      },
    );

    _flushTimer?.cancel();
    _flushTimer = null;
    _watchdogTimer?.cancel();
    _watchdogTimer = null;
    _recoveryTimer?.cancel();
    _recoveryTimer = null;
    _flushPendingLogs();
    await _logSub?.cancel();
    _logSub = null;
    if (_disposed || logcatState == LogcatState.stopped) return;

    if (!isConnected) {
      _enterInterruptedState(
        '${device.displayName} disconnected. Reconnect it, then restart '
        'logging or open a new tab.',
      );
      return;
    }

    if (logcatState == LogcatState.paused) {
      _enterInterruptedState(
        'The stream dropped while paused. Resume to reconnect, or open a '
        'new tab.',
      );
      return;
    }

    if (_recoveryAttempts >= _maxAutoRecoveryAttempts) {
      _enterInterruptedState(
        'It could not be resumed automatically. Restart logging or open a '
        'new tab.',
      );
      return;
    }

    // Tiered recovery: a gentle stream restart first, escalating to an
    // `adb reconnect` once the gentle attempt has been tried (or immediately
    // for a watchdog-detected stall, which is always a wedged transport).
    _scheduleRecovery(reconnect: stalled || _recoveryAttempts >= 1);
  }

  void _scheduleRecovery({required bool reconnect}) {
    _recovering = true;
    _recoveryAttempts++;
    _interruptionMessage = null;
    AppBreadcrumbs.action(
      'Scheduling log recovery (attempt $_recoveryAttempts) for '
      '${device.displayName}',
      category: 'logs.stream',
      data: {'reconnect': reconnect, 'attempt': _recoveryAttempts},
    );
    _notify();

    _recoveryTimer?.cancel();
    _recoveryTimer = Timer(recoveryBackoff, () async {
      if (_disposed || logcatState == LogcatState.stopped) return;
      if (!isConnected) {
        _enterInterruptedState(
          '${device.displayName} disconnected. Reconnect it, then restart '
          'logging or open a new tab.',
        );
        return;
      }

      if (reconnect) {
        await service.recoverConnection();
        if (_disposed || logcatState == LogcatState.stopped) return;
      }

      final alive = await service.pingDevice();
      if (_disposed || logcatState == LogcatState.stopped) return;
      if (!alive) {
        if (_recoveryAttempts < _maxAutoRecoveryAttempts) {
          _scheduleRecovery(reconnect: true);
        } else {
          _enterInterruptedState(
            '${device.displayName} is not responding. '
            'Restart logging or open a new tab.',
          );
        }
        return;
      }

      _recovering = false;
      _lastStreamActivityAt = DateTime.now();
      _appendSessionStateEntry(
        LogEntryType.notice,
        message: 'Reconnecting live logging for ${device.displayName}…',
        tag: 'device connection',
      );
      _attachLogStream();
      _startFlushTimer();
      _startWatchdog();
    });
  }

  /// Called when activity resumes on a stream that had dropped. Clears the
  /// recovery/interruption state and (if a banner was showing) notes the resume.
  void _markStreamRecovered() {
    if (!_liveStreamInterrupted && !_recovering && _recoveryAttempts == 0) {
      return;
    }
    AppBreadcrumbs.action(
      'Live log stream recovered for ${device.displayName}',
      category: 'logs.stream',
    );
    final wasInterrupted = _liveStreamInterrupted;
    _liveStreamInterrupted = false;
    _recovering = false;
    _recoveryAttempts = 0;
    _interruptionMessage = null;
    _recoveryTimer?.cancel();
    _recoveryTimer = null;
    if (wasInterrupted) {
      _appendSessionStateEntry(
        LogEntryType.resumed,
        message: 'Live logging resumed for ${device.displayName}.',
        tag: 'device connection',
      );
    } else {
      _notify();
    }
  }

  void _enterInterruptedState(String message) {
    _recovering = false;
    _liveStreamInterrupted = true;
    _interruptionMessage = message;
    AppBreadcrumbs.action(
      'Log recovery gave up for ${device.displayName}',
      category: 'logs.stream',
      level: SentryLevel.error,
      data: {'message': message},
    );
    _recoveryTimer?.cancel();
    _recoveryTimer = null;
    _watchdogTimer?.cancel();
    _watchdogTimer = null;
    _appendSessionStateEntry(
      LogEntryType.error,
      message: message,
      tag: 'device connection',
    );
  }

  /// Re-attaches the live stream while preserving captured logs. Used by the
  /// device-reconnect hook and the manual "Restart logging" banner action.
  Future<void> _resumeLiveStream({
    bool reconnect = false,
    String? message,
  }) async {
    if (_disposed || _isImported || !isConnected) return;

    await _stopLogcatInternal(resetState: false);
    if (_disposed) return;

    _flushPendingLogs();
    logcatState = LogcatState.running;
    _recovering = false;
    _recoveryAttempts = 0;
    _notify();

    if (reconnect) {
      await service.recoverConnection();
      if (_disposed || !isConnected) return;
    }

    _liveStreamInterrupted = false;
    _interruptionMessage = null;
    _lastStreamActivityAt = DateTime.now();
    _appendSessionStateEntry(
      LogEntryType.resumed,
      message: message,
      tag: message == null ? null : 'device connection',
    );
    _attachLogStream();
    _startFlushTimer();
    _startWatchdog();
  }

  /// Manual recovery triggered from the interruption banner. Preserves captured
  /// logs and forces an `adb reconnect` before re-attaching.
  Future<void> resumeLiveLogging() async {
    if (_disposed || _isImported || !isConnected) return;
    _recoveryAttempts = 0;
    await _resumeLiveStream(
      reconnect: true,
      message: 'Restarting live logging for ${device.displayName}…',
    );
  }

  void togglePauseResume() {
    if (logcatState == LogcatState.stopped) return;
    if (isPaused) {
      logcatState = LogcatState.running;
      // If the stream dropped while paused, re-attach (preserving logs) instead
      // of merely flipping the flag.
      if (_liveStreamInterrupted || _logSub == null) {
        unawaited(_resumeLiveStream());
        return;
      }
      _appendSessionStateEntry(LogEntryType.resumed);
      _notify();
    } else {
      logcatState = LogcatState.paused;
      _appendSessionStateEntry(LogEntryType.paused);
      _notify();
    }
  }

  List<LogEntry> get _currentLogsSnapshot =>
      List<LogEntry>.unmodifiable([..._logsBuffer.getLogs(), ..._pendingLogs]);

  List<int> _selectionTargetIndicesForCopy(
    int? clickedFilteredIndex, {
    int clickedCount = 1,
  }) {
    final filteredSnapshot = filteredLogs;
    final selectedIndices =
        _selectedRowIndices
            .where(
              (index) => _isSelectableFilteredIndex(index, filteredSnapshot),
            )
            .toList()
          ..sort();

    if (clickedFilteredIndex == null) {
      return selectedIndices;
    }

    final clickedIsCopyable = _isSelectableFilteredIndex(
      clickedFilteredIndex,
      filteredSnapshot,
    );
    if (!clickedIsCopyable) {
      return selectedIndices;
    }

    if (selectedIndices.isNotEmpty &&
        selectedIndices.contains(clickedFilteredIndex)) {
      return selectedIndices;
    }
    return [for (var i = 0; i < clickedCount; i++) clickedFilteredIndex + i];
  }

  Future<int> _copyLogsToClipboard(
    Iterable<LogEntry> entries, {
    required LogCopyFormat format,
  }) async {
    final snapshot = List<LogEntry>.of(entries);
    if (snapshot.isEmpty) return 0;

    final text = snapshot.formatForCopy(format);
    await Clipboard.setData(ClipboardData(text: text));
    return snapshot.length;
  }

  @override
  void onDeviceDisconnected() {
    if (_isImported) return;
    // Stopped tabs have no live capture to interrupt. For running/paused tabs
    // the intent is preserved so logging can resume on reconnect.
    if (logcatState == LogcatState.stopped) return;
    unawaited(_onLiveStreamLost(reason: '${device.displayName} disconnected'));
  }

  @override
  void onDeviceConnected() {
    if (_isImported) return;
    // Only running/paused tabs carry live-capture intent worth resuming; a
    // stopped tab falls through the switch and does nothing.
    switch (logcatState) {
      case LogcatState.running:
        unawaited(
          _resumeLiveStream(
            message:
                'Device reconnected: ${device.displayName}. Resumed live logging.',
          ),
        );
      case LogcatState.paused:
        // Keep the user's pause; clear the disconnect banner and let the manual
        // resume re-attach the stream.
        _liveStreamInterrupted = false;
        _interruptionMessage = null;
        _appendSessionStateEntry(
          LogEntryType.notice,
          message:
              'Device reconnected: ${device.displayName}. Resume to continue logging.',
          tag: 'device connection',
        );
      case LogcatState.stopped:
        break;
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _flushTimer?.cancel();
    _watchdogTimer?.cancel();
    _recoveryTimer?.cancel();
    _filterSaveDebounceTimer?.cancel();
    _inlineSearchDebounce?.cancel();
    unawaited(_logSub?.cancel());
    unawaited(_pidPackageUpdatesSub?.cancel());
    _pendingLogs.clear();
    _pendingLogsMemoryBytes = 0;
    scrollController.dispose();
    listController.dispose();
    searchFocusNode.dispose();
    filter.dispose();
    unawaited(_appended.close());
    super.dispose();
  }
}

/// --- Helpers

extension on LogFilters {
  /// A cheap change-detection key: two filters with the same signature
  /// filter identically. Terms carry mode + negation, so those are folded
  /// in. Fields, and terms within a field, are joined with distinct control
  /// chars that can't appear in a filter value, so filters never collide.
  String get signature => [
    level.code,
    'a:${maxAge?.inMilliseconds ?? ''}',
    'm:${_termSignatures(messageTerms)}',
    'r:${_termSignatures(rawTerms)}',
    'p:${_termSignatures(packageTerms)}',
    'pt:${_termSignatures(pidTidTerms)}',
    't:${_termSignatures(tagTerms)}',
    'f:${_frameworkSignature(frameworks)}',
    'xf:${_frameworkSignature(excludedFrameworks)}',
  ].join('\u0000');

  String get packageSignature => _termSignatures(packageTerms);

  static String _termSignatures(List<FilterTerm> terms) =>
      terms.map((term) => term.signature).join('\u0001');

  static String _frameworkSignature(Set<LogFramework> frameworks) => [
    for (final framework in LogFramework.values)
      if (frameworks.contains(framework)) framework.name,
  ].join('\u0001');

  bool hasActiveRetentionFilter(bool isIosLogContext) {
    final defaultLevel = LogLevel.defaultSelectionForPlatform(
      isIos: isIosLogContext,
    );
    return level.hierarchy < defaultLevel.hierarchy ||
        messageTerms.isNotEmpty ||
        rawTerms.isNotEmpty ||
        packageTerms.isNotEmpty ||
        pidTidTerms.isNotEmpty ||
        tagTerms.isNotEmpty ||
        maxAge != null ||
        frameworks.isNotEmpty ||
        excludedFrameworks.isNotEmpty;
  }
}
