import 'dart:async';
import 'dart:collection';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:super_sliver_list/super_sliver_list.dart';

import '../../data/models/log_column.dart';
import '../../data/models/log_entry.dart';
import '../../services/log_display_list.dart';
import '../../../../services/preferences_service.dart';
import '../../../../presentation/theme/app_theme.dart';
import '../../../../utils/log_entry_utils.dart';
import '../../../../utils/log_timestamp.dart';
import '../../../../utils/text_search_pattern.dart';
import '../../../../utils/utils.dart';
import 'column_visibility_menu.dart';
import 'built_row_registry.dart';
import 'log_overview_ruler.dart';
import 'log_row.dart';
import 'log_viewer_header.dart';
import '../log_viewer_constants.dart';
import '../../../../presentation/components/context_menu.dart';

enum LogViewerCopyAction { copyRow, copyMessage, copyTimestampAndMessage }

typedef LogRowSelectionStart = bool? Function(int index, {bool shiftPressed});

@visibleForTesting
List<ContextMenuButtonItem> buildLogViewerContextMenuItems({
  required bool rowSelectionMode,
  required List<ContextMenuButtonItem> defaultSelectableRegionButtonItems,
  VoidCallback? onCopyAll,
  VoidCallback? onCopyRow,
  VoidCallback? onCopyMessage,
  VoidCallback? onCopyTimestampAndMessage,
  VoidCallback? onToggleRowSelectionMode,
}) {
  ContextMenuButtonItem selectionModeToggleButton() {
    return ContextMenuButtonItem(
      label: rowSelectionMode
          ? 'Disable selection mode'
          : 'Enable selection mode',
      onPressed: onToggleRowSelectionMode,
    );
  }

  if (rowSelectionMode) {
    return [
      ContextMenuButtonItem(label: 'Copy', onPressed: onCopyRow),
      ContextMenuButtonItem(label: 'Copy message', onPressed: onCopyMessage),
      ContextMenuButtonItem(
        label: 'Copy time + message',
        onPressed: onCopyTimestampAndMessage,
      ),
      if (onToggleRowSelectionMode != null) selectionModeToggleButton(),
    ];
  }

  ContextMenuButtonItem? copyButton;
  final remainingButtons = <ContextMenuButtonItem>[];
  for (final item in defaultSelectableRegionButtonItems) {
    if (item.type == ContextMenuButtonType.selectAll) {
      continue;
    }
    if (item.type == ContextMenuButtonType.copy) {
      copyButton ??= item;
      continue;
    }
    remainingButtons.add(item);
  }

  return [
    if (copyButton != null) copyButton,
    if (onCopyAll != null)
      ContextMenuButtonItem(label: 'Copy all', onPressed: onCopyAll),
    ...remainingButtons,
    if (onToggleRowSelectionMode != null) selectionModeToggleButton(),
  ];
}

class const LogViewer({
  super.key,
  required final List<LogEntry> logs,
  required final ScrollController scrollController,

  /// Item-level control of the list (see [LogController.listController]).
  /// The viewer makes its own when none is given.
  final ListController? listController,
  required final bool wrapText,
  final VoidCallback? onLogRowTap,
  final bool rowSelectionMode = false,
  final Set<int> selectedRowIndices = const <int>{},
  final LogRowSelectionStart? onRowSelectionStart,
  final ValueChanged<Set<int>>? onSelectedRowsChanged,
  final void Function(int index, bool selected)? onRowSelectionChanged,
  final Future<void> Function(int? index, LogViewerCopyAction action)?
  onRowCopyAction,
  final VoidCallback? onCopyAll,
  final VoidCallback? onToggleRowSelectionMode,
  final VoidCallback? onClearRowSelection,

  /// The active inline search configuration (separate from the filter bar).
  final TextSearchConfig search = const TextSearchConfig(),

  /// Index (into [logs]) of the row that should be highlighted as the
  /// currently focused match. `null` means no focused match.
  final int? currentMatchLogIndex,

  /// Indices (into [logs]) of every search match, for the overview ruler.
  final List<int> searchMatchIndices = const <int>[],
  final ValueChanged<String?>? onSelectedTextChanged,
  final VoidCallback? onUserScroll,

  /// Called whenever the user toggles column visibility so the parent can
  /// update its hidden-columns set used for search-match computation.
  final ValueChanged<Set<String>>? onHiddenColumnsChanged,

  /// Current column width overrides for this tab.
  final Map<String, double> columnWidths = const <String, double>{},

  /// Current hidden columns for this tab.
  final Set<String> hiddenColumns = const <String>{},

  /// Called when the user resizes columns so the parent can persist them in
  /// the active tab state.
  final ValueChanged<Map<String, double>>? onColumnWidthsChanged,
  final bool isIos = false,

  /// The run of repeats the row at an index heads, if any. [logs] is then a
  /// list of rows rather than of lines — [LogDisplayList.entries] — and every
  /// index here is a row index.
  final LogRepeat? Function(int index)? repeatAt,

  /// Unfolds or folds the run the row at an index heads.
  final ValueChanged<int>? onToggleRepeat,
}) extends StatefulWidget {
  static const double columnSpacing = 8;
  static const double defaultUnwrappedMessageWidth = 1000;

  @override
  State<LogViewer> createState() => _LogViewerState();
}

class _LogViewerState extends State<LogViewer> {
  late Map<String, double> _widths;
  late Set<String> _hiddenColumns;
  Timer? _saveWidthsTimer;
  ListController? _ownListController;
  ListController get _listController =>
      widget.listController ?? (_ownListController ??= ListController());
  final ScrollController _horizontalScrollController = ScrollController();
  final GlobalKey _rowViewportKey = GlobalKey();
  final TextPainter _messageWidthPainter = TextPainter(
    textDirection: TextDirection.ltr,
    maxLines: 1,
  );
  double _largestBuiltMessageWidth = 0;
  bool _messageWidthRefreshScheduled = false;

  /// The app zoom, applied as a text scale. Measurements must use it or the
  /// message column comes out narrower than the text actually rendered.
  TextScaler _textScaler = TextScaler.noScaling;

