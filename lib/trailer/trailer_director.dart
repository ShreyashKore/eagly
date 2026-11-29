import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../features/logs/data/models/log_filters.dart';
import '../features/logs/log_controller.dart';
import '../services/preferences_service.dart';
import 'trailer_marker.dart';

/// Sets up a shot from outside the window: write a scene file and every open
/// log tab takes its filter and columns, with no typing into the app (which
/// a screen recorder or a background script can't always do).
///
/// The file is `$TMPDIR/eagly-trailer-scene.json`, or the path in
/// `EAGLY_TRAILER_SCENE`. Every key is optional:
///
/// ```json
/// {
///   "filter": "category:Payments",
///   "hiddenColumns": ["timestamp", "tid"],
///   "columnWidths": {"tag": 190},
///   "zoom": 1.4,
///   "logFontSize": 18
/// }
/// ```
///
/// Column names are `LogColumn` values. An empty `filter` clears it. Zoom
/// and text size change the trailer store's settings. The file is read when
/// it changes and whenever a tab opens.
class TrailerDirector {
  TrailerDirector() {
    noteStandIn('TrailerDirector');
    _poll = Timer.periodic(const Duration(milliseconds: 500), (_) => _check());
  }

  static File get sceneFile => File(
    Platform.environment['EAGLY_TRAILER_SCENE'] ??
        '${Directory.systemTemp.path}/eagly-trailer-scene.json',
  );

  final _tabs = <LogController>{};
  Timer? _poll;
  DateTime? _seen;
  Map<String, Object?>? _scene;

  /// Takes every new log tab; pass to `LogController.onCreated`.
  void register(LogController controller) {
    _tabs
      ..removeWhere((tab) => tab.isDisposed)
      ..add(controller);
    final scene = _scene;
    // After the tab finishes building, so the filter bar shows the result.
    if (scene != null) {
      scheduleMicrotask(() => _apply(controller, scene));
    }
  }

  void dispose() => _poll?.cancel();

  void _check() {
    final file = sceneFile;
    final DateTime modified;
    final Object? decoded;
    try {
      if (!file.existsSync()) return;
      modified = file.lastModifiedSync();
      if (modified == _seen) return;
      decoded = jsonDecode(file.readAsStringSync());
    } on FileSystemException {
      return; // Mid-replace; the next poll reads it.
    } on FormatException {
      return;
    }
    // Only a version that was read whole counts as seen.
    _seen = modified;
    if (decoded is! Map<String, Object?>) return;
    _scene = decoded;
    final scene = _scene!;
    final zoom = scene['zoom'];
    if (zoom is num) PreferencesService.zoomLevel = zoom.toDouble();
    final fontSize = scene['logFontSize'];
    if (fontSize is num) PreferencesService.logFontSize = fontSize.toDouble();
    _tabs.removeWhere((tab) => tab.isDisposed);
    for (final tab in _tabs) {
      _apply(tab, _scene!);
    }
  }

  void _apply(LogController tab, Map<String, Object?> scene) {
    if (tab.isDisposed) return;
    final filter = scene['filter'];
    if (filter is String) {
      tab.applyFilters(
        LogFilters.parse(
          filter,
          fallbackLevel: tab.selectedLogLevel,
          isIosLogContext: tab.isIosLogContext,
        ),
      );
    }
    final hidden = scene['hiddenColumns'];
    if (hidden is List) {
      tab.setHiddenColumns({for (final c in hidden) '$c'});
    }
    final widths = scene['columnWidths'];
    if (widths is Map) {
      tab.setColumnWidths({
        for (final e in widths.entries)
          if (e.value is num) '${e.key}': (e.value as num).toDouble(),
      });
    }
  }
}