  // For pinch-to-zoom handling
  double? _scaleBaseFontSize;
  bool _isDraggingRowSelection = false;
  bool _dragSelectionValue = false;
  int? _dragSelectionPointer;
  int? _dragStartIndex;
  int? _dragCurrentIndex;
  Offset? _dragStartLocalPosition;
  Offset? _dragCurrentLocalPosition;
  Set<int> _dragBaseSelection = <int>{};
  Set<int> _dragAppliedSelection = <int>{};
  final Map<int, BuildContext> _rowContexts = <int, BuildContext>{};
  final SplayTreeMap<int, Rect> _rowBoundsByIndex = SplayTreeMap<int, Rect>();

  /// The text selection over the rows; cleared before a rebuild drops rows
  /// it may be anchored in (see [BuiltRowRegistry]).
  final GlobalKey<SelectionAreaState> _selectionAreaKey =
      GlobalKey<SelectionAreaState>();

  /// Ids ([LogEntry.id]) of the rows built right now, kept-alive ones too.
  final BuiltRowRegistry _builtRows = BuiltRowRegistry();

  TextStyle get _monoStyle => _applyFont(context.eaglyTheme.logBodyStyle);

  TextStyle _applyFont(TextStyle base) =>
      base.copyWith(fontSize: PreferencesService.logFontSize);

  TextSearchPattern get _searchPattern =>
      TextSearchPattern.fromConfig(widget.search);

  /// Key placed on the currently-focused match row so we can scroll to it.
  final GlobalKey _currentMatchKey = GlobalKey();

  /// The date the timestamp column's header shows ("Oct 18"), since rows
  /// show only the time of day: the date of the topmost visible row, so a
  /// capture that runs past midnight says which day is on screen.
  final ValueNotifier<String?> _timestampHeaderDate = ValueNotifier(null);
  bool _headerDateRefreshScheduled = false;

  @override
  void initState() {
    super.initState();
    _widths = Map.of(widget.columnWidths);
    _hiddenColumns = Set.of(widget.hiddenColumns);
    // No row is measured yet: start from the oldest line, so the header
    // doesn't open on its bare title and change a frame later.
    _timestampHeaderDate.value = _topVisibleDateLabel();
    widget.scrollController.addListener(_handleVerticalScroll);
    // Rebuild when the global log font size preference changes.
    PreferencesService.logFontSizeListenable.addListener(_onFontSizeChanged);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final textScaler = MediaQuery.textScalerOf(context);
    if (textScaler == _textScaler) return;
    _textScaler = textScaler;
    // Cached message widths were measured at the previous zoom.
    _largestBuiltMessageWidth = 0;
  }

  @override
  void didUpdateWidget(LogViewer old) {
    super.didUpdateWidget(old);
    // Before the rows rebuild: a fresh capture, a clear, a filter or the
    // buffer cap dropping its head can take away a row the selection is
    // anchored in. The list is often the same object mutated in place, so
    // the old one says nothing; the built rows' ids do.
    if (_builtRows.anyRemoved((id) => _indexOfLogId(id) != null)) {
      _selectionAreaKey.currentState?.selectableRegion.clearSelection();
    }
    final didSearchTargetChange =
        widget.currentMatchLogIndex != old.currentMatchLogIndex ||
        widget.search != old.search;
    if (didSearchTargetChange && widget.currentMatchLogIndex != null) {
      _scrollToMatch(widget.currentMatchLogIndex!);
    }
    if (widget.logs.isEmpty && old.logs.isNotEmpty) {
      _largestBuiltMessageWidth = 0;
    }
    if (!identical(widget.logs, old.logs)) _scheduleHeaderDateRefresh();
    if (!mapEquals(widget.columnWidths, old.columnWidths)) {
      _widths = Map.of(widget.columnWidths);
    }
    if (!setEquals(widget.hiddenColumns, old.hiddenColumns)) {
      _hiddenColumns = Set.of(widget.hiddenColumns);
      _largestBuiltMessageWidth = 0;
    }
    if (widget.scrollController != old.scrollController) {
      old.scrollController.removeListener(_handleVerticalScroll);
      widget.scrollController.addListener(_handleVerticalScroll);
    }
    if (!widget.rowSelectionMode && old.rowSelectionMode) {
      _resetDragSelectionState();
    }
    if (widget.selectedRowIndices.isNotEmpty &&
        old.selectedRowIndices.isEmpty) {
      widget.onSelectedTextChanged?.call(null);
    }
  }

  @override
  void dispose() {
    _flushPendingWidths();
    _horizontalScrollController.dispose();
    _ownListController?.dispose();
    widget.scrollController.removeListener(_handleVerticalScroll);
    PreferencesService.logFontSizeListenable.removeListener(_onFontSizeChanged);
    _timestampHeaderDate.dispose();
    super.dispose();
  }

  Rect? get _dragSelectionRect {
    final start = _dragStartLocalPosition;
    final current = _dragCurrentLocalPosition;
    if (!_isDraggingRowSelection || start == null || current == null) {
      return null;
    }
    return Rect.fromPoints(start, current);
  }

  void _onFontSizeChanged() {
    if (!mounted) return;
    // Changing font size affects measurements — force rebuild so sizes recalc.
    setState(() {
      _largestBuiltMessageWidth = 0;
    });
  }

  /// Scrolls so the matched row is visible.
  ///
  /// **Strategy**: First check if the target row is already built (common
  /// when the next match is close to the current one). If so, just use
  /// [Scrollable.ensureVisible] — no jumping required.
  ///
  /// If the row isn't built, estimate a scroll offset relative to the last
  /// known position (proportional jump based on index delta). Only fall
  /// back to a full fraction-based jump when we have no prior anchor.
  /// Then retry up to a few frames until the key appears.
  Future<void> _scrollToMatch(int index) async {
    if (!widget.scrollController.hasClients) return;
    final totalItems = widget.logs.length;
    if (totalItems == 0) return;

    final sc = widget.scrollController;

    // Called from didUpdateWidget, before the new logs are laid out, so the
    // list's extents can still hold the old count; revealing an index past it
    // throws a RangeError (FLUTTER-12). Let the layout catch up first.
    if (!_listController.isAttached || index >= _listController.numberOfItems) {
      await WidgetsBinding.instance.endOfFrame;
      if (!mounted ||
          !sc.hasClients ||
          !_listController.isAttached ||
          index >= _listController.numberOfItems) {
        return;
      }
    }

    // // 1. Fast path: row already on screen — no jump needed.
    // await WidgetsBinding.instance.endOfFrame;
    // if (!mounted) return;
    // final ctxFast = _currentMatchKey.currentContext;
    // if (ctxFast != null && ctxFast.mounted) {
    //   await Scrollable.ensureVisible(
    //     ctxFast,
    //     duration: const Duration(milliseconds: 150),
    //     alignment: 0.4,
    //     curve: Curves.easeOut,
    //   );
    //   return;
    // }

    // A jump, not animateToItem: that asks for [index] again on every frame
    // of its glide and throws a RangeError if the list shrinks under it, as
    // a filter typed while matches are stepped through can (FLUTTER-HS). It
    // can't be cancelled, and was only 100 ms.
    _listController.jumpToItem(
      index: index,
      scrollController: sc,
      alignment: 0.3,
    );

    for (var attempt = 0; attempt < 6; attempt++) {
      await WidgetsBinding.instance.endOfFrame;
      if (!mounted) return;
      if (_revealCurrentMatchHorizontally(index)) {
        return;
      }
    }
  }

  void _handleVerticalScroll() {
    _refreshVisibleRowBounds();
    _scheduleHeaderDateRefresh();
    final localPosition = _dragCurrentLocalPosition;
    if (_isDraggingRowSelection && localPosition != null) {
      _applyDragSelectionForLocalPosition(localPosition);
    }
  }

  LogColumn? get _lastVisibleColumn {
    for (final col in LogColumn.values.reversed) {
      if (_isVisible(col)) {
        return col;
      }
    }
    return null;
  }

  double get _fixedColumnsExtent {
    var width = kSelectionColumnWidth + kColumnSpacing;
    for (final col in _visibleFixedColumns) {
      width += _widthOf(col) + kColumnSpacing;
    }
    return width;
  }

  void _endRowSelectionDrag([int? pointer]) {
    if (pointer != null && _dragSelectionPointer != pointer) return;
    if (!_isDraggingRowSelection && _dragSelectionPointer == null) return;
    setState(_resetDragSelectionState);
  }

  bool _isSelectableRowIndex(int index) {
    return index >= 0 &&
        index < widget.logs.length &&
        widget.logs[index].isUserSelectable;
  }

  void _startRowSelectionDrag(int index, PointerDownEvent event) {
    if ((event.buttons & kPrimaryButton) == 0) {
      _endRowSelectionDrag(event.pointer);
      return;
    }
    if (widget.onRowSelectionStart == null) {
      _endRowSelectionDrag(event.pointer);
      return;
    }

    widget.onLogRowTap?.call();
    final localPosition = _globalToViewportLocal(event.position);
    final startIndex = localPosition != null
        ? (_indexForViewportY(localPosition.dy) ?? index)
        : index;
    if (!_isSelectableRowIndex(startIndex)) {
      _endRowSelectionDrag(event.pointer);
      return;
    }
    final shouldSelect = widget.onRowSelectionStart?.call(
      startIndex,
      shiftPressed: HardwareKeyboard.instance.isShiftPressed,
    );
    if (shouldSelect == null) {
      _endRowSelectionDrag(event.pointer);
      return;
    }

    final baseSelection = Set<int>.of(widget.selectedRowIndices);
    if (shouldSelect) {
      baseSelection.add(startIndex);
    } else {
      baseSelection.remove(startIndex);
    }

    setState(() {
      _isDraggingRowSelection = true;
      _dragSelectionValue = shouldSelect;
      _dragSelectionPointer = event.pointer;
      _dragStartIndex = startIndex;
      _dragCurrentIndex = startIndex;
      _dragStartLocalPosition = localPosition;
      _dragCurrentLocalPosition = localPosition;
      _dragBaseSelection = Set<int>.of(baseSelection);
      _dragAppliedSelection = Set<int>.of(baseSelection);
    });
  }

  void _extendRowSelectionDrag(int index, PointerMoveEvent event) {
    if (!widget.rowSelectionMode && !_isDraggingRowSelection) {
      _endRowSelectionDrag(event.pointer);
      return;
    }
    if (!_isDraggingRowSelection) return;
    if (_dragSelectionPointer != event.pointer) return;
    if ((event.buttons & kPrimaryButton) == 0) {
      _endRowSelectionDrag(event.pointer);
      return;
    }
    final localPosition = _globalToViewportLocal(event.position);
    if (localPosition == null) return;
    _applyDragSelectionForLocalPosition(localPosition);
  }

  double _messageColumnWidth(double viewportWidth) {
    if (!_isVisible(LogColumn.message)) return 0;
    if (widget.wrapText) {
      return math.max(kMessageMinWidth, viewportWidth - _fixedColumnsExtent);
    }
    return math.max(
      LogViewer.defaultUnwrappedMessageWidth,
      math.max(_largestBuiltMessageWidth, _widths[LogColumn.message.name] ?? 0),
    );
  }

  double _measureMessageWidth(String message) {
    var widestLine = 0.0;
    for (final line in message.split('\n')) {
      widestLine = math.max(widestLine, _measureTextWidth(line, _monoStyle));
    }
    return widestLine + kMessageHorizontalPadding;
  }

  double _measureTextWidth(String text, TextStyle style) {
    _messageWidthPainter.textScaler = _textScaler;
    _messageWidthPainter.text = TextSpan(
      text: text.isEmpty ? ' ' : text,
      style: style,
    );
    _messageWidthPainter.layout();
    return _messageWidthPainter.width;
  }

  double _columnStart(LogColumn column) {
    var offset = kSelectionColumnWidth + kColumnSpacing;

    for (final visibleColumn in _visibleFixedColumns) {
      if (visibleColumn == column) {
        return offset;
      }
      offset += _widthOf(visibleColumn) + kColumnSpacing;
    }

    return offset;
  }

  _HorizontalRevealTarget? _currentMatchTarget(int index) {
    if (index < 0 || index >= widget.logs.length) return null;

    final pattern = _searchPattern;
    if (!pattern.isActive || !pattern.isValid) return null;

    final log = widget.logs[index];
    if (log.isSpecialEntry) {
      final match = pattern.firstMatch(log.specialSearchableText);
      if (match != null) {
        return const _HorizontalRevealTarget(left: 0, right: 320);
      }
      return null;
    }

    final visibleColumns = [
      ..._visibleFixedColumns,
      if (_isVisible(LogColumn.message)) LogColumn.message,
    ];

    for (final column in visibleColumns) {
      final value = log.valueForColumn(column);
      final match = pattern.firstMatch(value);
      if (match == null) continue;
      // The timestamp's date is drawn at zero width (LogRow._timestampCell).
      final hiddenPrefix = column == LogColumn.timestamp
          ? LogTimestampParts.tryParse(value)?.datePrefix.length ?? 0
          : 0;

      final columnStart = _columnStart(column);
      if (column == LogColumn.level) {
        return _HorizontalRevealTarget(
          left: columnStart,
          right: columnStart + _widthOf(column),
        );
      }

      final padding = 8.0;
      final linePrefix = _linePrefixUntilMatch(
        value,
        match.start,
      ).substring(math.min(hiddenPrefix, match.start));
      final matchedLineText = _matchedLineSegment(
        value,
        match.start,
        match.end,
      );
      final textLeft =
          columnStart + padding + _measureTextWidth(linePrefix, _monoStyle);
      final textRight =
          textLeft +
          math.max(_measureTextWidth(matchedLineText, _monoStyle), 24.0);
      return _HorizontalRevealTarget(left: textLeft, right: textRight);
    }

    return null;
  }

  String _linePrefixUntilMatch(String text, int matchStart) {
    final lastLineBreak = text.lastIndexOf('\n', math.max(0, matchStart - 1));
    final lineStart = lastLineBreak == -1 ? 0 : lastLineBreak + 1;
    return text.substring(lineStart, matchStart);
  }

  String _matchedLineSegment(String text, int matchStart, int matchEnd) {
    final lineBreakIndex = text.indexOf('\n', matchStart);
    final lineEnd = lineBreakIndex == -1 ? text.length : lineBreakIndex;
    return text.substring(matchStart, math.min(matchEnd, lineEnd));
  }

  bool _revealCurrentMatchHorizontally(int index) {
    if (!_horizontalScrollController.hasClients) return false;

    final target = _currentMatchTarget(index);
    if (target == null) return false;

    final position = _horizontalScrollController.position;
    final viewportWidth = position.viewportDimension;
    final currentOffset = _horizontalScrollController.offset;
    final minOffset = math.max(0.0, target.left - 24);
    final maxOffset = math.max(0.0, target.right + 48 - viewportWidth);

    var desiredOffset = currentOffset;
    if (target.left < currentOffset + 24) {
      desiredOffset = minOffset;
    } else if (target.right > currentOffset + viewportWidth - 48) {
      desiredOffset = maxOffset;
    }

    final clampedOffset = desiredOffset.clamp(0.0, position.maxScrollExtent);
    if ((clampedOffset - currentOffset).abs() < 1) {
      return true;
    }

    _horizontalScrollController.animateTo(
      clampedOffset,
      duration: const Duration(milliseconds: 180),
      curve: Curves.easeOut,
    );
    return true;
  }

  void _scheduleMessageWidthRefresh() {
    if (_messageWidthRefreshScheduled) return;
    _messageWidthRefreshScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _messageWidthRefreshScheduled = false;
      if (!mounted) return;
      setState(() {});
    });
  }

  void _recordBuiltMessageWidth(String message, [LogRepeat? repeat]) {
    if (widget.wrapText || !_isVisible(LogColumn.message)) return;
    var measuredWidth = _measureMessageWidth(message);
    if (repeat != null) {
      // The chip trails the message's last line; room for its text, its
      // padding and the gap before it.
      final lastLine = message.substring(message.lastIndexOf('\n') + 1);
      measuredWidth = math.max(
        measuredWidth,
        _measureTextWidth(
              '$lastLine ${LogRow.repeatChipText(repeat)}',
              _monoStyle,
            ) +
            kMessageHorizontalPadding +
            32,
      );
    }
    if (measuredWidth <= _largestBuiltMessageWidth) return;
    _largestBuiltMessageWidth = measuredWidth;
    _scheduleMessageWidthRefresh();
  }

  double _contentWidth(double viewportWidth) {
    final width =
        _fixedColumnsExtent +
        _messageColumnWidth(viewportWidth) +
        (!_isVisible(LogColumn.message) || widget.wrapText
            ? 0
            : kColumnDragHandleWidth);
    return math.max(viewportWidth, width);
  }

  /// Saves a width change still sitting in the debounce timer.
  ///
  /// Called from [dispose], where the element tree is locked: notifying the
  /// controller synchronously would `setState()` ancestors mid-unmount, so the
  /// callback is deferred to a microtask (runs once the frame is done). Fires
  /// only when a save is actually pending — an unmount with no pending resize
  /// must not push (identical) widths back into the controller and trigger a
  /// pointless rebuild of the whole pane.
  void _flushPendingWidths() {
    final timer = _saveWidthsTimer;
    _saveWidthsTimer = null;
    if (timer == null || !timer.isActive) return;
    timer.cancel();
    final onColumnWidthsChanged = widget.onColumnWidthsChanged;
    if (onColumnWidthsChanged == null) return;
    final widths = Map.of(_widths);
    scheduleMicrotask(() => onColumnWidthsChanged(widths));
  }

  void _debounceSaveWidths() {
    _saveWidthsTimer?.cancel();
    _saveWidthsTimer = Timer(const Duration(milliseconds: 500), () {
      widget.onColumnWidthsChanged?.call(Map.of(_widths));
    });
  }

  bool _isVisible(LogColumn col) => !_hiddenColumns.contains(col.name);

  List<LogColumn> get _visibleFixedColumns =>
      LogColumn.values.where((c) => !c.isExpandable && _isVisible(c)).toList();

  double _widthOf(LogColumn col) => _widths[col.name] ?? col.defaultWidth;

  void _updateWidth(LogColumn col, double dx) {
    setState(() {
      _widths[col.name] = (_widthOf(col) + dx).clamp(
        LogColumn.minWidth,
        col.maxWidth,
      );
    });
    _debounceSaveWidths();
  }

  void _updateMessageWidth(double dx, double currentWidth) {
    setState(() {
      _widths[LogColumn.message.name] = math.max(
        kMessageMinWidth,
        currentWidth + dx,
      );
    });
    _debounceSaveWidths();
  }

  void _showColumnVisibilityMenu(BuildContext context, Offset position) {
    // A single item holding the whole list: [PopupMenuItem]s close the menu on
    // tap, so the rows handle their own taps and the menu stays open until it
    // is dismissed.
    //
    // The parent re-keys the viewer whenever the hidden set changes, so the
    // first toggle disposes this State while its popup is still up. Capture
    // the callback here: routing later toggles through the dead State would
    // drop them, leaving the checkboxes flipping with no columns to match.
    final onHiddenColumnsChanged = widget.onHiddenColumnsChanged;
    var latestHidden = Set.of(_hiddenColumns);
    showMenu<void>(
      context: context,
      position: menuPositionAt(position),
      items: [
        PopupMenuItem<void>(
          padding: EdgeInsets.zero,
          child: ColumnVisibilityMenu(
            columns: LogColumn.values.where((c) => !c.isExpandable).toList(),
            hiddenColumns: _hiddenColumns,
            isIos: widget.isIos,
            onChanged: (hidden) {
              latestHidden = Set.of(hidden);
              _applyHiddenColumns(hidden);
              onHiddenColumnsChanged?.call(Set.of(hidden));
              if (PreferencesService.rememberHiddenColumns) {
                PreferencesService.hiddenColumns = latestHidden;
              }
            },
            rememberForNewTabs: PreferencesService.rememberHiddenColumns,
            // Opting back in adopts what this tab shows right now; opting out
            // keeps the stored default untouched (Settings can reset it).
            onRememberForNewTabsChanged: (remember) {
              PreferencesService.rememberHiddenColumns = remember;
              if (remember) PreferencesService.hiddenColumns = latestHidden;
            },
          ),
        ),
      ],
    );
  }

  /// Mirrors the popup's hidden set locally. No-op once this State is gone —
  /// the replacement is built from the parent's set, which is authoritative.
  void _applyHiddenColumns(Set<String> hidden) {
    if (!mounted) return;
    setState(() {
      _hiddenColumns = Set.of(hidden);
      // Column widths change the space left for the message column.
      _largestBuiltMessageWidth = 0;
    });
  }

  void _registerRowContext(int index, BuildContext context) {
    _rowContexts[index] = context;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _rowContexts[index] != context) return;
      _updateRowBoundsForContext(index, context);
      _scheduleHeaderDateRefresh();
    });
  }

  /// Re-reads the header's date once the current callbacks are done — every
  /// row measured in this frame's post-frame pass, say. A microtask rather
  /// than another post-frame callback: that would wait for a frame nothing
  /// may schedule. Batched, since a scroll or a burst of rows asks many
  /// times at once.
  void _scheduleHeaderDateRefresh() {
    if (_headerDateRefreshScheduled) return;
    _headerDateRefreshScheduled = true;
    scheduleMicrotask(() {
      _headerDateRefreshScheduled = false;
      if (!mounted) return;
      _timestampHeaderDate.value = _topVisibleDateLabel();
    });
  }

  /// The date of the first visible row whose timestamp has one, looking a
  /// few rows down past special entries or odd lines; null when none do.
  String? _topVisibleDateLabel() {
    if (!_isVisible(LogColumn.timestamp)) return null;
    final logs = widget.logs;
    if (logs.isEmpty) return null;
    final year = DateTime.now().year;
    String? labelAt(int index) =>
        LogTimestampParts.tryParse(logs[index].timestamp.trim())
            ?.dateLabel(currentYear: year);

    var looked = 0;
    for (final MapEntry(key: index, value: rect) in _rowBoundsByIndex.entries) {
      if (rect.bottom <= 0 || index >= logs.length) continue;
      final label = labelAt(index);
      if (label != null || ++looked >= 8) return label;
    }
    // Rows not measured yet (the first frame): the oldest line.
    return _rowBoundsByIndex.isEmpty ? labelAt(0) : null;
  }

  void _unregisterRowContext(int index, BuildContext context) {
    if (_rowContexts[index] == context) {
      _rowContexts.remove(index);
      _rowBoundsByIndex.remove(index);
    }
  }

  void _refreshVisibleRowBounds() {
    final staleIndices = <int>[];
    for (final entry in _rowContexts.entries) {
      final updated = _updateRowBoundsForContext(entry.key, entry.value);
      if (!updated) {
        staleIndices.add(entry.key);
      }
    }
    for (final index in staleIndices) {
      _rowContexts.remove(index);
      _rowBoundsByIndex.remove(index);
    }
  }

  bool _updateRowBoundsForContext(int index, BuildContext context) {
    final rect = _measureRowRect(context);
    if (rect == null) return false;
    _rowBoundsByIndex[index] = rect;
    return true;
  }

  Rect? _measureRowRect(BuildContext rowContext) {
    final viewportContext = _rowViewportKey.currentContext;
    if (!mounted || viewportContext == null || !viewportContext.mounted) {
      return null;
    }
    if (!rowContext.mounted) {
      return null;
    }
    final viewportRenderBox = viewportContext.findRenderObject() as RenderBox?;
    final rowRenderBox = rowContext.findRenderObject() as RenderBox?;
    if (viewportRenderBox == null ||
        rowRenderBox == null ||
        !viewportRenderBox.attached ||
        !rowRenderBox.attached ||
        // A row built but not yet laid out (a hidden pane, a frame cut
        // short) has no size to measure.
        !viewportRenderBox.hasSize ||
        !rowRenderBox.hasSize) {
      return null;
    }

    final topLeft = rowRenderBox.localToGlobal(
      Offset.zero,
      ancestor: viewportRenderBox,
    );
    final bottomRight = rowRenderBox.localToGlobal(
      rowRenderBox.size.bottomRight(Offset.zero),
      ancestor: viewportRenderBox,
    );
    return Rect.fromPoints(topLeft, bottomRight);
  }

  Offset? _globalToViewportLocal(Offset globalPosition) {
    final viewportContext = _rowViewportKey.currentContext;
    if (!mounted || viewportContext == null || !viewportContext.mounted) {
      return null;
    }
    final viewportRenderBox = viewportContext.findRenderObject() as RenderBox?;
    if (viewportRenderBox == null || !viewportRenderBox.attached) {
      return null;
    }
    return viewportRenderBox.globalToLocal(globalPosition);
  }

  int? _indexForViewportY(double viewportY) {
    if (_rowBoundsByIndex.isEmpty) return null;

    int? previousIndex;
    Rect? previousRect;
    for (final entry in _rowBoundsByIndex.entries) {
      final rect = entry.value;
      if (viewportY < rect.top) {
        if (previousRect == null) {
          return entry.key;
        }
        final distanceToPrevious = (viewportY - previousRect.bottom).abs();
        final distanceToCurrent = (rect.top - viewportY).abs();
        return distanceToPrevious <= distanceToCurrent
            ? previousIndex
            : entry.key;
      }
      if (viewportY <= rect.bottom) {
        return entry.key;
      }
      previousIndex = entry.key;
      previousRect = rect;
    }
    return previousIndex;
  }

  Set<int> _selectionForDragRange(int currentIndex) {
    final startIndex = _dragStartIndex;
    if (startIndex == null) {
      return Set<int>.of(_dragAppliedSelection);
    }

    final rangeStart = math.min(startIndex, currentIndex);
    final rangeEnd = math.max(startIndex, currentIndex);
    final selection = Set<int>.of(_dragBaseSelection);
    for (var index = rangeStart; index <= rangeEnd; index++) {
      if (!_isSelectableRowIndex(index)) {
        continue;
      }
      if (_dragSelectionValue) {
        selection.add(index);
      } else {
        selection.remove(index);
      }
    }
    return selection;
  }

  void _applySelectedRows(Set<int> desiredSelection) {
    final changed = !setEquals(_dragAppliedSelection, desiredSelection);
    if (!changed) return;

    if (widget.onSelectedRowsChanged != null) {
      widget.onSelectedRowsChanged!(desiredSelection);
    } else {
      final additions = desiredSelection.difference(_dragAppliedSelection);
      final removals = _dragAppliedSelection.difference(desiredSelection);
      for (final index in additions) {
        widget.onRowSelectionChanged?.call(index, true);
      }
      for (final index in removals) {
        widget.onRowSelectionChanged?.call(index, false);
      }
    }
    _dragAppliedSelection = Set<int>.of(desiredSelection);
  }

  void _applyDragSelectionForLocalPosition(Offset localPosition) {
    final currentIndex =
        _indexForViewportY(localPosition.dy) ??
        _dragCurrentIndex ??
        _dragStartIndex;
    setState(() {
      _dragCurrentLocalPosition = localPosition;
      _dragCurrentIndex = currentIndex;
    });

    if (currentIndex == null) return;
    final desiredSelection = _selectionForDragRange(currentIndex);
    _applySelectedRows(desiredSelection);
  }

  void _resetDragSelectionState() {
    _isDraggingRowSelection = false;
    _dragSelectionPointer = null;
    _dragSelectionValue = false;
    _dragStartIndex = null;
    _dragCurrentIndex = null;
    _dragStartLocalPosition = null;
    _dragCurrentLocalPosition = null;
    _dragBaseSelection = <int>{};
    _dragAppliedSelection = <int>{};
  }

  Widget _buildSelectionContextMenu(
    BuildContext context,
    SelectableRegionState selectableRegionState,
  ) {
    final buttonItems = buildLogViewerContextMenuItems(
      rowSelectionMode: widget.rowSelectionMode,
      defaultSelectableRegionButtonItems:
          selectableRegionState.contextMenuButtonItems,
      onCopyAll: () {
        ContextMenuController.removeAny();
        widget.onCopyAll?.call();
      },
      onCopyRow: () {
        ContextMenuController.removeAny();
        widget.onRowCopyAction?.call(null, LogViewerCopyAction.copyRow);
      },
      onCopyMessage: () {
        ContextMenuController.removeAny();
        widget.onRowCopyAction?.call(null, LogViewerCopyAction.copyMessage);
      },
      onCopyTimestampAndMessage: () {
        ContextMenuController.removeAny();
        widget.onRowCopyAction?.call(
          null,
          LogViewerCopyAction.copyTimestampAndMessage,
        );
      },
      onToggleRowSelectionMode: widget.onToggleRowSelectionMode == null
          ? null
          : () {
              ContextMenuController.removeAny();
              widget.onToggleRowSelectionMode?.call();
            },
    );

    return AdaptiveTextSelectionToolbar(
      anchors: selectableRegionState.contextMenuAnchors,
      children: AdaptiveTextSelectionToolbar.getAdaptiveButtons(
        context,
        buttonItems,
      ).toList(),
    );
  }

  Future<void> _showRowCopyMenu({
    required Offset globalPosition,
    required int index,
  }) async {
    final action = await showMenu<LogViewerCopyAction>(
      context: context,
      position: menuPositionAt(globalPosition),
      items: const [
        PopupMenuItem(value: LogViewerCopyAction.copyRow, child: Text('Copy')),
        PopupMenuItem(
          value: LogViewerCopyAction.copyMessage,
          child: Text('Copy message'),
        ),
        PopupMenuItem(
          value: LogViewerCopyAction.copyTimestampAndMessage,
          child: Text('Copy time + message'),
        ),
      ],
    );
    if (action == null) return;
    await widget.onRowCopyAction?.call(index, action);
  }

  Widget _buildRowSelectionToolbar() {
    final count = widget.selectedRowIndices.length;
    final theme = Theme.of(context);

    return Align(
      alignment: Alignment.bottomCenter,
      child: Padding(
        padding: const EdgeInsets.only(bottom: 16),
        child: Material(
          key: const ValueKey('row-selection-toolbar'),
          elevation: 10,
          color: theme.colorScheme.surfaceContainerHighest,
          shadowColor: Colors.black.withValues(alpha: 0.8),
          borderRadius: BorderRadius.circular(20),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: 10,
                  ),
                  child: Text(
                    '${pluralize(count, 'row')} selected',
                    style: theme.textTheme.labelLarge?.copyWith(
                      color: theme.colorScheme.onSurface,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                FilledButton.tonalIcon(
                  onPressed: widget.onClearRowSelection,
                  icon: const Icon(Icons.deselect_outlined),
                  label: const Text('Clear'),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// Brings the line at [index] to the middle of the list, from the
  /// overview ruler. A jump is the user scrolling, so it stops the tail.
  void _jumpToLine(int index) {
    if (!_listController.isAttached ||
        index >= _listController.numberOfItems ||
        !widget.scrollController.hasClients) {
      return;
    }
    widget.onUserScroll?.call();
    _listController.jumpToItem(
      index: index,
      scrollController: widget.scrollController,
      alignment: 0.5,
    );
  }

  @override
  Widget build(BuildContext context) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Expanded(child: _buildListPane(context)),
        LogOverviewRuler(
          logs: widget.logs,
          searchMatches: widget.searchMatchIndices,
          onJumpTo: _jumpToLine,
          headerHeight: context.scaled(28),
        ),
      ],
    );
  }

  Widget _buildListPane(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final viewportWidth = constraints.maxWidth;
        final messageWidth = _messageColumnWidth(viewportWidth);
        final contentWidth = _contentWidth(viewportWidth);
        final logViewport = _buildLogViewport(messageWidth, viewportWidth);

        final innerColumn = Column(
          children: [
            _buildHeader(messageWidth),
            const Divider(height: 1, thickness: 1),
            Expanded(
              child: NotificationListener<ScrollNotification>(
                onNotification: (notification) {
                  if (notification.metrics.axis != Axis.vertical) return false;
                  final isUserScroll =
                      notification is UserScrollNotification ||
                      (notification is ScrollStartNotification &&
                          notification.dragDetails != null) ||
                      (notification is ScrollUpdateNotification &&
                          notification.dragDetails != null) ||
                      (notification is OverscrollNotification &&
                          notification.dragDetails != null);
                  if (isUserScroll) widget.onUserScroll?.call();
                  return false;
                },
                child: GestureDetector(
                  onScaleStart: (details) {
                    _scaleBaseFontSize = PreferencesService.logFontSize;
                  },
                  onScaleUpdate: (details) {
                    if (details.pointerCount < 2) return;
                    final base =
                        _scaleBaseFontSize ?? PreferencesService.logFontSize;
                    PreferencesService.logFontSize = (base * details.scale)
                        .roundToDouble();
                  },
                  onScaleEnd: (_) => _scaleBaseFontSize = null,
                  child: Listener(
                    onPointerDown: widget.rowSelectionMode
                        ? null
                        : (event) {
                            if ((event.buttons & kPrimaryButton) == 0) return;
                            widget.onLogRowTap?.call();
                          },
                    onPointerUp: (event) => _endRowSelectionDrag(event.pointer),
                    onPointerCancel: (event) =>
                        _endRowSelectionDrag(event.pointer),
                    child: Theme(
                      data: widget.rowSelectionMode
                          ? Theme.of(context).copyWith(
                              textSelectionTheme: const TextSelectionThemeData(
                                selectionColor: Colors.transparent,
                              ),
                            )
                          : Theme.of(context),
                      child: KeyedSubtree(
                        key: const ValueKey('log-viewer-selection-area'),
                        child: SelectionArea(
                          key: _selectionAreaKey,
                          onSelectionChanged: (selectedContent) {
                            widget.onSelectedTextChanged?.call(
                              selectedContent?.plainText,
                            );
                          },
                          contextMenuBuilder: (ctx, selectableRegionState) =>
                              _buildSelectionContextMenu(
                                ctx,
                                selectableRegionState,
                              ),
                          child: logViewport,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ],
        );

        // Wrap SingleChildScrollView in a ScrollConfiguration that disables
        // ALL ambient scrollbars. This prevents Flutter's ScrollBehavior from
        // auto-painting a second ghost thumb on desktop/web — our explicit
        // Scrollbar widgets above are the only ones that should render.
        final scrollableContent = ScrollConfiguration(
          behavior: ScrollConfiguration.of(context).copyWith(scrollbars: false),
          child: SingleChildScrollView(
            controller: _horizontalScrollController,
            scrollDirection: Axis.horizontal,
            child: SizedBox(width: contentWidth, child: innerColumn),
          ),
        );

        return Stack(
          children: [
            // Vertical scrollbar — pinned to screen right, vertical axis only.
            Scrollbar(
              controller: widget.scrollController,
              thumbVisibility: true,
              notificationPredicate: (n) => n.metrics.axis == Axis.vertical,
              // Horizontal scrollbar — pinned to screen bottom, shown only when
              // content actually overflows (i.e. wrapText == false).
              child: widget.wrapText
                  ? scrollableContent
                  : Scrollbar(
                      controller: _horizontalScrollController,
                      thumbVisibility: true,
                      notificationPredicate: (n) =>
                          n.metrics.axis == Axis.horizontal,
                      child: scrollableContent,
                    ),
            ),
            // Column-visibility button — always pinned top-right.
            Positioned(
              top: 0,
              right: 0,
              height: context.scaled(29),
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 8),
                color: Theme.of(context).colorScheme.surfaceContainerHighest,
                child: Tooltip(
                  message: 'Column visibility',
                  child: InkWell(
                    child: Icon(
                      Icons.view_column_outlined,
                      size: 16,
                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                    ),
                    onTap: () {
                      final renderBox =
                          context.findRenderObject() as RenderBox?;
                      final offset =
                          renderBox?.localToGlobal(Offset.zero) ?? Offset.zero;
                      final size = renderBox?.size ?? Size.zero;
                      _showColumnVisibilityMenu(
                        context,
                        Offset(offset.dx + size.width - 4, offset.dy + 28),
                      );
                    },
                  ),
                ),
              ),
            ),
            if (widget.selectedRowIndices.isNotEmpty)
              _buildRowSelectionToolbar(),
          ],
        );
      },
    );
  }

  Widget _buildHeader(double messageWidth) {
    // Column titles label the data; they shouldn't outweigh it.
    final headerStyle = _applyFont(context.eaglyTheme.logHeaderStyle)
        .copyWith(color: context.eaglyTheme.secondaryTextColor);
    return LogViewerHeader(
      rowSelectionMode: widget.rowSelectionMode,
      headerStyle: headerStyle,
      visibleFixedColumns: _visibleFixedColumns,
      messageVisible: _isVisible(LogColumn.message),
      messageWidth: messageWidth,
      wrapText: widget.wrapText,
      widthOf: _widthOf,
      onFixedColumnResize: _updateWidth,
      onMessageResize: (dx) => _updateMessageWidth(dx, messageWidth),
      onShowColumnVisibilityMenu: (position) =>
          _showColumnVisibilityMenu(context, position),
      isIos: widget.isIos,
      timestampDate: _timestampHeaderDate,
    );
  }

  Widget _buildLogRow(
    LogEntry log,
    int index,
    double messageWidth,
    double viewportWidth,
    LogRepeat? repeat,
  ) {
    final onToggleRepeat = widget.onToggleRepeat;
    return LogRow(
      repeat: repeat,
      onToggleRepeat: repeat == null || onToggleRepeat == null
          ? null
          : () => onToggleRepeat(index),
      key: widget.currentMatchLogIndex == index ? _currentMatchKey : null,
      log: log,
      index: index,
      messageWidth: messageWidth,
      isSelected: widget.selectedRowIndices.contains(index),
      widthOf: _widthOf,
      isVisible: _isVisible,
      lastVisibleColumn: _lastVisibleColumn,
      search: widget.search,
      currentMatchLogIndex: widget.currentMatchLogIndex,
      wrapText: widget.wrapText,
      monoStyle: _monoStyle,
      wholeRowSelectionEnabled: widget.rowSelectionMode,
      allowSelectionStart: log.isUserSelectable,
      onRowSelectionChanged: () =>
          widget.onRowSelectionChanged?.call(index, false),
      onSelectionPointerDown: (event) => _startRowSelectionDrag(index, event),
      onSelectionPointerMove: (event) => _extendRowSelectionDrag(index, event),
      onRowContextMenuRequested: (globalPosition) {
        _showRowCopyMenu(globalPosition: globalPosition, index: index);
      },
      contentValueForColumn: (col) =>
          log.valueForColumn(col, isIos: widget.isIos),
      specialRowWidth: viewportWidth,
    );
  }

  Widget _buildLogViewport(double messageWidth, double viewportWidth) {
    final selectionRect = _dragSelectionRect;
    return Stack(
      key: _rowViewportKey,
      fit: StackFit.expand,
      children: [
        _buildLogList(messageWidth, viewportWidth),
        if (selectionRect != null)
          Positioned.fromRect(
            rect: selectionRect,
            child: IgnorePointer(
              child: Container(
                key: const ValueKey('row-selection-rect'),
                decoration: BoxDecoration(
                  color: Theme.of(context).colorScheme.primary
                      .withValues(alpha: 0.12),
                  border: Border.all(
                    color: Theme.of(context).colorScheme.primary,
                    width: 1,
                  ),
                  borderRadius: BorderRadius.circular(4),
                ),
              ),
            ),
          ),
      ],
    );
  }

  Widget _buildLogList(double messageWidth, double viewportWidth) {
    final monoStyle = _monoStyle;
    // A CustomScrollView rather than SuperListView, which can't pass
    // layoutKeptAliveChildren. A row holding part of the text selection (a
    // click leaves a collapsed one) is kept alive when it leaves the cache
    // area. Unless the list keeps laying it out it has no paint transform, so
    // the selection loses that edge's point and ⇧-arrows or ⌘A throw
    // (FLUTTER-A3, -4A); and text rebuilt inside it is never laid out, which
    // the next selectable update sorts by size (FLUTTER-B).
    return CustomScrollView(
      controller: widget.scrollController,
      semanticChildCount: widget.logs.length,
      slivers: [_buildLogSliver(messageWidth, viewportWidth, monoStyle)],
    );
  }

  Widget _buildLogSliver(
    double messageWidth,
    double viewportWidth,
    TextStyle monoStyle,
  ) {
    return SuperSliverList.builder(
      listController: _listController,
      layoutKeptAliveChildren: true,
      // SuperListView's default; the sliver's own is to delay.
      delayPopulatingCacheArea: false,
      // The package's default guess is 100 px a row, five times a real log
      // line, which inflated the scroll extent of every unmeasured row.
      extentEstimation: (index, _) {
        final logs = widget.logs;
        return LogRow.estimateHeight(
          message: index != null && index < logs.length
              ? logs[index].message
              : '',
          monoStyle: monoStyle,
          wrapText: widget.wrapText,
          messageWidth: messageWidth,
          textScaler: _textScaler,
        );
      },
      itemCount: widget.logs.length,
      // A row that only moved — the head was evicted, a filter kept it —
      // keeps its element, so the text selection in it survives and its
      // selectables aren't torn down and re-registered every flush.
      findChildIndexCallback: (key) =>
          key is ValueKey<int> ? _indexOfLogId(key.value) : null,
      itemBuilder: (_, i) {
        final log = widget.logs[i];
        final repeat = widget.repeatAt?.call(i);
        _recordBuiltMessageWidth(log.message, repeat);
        return _RowBoundsReporter(
          index: i,
          key: ValueKey<int>(log.id),
          onMounted: _registerRowContext,
          onUnmounted: _unregisterRowContext,
          child: BuiltRowMarker(
            id: log.id,
            registry: _builtRows,
            child: _buildLogRow(log, i, messageWidth, viewportWidth, repeat),
          ),
        );
      },
    );
  }

  /// Index of the entry with [id] in [LogViewer.logs], or null.
  ///
  /// Ids come from one increasing counter and lists keep buffer order, so
  /// this is a binary search. An entry appended a little out of creation
  /// order (a parser holding a multi-line entry while a status line goes
  /// in) is still found by the scan around where the search ends.
  int? _indexOfLogId(int id) {
    final logs = widget.logs;
    var low = 0;
    var high = logs.length - 1;
    while (low <= high) {
      final mid = (low + high) >> 1;
      final midId = logs[mid].id;
      if (midId == id) return mid;
      if (midId < id) {
        low = mid + 1;
      } else {
        high = mid - 1;
      }
    }
    final end = math.min(logs.length, low + _idScanWindow);
    for (var i = math.max(0, low - _idScanWindow); i < end; i++) {
      if (logs[i].id == id) return i;
    }
    return null;
  }

  static const int _idScanWindow = 64;
}

class const _HorizontalRevealTarget({
  required final double left,
  required final double right,
});

class const _RowBoundsReporter({
  required final int index,
  required final void Function(int index, BuildContext context) onMounted,
  required final void Function(int index, BuildContext context) onUnmounted,
  required final Widget child,
  required super.key,
}) extends StatefulWidget {
  @override
  State<_RowBoundsReporter> createState() => _RowBoundsReporterState();
}

class _RowBoundsReporterState extends State<_RowBoundsReporter> {
  @override
  void initState() {
    super.initState();
    _reportMounted();
  }

  @override
  void didUpdateWidget(covariant _RowBoundsReporter oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.index != widget.index) {
      widget.onUnmounted(oldWidget.index, context);
    }
    _reportMounted();
  }

  @override
  void dispose() {
    widget.onUnmounted(widget.index, context);
    super.dispose();
  }

  void _reportMounted() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      widget.onMounted(widget.index, context);
    });
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
