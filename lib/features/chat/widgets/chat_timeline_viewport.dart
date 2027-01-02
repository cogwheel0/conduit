import 'dart:async';
import 'dart:math' as math;

import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:flutter/foundation.dart' show listEquals, visibleForTesting;
import 'package:material_ui/material_ui.dart';
import 'package:flutter/rendering.dart'
    show
        MatrixUtils,
        RenderBox,
        RenderObject,
        RenderSliver,
        RenderViewport,
        ScrollCacheExtent,
        ScrollDirection;

import 'package:conduit_core/database/models/chat_transcript_window.dart';

import 'package:conduit_core/utils/debug_logger.dart';

import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/widgets/markdown/renderer/chunked_block_column.dart'
    show BlocksFromTheEnd;
import '../../../shared/widgets/sidebar_layout_contract.dart';
import 'answer_words.dart'
    show
        AnswerComesNotification,
        AnswerNotification,
        AnswerVersionNotification,
        AnswerWholeNotification;
import 'chat_row_extent_index.dart';
import 'chat_timeline_metrics.dart';
import 'chat_timeline_reserve.dart';
import 'chat_timeline_row.dart';
import 'chat_timeline_sliver_list.dart';
import 'chat_timeline_spring.dart';
import 'held_line.dart';
import 'painted_when.dart';

export 'chat_row_extent_memory.dart';
export 'chat_timeline_metrics.dart';

@visibleForTesting
const int debugChatTimelineInitialPositionMaxAttempts = 12;

@visibleForTesting
const double debugChatTimelineTrailingRefreshThreshold = 72;

const Duration _trailingRefreshTimeout = Duration(seconds: 20);

/// Builds the row at [sourceIndex] in the original [ChatTimelineViewport.messageIds].
///
/// The viewport defensively removes duplicate IDs for rendering and semantics,
/// but preserves this raw source index so callers keep their source-list
/// mapping.
typedef ChatTimelineRowBuilder = Widget Function(
  BuildContext context,
  int sourceIndex,
);

class _TimelineRowKey extends ValueKey<String> {
  const _TimelineRowKey(super.value);
}

/// Corrects the timeline's offset while Flutter resolves new content
/// dimensions, before paint.
///
/// A normal [ScrollController] learns about a growing sliver through a metrics
/// notification after the frame has painted. Correcting there leaves one frame
/// where the content has jumped. This position asks the viewport state for the
/// corrected offset in the same layout pass instead.
class _ChatTimelineScrollController extends ScrollController {
  _ChatTimelineScrollController(this._layout);

  final _ChatTimelineViewportState _layout;

  @override
  ScrollPosition createScrollPosition(
    ScrollPhysics physics,
    ScrollContext context,
    ScrollPosition? oldPosition,
  ) {
    return _ChatTimelineScrollPosition(
      physics: physics,
      context: context,
      initialPixels: initialScrollOffset,
      keepScrollOffset: keepScrollOffset,
      oldPosition: oldPosition,
      debugLabel: debugLabel,
      layout: _layout,
    );
  }
}

class _ChatTimelineScrollPosition extends ScrollPositionWithSingleContext {
  _ChatTimelineScrollPosition({
    required super.physics,
    required super.context,
    super.initialPixels,
    super.keepScrollOffset,
    super.oldPosition,
    super.debugLabel,
    required _ChatTimelineViewportState layout,
  }) : _layout = layout;

  static const double _epsilon = 0.5;

  final _ChatTimelineViewportState _layout;

  double? pendingMcpScrollOffset;

  bool _resolvedThisLayout = false;

  /// [pixels] when the last layout accepted the content dimensions.
  double? _settledPixels;

  /// How far the page was moved since: that far from where they are laid out
  /// the rows will be.
  double get movedSinceLayout => switch (_settledPixels) {
    final settled? => pixels - settled,
    null => 0,
  };

  /// The velocity of a spring move under way, or zero.
  double get springVelocity => switch (activity) {
    final SpringScrollActivity spring => spring.velocity,
    _ => 0,
  };

  void prepareForRecenter() {
    goIdle();
    correctBy(-pixels);
    notifyListeners();
  }

  @override
  void correctPixels(double value) {
    final shift = hasPixels ? value - pixels : 0.0;
    super.correctPixels(value);
    if (activity case final SpringScrollActivity spring) spring.shiftBy(shift);
  }

  /// Of the rows, where one comes in or grows above what is held.
  @override
  void correctBy(double correction) {
    super.correctBy(correction);
    if (activity case final SpringScrollActivity spring) {
      spring.shiftBy(correction);
    }
  }

  @override
  bool applyContentDimensions(double minScrollExtent, double maxScrollExtent) {
    if (!hasViewportDimension) {
      return super.applyContentDimensions(minScrollExtent, maxScrollExtent);
    }
    _resolvedThisLayout = false;
    final settled = super.applyContentDimensions(
      minScrollExtent,
      _layout._reachOf(
        this,
        _layout._resolveMaxScrollExtent(
          minScrollExtent,
          maxScrollExtent,
          viewportDimension,
        ),
      ),
    );
    // The reserve can shrink with the extent unchanged, which notifies no
    // metrics but moves the latest.
    _layout
      .._scheduleReserveExhaustionReport()
      .._scheduleLatestDistanceReport();
    if (settled && !_resolvedThisLayout && pixels == _settledPixels) {
      // Flutter asks for a correction only when an extent changed, but rows
      // can trade height around the reading row and leave them equal. Only
      // the rows moved, so the same rules apply.
      final metrics = copyWith();
      final target = _layout._resolveLayoutOffset(
        this,
        metrics,
        metrics,
        extentsChanged: false,
      );
      if (target != null && (pixels - target).abs() > _epsilon) {
        correctPixels(target);
        return false;
      }
    }
    if (settled) {
      _settledPixels = pixels;
      _layout._layoutSettled(this);
    }
    return settled;
  }

  @override
  bool correctForNewDimensions(
    ScrollMetrics oldPosition,
    ScrollMetrics newPosition,
  ) {
    _resolvedThisLayout = true;
    final target = _layout._resolveLayoutOffset(this, oldPosition, newPosition);
    if (target != null && (pixels - target).abs() > _epsilon) {
      correctPixels(target);
      return false;
    }
    return super.correctForNewDimensions(oldPosition, newPosition);
  }
}

/// Pixel-precise command surface for [ChatTimelineViewport].
///
/// The controller deliberately exposes no item-position abstraction. Chat
/// rows can grow while streaming, so ownership and restoration are expressed
/// in real scroll pixels and measured row rectangles.
class ChatTimelineViewportController {
  _ChatTimelineViewportState? _state;
  bool _disposed = false;

  bool get isAttached => _state != null;
  bool get hasClients => _state?._scrollController.hasClients ?? false;
  bool get isProgrammaticNavigationActive =>
      _state?._programmaticNavigationActive ?? false;
  ChatTimelineViewportMetrics? get metrics => _state?._metricsSnapshot;

  /// Whether the chat stands where it was to open, and no row is waited for there.
  bool get hasOpened =>
      (_state?._initialPositionResolved ?? false) &&
      _state?._walksOn == false &&
      _state?._awaitedPlace == null;

  /// Whether it opened at its end, with no message of the place it was to open at.
  bool get missesPlace => switch (_state) {
    final state? when state._initialPositionResolved =>
      state._awaitedPlace != null &&
          !state._messageIdSet.contains(state._awaitedPlace!.messageId),
    _ => false,
  };

  double get distanceFromLatest => metrics?.distanceFromLatest ?? 0;
  bool get hasRealContentOverflow => metrics?.hasRealContentOverflow ?? false;

  /// How much of the transcript lies below the visible end, read from the
  /// scroll position now rather than from the last measured [metrics]. A
  /// settled pin skips remeasuring while a reply streams, so the snapshot can
  /// lag; this is one subtraction and is always current.
  double get liveDistanceFromLatest =>
      _state?._liveDistanceFromLatest() ?? distanceFromLatest;
  List<String> get visibleMessageIds =>
      metrics?.visibleMessageIds ?? const <String>[];

  Rect? rowRect(String messageId) => _state?._rowRect(messageId);

  double? distanceFromMessageTop(String messageId) =>
      _state?._distanceFromMessageTop(messageId);

  ChatScrollAnchor? captureTopVisibleAnchor() =>
      _state?._captureTopVisibleAnchor();

  /// The words first read there.
  WordsAtTop? captureWordsAtTop() => _state?._captureWordsAtTop();

  double? resolveLatestOffset() => _state?._resolveLatestOffset();

  /// Row [id] is about to have something shorter in it, and nothing after it. Who
  /// reads above it stays there, with room below until that is filled. What this gives is
  /// called once nothing in it gets shorter any more, if anything did.
  VoidCallback holdPlaceAbove(String id) {
    final state = _state;
    final awaited = state?._holdPlaceAbove(id);
    return () {
      if (awaited != null) state!._awaitsNoLonger(awaited);
    };
  }

  void jumpToLatest() => _state?._jumpToLatest();

  void prepositionOneViewportFromLatest() =>
      _state?._prepositionOneViewportFromLatest();

  /// Moves to the latest with a spring that settles in about [duration] and
  /// follows the latest if it moves.
  Future<void> animateToLatest({required Duration duration}) async {
    await _state?._animateToLatest(duration: duration);
  }

  /// Moves what stands at [globalTop] under the top bar, or as near as it can.
  Future<void>? animateToTop(double globalTop) =>
      _state?._animateToTop(globalTop);

  Future<bool> jumpToOldest() async => await _state?._jumpToOldest() ?? false;

  Future<bool> animateToOldest({
    required Duration duration,
    required Curve curve,
  }) async {
    return await _state?._animateToOldest(duration: duration, curve: curve) ??
        false;
  }

  Future<bool> jumpMessageToTop(String messageId) async =>
      await _state?._jumpMessageToTop(messageId) ?? false;

  /// Moves [messageId] to the top with a spring that settles in about
  /// [duration] and follows the row if it moves.
  Future<bool> animateMessageToTop(
    String messageId, {
    required Duration duration,
  }) async {
    return await _state?._moveMessageToTop(messageId, duration: duration) ??
        false;
  }

  void cancelProgrammaticNavigation() =>
      _state?._cancelProgrammaticNavigation();

  void requestLayoutMaintenance() => _state?._scheduleLayoutMaintenance();

  void dispose() {
    final state = _state;
    if (state != null && state.mounted) {
      DebugLogger.error(
        'timeline-controller-disposed-while-attached',
        scope: 'chat/timeline/viewport',
      );
    }
    state?._cancelProgrammaticNavigation();
    _state = null;
    _disposed = true;
  }

  void _attach(_ChatTimelineViewportState state) {
    if (_disposed) {
      assert(false, 'ChatTimelineViewportController reused after dispose.');
      DebugLogger.error(
        'timeline-controller-attach-after-dispose',
        scope: 'chat/timeline/viewport',
      );
      return;
    }
    _state = state;
  }

  void _detach(_ChatTimelineViewportState state) {
    if (identical(_state, state)) _state = null;
  }
}

class ChatTimelineViewport extends StatefulWidget {
  const ChatTimelineViewport({
    required this.controller,
    required this.ownerGeneration,
    required this.messageIds,
    required this.rowBuilder,
    required this.topContentInset,
    required this.bottomPadding,
    this.dockedHeight = 0,
    required this.horizontalPadding,
    required this.cacheExtent,
    required this.physics,
    required this.maintainVisibleAnchor,
    required this.followLatest,
    required this.pinAutomatic,
    required this.onPointerDown,
    required this.onUserDragStart,
    required this.onUserDragEnd,
    required this.onMetricsChanged,
    required this.onPinEndSpaceChanged,
    required this.onTrailingRefresh,
    required this.onNativeScrollToTop,
    this.initialAnchor,
    this.initialWords,
    this.pinnedUserMessageId,
    this.leadingContent,
    this.liveFooter,
    this.trailingContent,
    this.hideUntilSettled = false,
    this.turnEnded = false,
    this.restsAtEnd = false,
    this.rowRebuildKeys = const <Object?>[],
    this.estimateRowExtent,
    this.onRowExtentMeasured,
    this.onLatestDistanceChanged,
    super.key,
  }) : assert(
         rowRebuildKeys.length == 0 ||
             rowRebuildKeys.length == messageIds.length,
         'Row rebuild keys must be empty or match the message count.',
       ),
       assert(
         !maintainVisibleAnchor || !followLatest,
         'Visible-anchor maintenance and latest-follow are exclusive.',
       );

  /// Retains the visible conversation while a lazily loaded MCP App grows.
  static void preserveMcpAppScrollPosition(BuildContext context, double delta) {
    context
        .findAncestorStateOfType<_ChatTimelineViewportState>()
        ?._preserveMcpAppScrollPosition(context, delta);
  }

  final ChatTimelineViewportController controller;
  final int ownerGeneration;
  final List<String> messageIds;
  final List<Object?> rowRebuildKeys;

  /// Height guess for a row at a [messageIds] index that has never been laid
  /// out. It must depend only on the row's own content so the scroll extent
  /// stays stable while other rows mount and unmount.
  final double? Function(int sourceIndex)? estimateRowExtent;

  /// Reports a measured row height for a [messageIds] index whenever it
  /// changes, so callers can remember it beyond this viewport's lifetime.
  final void Function(int sourceIndex, double extent)? onRowExtentMeasured;
  final ChatScrollAnchor? initialAnchor;

  /// The words that were at the top there, where [initialAnchor]'s message was another
  /// one then.
  final WordsAtTop? initialWords;
  final ChatTimelineRowBuilder rowBuilder;
  final String? pinnedUserMessageId;
  final Widget? leadingContent;
  final Widget? liveFooter;
  final Widget? trailingContent;
  final double topContentInset;
  final double bottomPadding;

  /// How much of [bottomPadding] came there by itself: a card with a question,
  /// the queue. It lies over the page and doesn't move it, neither as it comes
  /// nor as it goes.
  final double dockedHeight;
  final double horizontalPadding;
  final double cacheExtent;
  final ScrollPhysics physics;
  final bool maintainVisibleAnchor;
  final bool followLatest;
  final bool pinAutomatic;
  final bool hideUntilSettled;

  /// The turn on screen ended: a move to the latest that began before keeps the
  /// end it had, whatever comes under it.
  final bool turnEnded;

  /// The page rests at the chat's end, with no answer to go along with: the last
  /// words on screen are held then, rather than the first. What comes above them
  /// goes up, and what comes after them grows below.
  final bool restsAtEnd;
  final VoidCallback onPointerDown;
  final VoidCallback onUserDragStart;
  final VoidCallback onUserDragEnd;
  final ValueChanged<ChatTimelineViewportMetrics> onMetricsChanged;
  final ValueChanged<double> onPinEndSpaceChanged;

  /// Called after a frame in which [ChatTimelineViewportController.
  /// liveDistanceFromLatest] changed, including while a settled pin skips
  /// remeasuring the rows, so a caller can show the way down to text that
  /// streams on below the composer.
  final ValueChanged<double>? onLatestDistanceChanged;
  final Future<void> Function() onTrailingRefresh;
  final Future<void> Function() onNativeScrollToTop;

  @override
  State<ChatTimelineViewport> createState() => _ChatTimelineViewportState();
}

class _VisibleAnchor {
  const _VisibleAnchor(
    this.messageId,
    this.offsetFromTopInset, {
    this.line,
    this.recoversCenter = false,
  });

  final String messageId;

  /// Of the row's own content, under its lead: a line that comes or goes above
  /// a message must not move its words.
  final double offsetFromTopInset;

  /// The words that are held instead, in a row that began above the screen,
  /// and where they are from the inset.
  final WordsAtTop? line;

  /// The row the list counted from is gone: this is held even where nothing
  /// else is, until it is laid out from another one.
  final bool recoversCenter;

  _VisibleAnchor recovering(bool recoversCenter) => _VisibleAnchor(
    messageId,
    offsetFromTopInset,
    line: line,
    recoversCenter: recoversCenter,
  );
}

class _ChatTimelineViewportState extends State<ChatTimelineViewport>
    with WidgetsBindingObserver {
  static const double _geometryEpsilon = 0.5;

  /// How many rows before the newest a freshly opened chat centers on.
  static const int _initialCenterRowsBehindLatest = 50;
  static const double _refreshThreshold =
      debugChatTimelineTrailingRefreshThreshold;
  static const int _maxAnchorCorrectionAttempts = 8;
  static const int _maxOldestSettleAttempts = 4;
  static const int _maxInitialPositionAttempts =
      debugChatTimelineInitialPositionMaxAttempts;
  static const Key _leadingContentSliverKey = ValueKey<String>(
    'chat-timeline-leading-content-sliver',
  );
  static const Key _liveFooterSliverKey = ValueKey<String>(
    'chat-timeline-live-footer-sliver',
  );
  static const Key _trailingContentSliverKey = ValueKey<String>(
    'chat-timeline-trailing-content-sliver',
  );
  static const Key _composerSpacerSliverKey = ValueKey<String>(
    'chat-timeline-composer-spacer-sliver',
  );

  late final _ChatTimelineScrollController _scrollController;
  final GlobalKey _viewportKey = GlobalKey();
  final GlobalKey _centerSliverKey = GlobalKey();
  RenderSliverTimelineReserve? _reserve;
  // Includes rows parked in a keep-alive bucket; skip those that are
  // [RenderTimelineRowLayout.parked].
  final Map<String, RenderTimelineRowLayout> _mountedRows =
      <String, RenderTimelineRowLayout>{};
  final Map<String, double> _rowExtents = <String, double>{};
  RowExtentIndex? _rowExtentIndex;
  double? _typicalRowExtent;
  (double, TextScaler, bool)? _rowExtentLayoutInputs;
  final Map<String, ({int sourceIndex, Object? rebuildKey, Widget widget})>
  _rowWidgetCache = {};
  Map<String, Rect>? _cachedFrameRowRects;
  int? _cachedRowRectFrameStamp;
  int _rowRectFrameStamp = 0;
  bool _rowRectSnapshotInvalidationScheduled = false;
  bool _geometryUnavailable = false;
  bool _geometryRecoveryCallbackScheduled = false;

  late List<({String id, int sourceIndex, Object? rebuildKey})>
  _timelineEntries;
  late List<String> _messageIds;
  late Set<String> _messageIdSet;
  late Map<String, int> _messageIndexById;
  late String _centerMessageId;
  late int _centerIndex;
  _VisibleAnchor? _freeAnchor;


  /// The remembered place, in a message that is still too short for it: a long
  /// answer is prepared beside the frames. Found once it is there.
  ChatScrollAnchor? _awaitedPlace;
  final Set<String> _comingRows = {};

  /// It is looked for in the messages after that one, though the chat is open.
  bool _walksOn = false;

  /// How far the search for the place has come, in the messages after its first, and the
  /// message it last went to because it wasn't laid out: once for each.
  ChatScrollAnchor? _walkedTo;
  String? _soughtRow;
  bool _isAtWords = false; // Found by them: the message is no longer looked for.

  /// The answer another version was chosen of, until the next touch: what was
  /// pressed for it is held, wherever its words go.
  ({String row, bool below})? _pressed;

  /// Those of them that show no words yet.
  final Set<String> _textlessRows = {};
  Timer? _opening;

  /// How long a chat that opens stays hidden at most: for the words it opens on,
  /// and for all of them to be laid out up to its place.
  static const _maxOpening = Duration(seconds: 1);
  ChatTimelineViewportMetrics? _metricsSnapshot;
  ChatTimelineViewportMetrics? _lastReportedMetrics;
  bool _userDragging = false;
  // The scrollbar's thumb or track holds the current interaction.
  bool _scrollbarDragging = false;
  bool _programmaticNavigationActive = false;
  bool _layoutMaintenanceScheduled = false;
  bool _metricsCallbackScheduled = false;
  bool _latestDistanceReportScheduled = false;
  double? _reportedLatestDistance;
  bool _initialPositionResolved = false;
  bool _initialPositionCallbackScheduled = false;
  bool _initialEmptyFallbackVisible = false;
  bool _refreshTriggered = false;
  bool _refreshActive = false;
  ({String id, double fraction, bool alignToLatest, double viewportOffset})?
  _pendingRecenter;
  double _scrollbarScale = 1;
  bool _pinGeometryReported = false;
  bool _reserveReportScheduled = false;
  double _pinEndSpace = 0;
  String? _cachedPinnedMessageId;
  double? _cachedPinnedTargetOffset;
  double _trailingOverscroll = 0;
  int _anchorCorrectionAttempts = 0;
  int _initialPositionAttempts = 0;
  int _initialPositionCallbackGeneration = 0;
  int _navigationGeneration = 0;
  int _refreshGeneration = 0;
  double? _lastUsableBottom;

  /// A question that is pinned in this frame and was there, or takes another
  /// row's place. It goes up from where the words were: a time line can come in
  /// above it.
  _VisibleAnchor? _cameInPlace;

  /// By the last layout: how far the page can go for its rows, where they end from the
  /// center, and how much was docked by itself. Null for another center.
  double _end = 0;
  double _endBefore = 0;
  double? _rowsEnd;
  double _docked = 0;

  /// The page stays where it is, also as less is below than it shows: something went
  /// that lay over it. A growing answer fills that room, and scrolling up closes it.
  bool _holdsRoom = false;

  /// Who still waits for what is below to get shorter ([_holdPlaceAbove]):
  /// [_holdsRoom] stays until then.
  final _awaited = <Object>{};

  double get _pinReserve =>
      widget.pinnedUserMessageId == null ? 0 : (_reserve?.reserved ?? 0);

  bool get _centerRecoveryPending => _freeAnchor?.recoversCenter ?? false;

  bool get _maintainsLatestDuringLayout =>
      _initialPositionResolved &&
      widget.followLatest &&
      !widget.pinAutomatic &&
      !_centerRecoveryPending &&
      !_userDragging &&
      !_programmaticNavigationActive;

  /// The offset the timeline must have once the layout in progress settles,
  /// or `null` to leave it where it is. Runs inside
  /// [ScrollPosition.correctForNewDimensions], so it reads only layout
  /// offsets and reported extents, never another box's size.
  double? _resolveLayoutOffset(
    _ChatTimelineScrollPosition position,
    ScrollMetrics oldMetrics,
    ScrollMetrics newMetrics, {
    bool extentsChanged = true,
  }) {
    final usableBottom = _movingBottom(newMetrics.viewportDimension);
    final previousUsableBottom = _lastUsableBottom;
    _lastUsableBottom = usableBottom;
    final rowsEnd = _rowsEndIn(newMetrics.viewportDimension);
    final grown = math.max(0, rowsEnd - (_rowsEnd ?? rowsEnd));
    _rowsEnd = rowsEnd;
    final docked = _docked;
    _docked = widget.dockedHeight;
    if (!mounted) return null;
    // The app's growth that this offset answers changes an extent.
    final mcpOffset = extentsChanged ? position.pendingMcpScrollOffset : null;
    if (extentsChanged) position.pendingMcpScrollOffset = null;
    // A lazy sliver's estimate can be too short until the corrected layout.
    if (mcpOffset != null) return mcpOffset;
    final seek = _resolveRecenterOffset(newMetrics);
    if (seek != null) {
      return seek
          .clamp(newMetrics.minScrollExtent, newMetrics.maxScrollExtent)
          .toDouble();
    }
    final pixels = position.pixels;
    final scrolling = position.isScrollingNotifier.value;
    final wasAtMax =
        (pixels - oldMetrics.maxScrollExtent).abs() <= _geometryEpsilon;
    if (_maintainsLatestDuringLayout &&
        !scrolling &&
        (wasAtMax || pixels >= _endBefore - docked - _geometryEpsilon)) {
      final moved =
          pixels + (previousUsableBottom ?? usableBottom) - usableBottom;
      // What is written under something docked comes out above it: two lines up for
      // each new one.
      return math
          .min(math.max(_end, moved), moved + 2 * grown)
          .clamp(newMetrics.minScrollExtent, newMetrics.maxScrollExtent)
          .toDouble();
    }

    if (_awaitedPlace case final place?
        when _initialPositionResolved &&
            !scrolling &&
            !_userDragging &&
            !_programmaticNavigationActive) {
      final contentTop = _laidOutContentTop(place.messageId);
      // Nothing of the turn it was left at is still to come.
      final isAllThere =
          widget.turnEnded && _comingRows.isEmpty && !_isOlderCopy(_messageIds);
      if (contentTop != null && isAllThere && _isTooShortFor(place)) {
        _awaitedPlace = null;
      } else if (contentTop != null && !_isTooShortFor(place)) {
        _freeAnchor = null;
        final target =
            contentTop - place.offsetForContentHeight(_contentHeight(place));
        // The rest of a long answer comes over the next frames, and that of
        // one being written as it is.
        if (target <= newMetrics.maxScrollExtent + _geometryEpsilon ||
            isAllThere) {
          _awaitedPlace = null;
        }
        return target
            .clamp(newMetrics.minScrollExtent, newMetrics.maxScrollExtent)
            .toDouble();
      }
    }

    var next = pixels;
    final came = _userDragging ? null : _cameInPlace;
    final anchor = came ?? _freeAnchor;
    final anchorTop =
        anchor != null &&
            (came != null || _holdsVisibleAnchorDuringLayout) &&
            !scrolling
        ? _laidOutContentTop(anchor.messageId)
        : null;
    if (anchorTop != null) next = _heldOffset(anchor!, anchorTop);
    var decided = anchorTop != null;

    // The content moves with the bottom edge (keyboard, composer) so what
    // sat above the composer stays there, unless it rests on its top, a
    // pinned turn holds it, or a scroll owns the offset.
    final bottomDelta = previousUsableBottom == null
        ? 0.0
        : previousUsableBottom - usableBottom;
    if (bottomDelta.abs() > _geometryEpsilon &&
        _initialPositionResolved &&
        !scrolling &&
        !_userDragging &&
        !_programmaticNavigationActive) {
      final pinned = widget.pinAutomatic && widget.pinnedUserMessageId != null;
      final atTop =
          next <= oldMetrics.minScrollExtent + _geometryEpsilon &&
          oldMetrics.maxScrollExtent > oldMetrics.minScrollExtent;
      if (pinned) {
        decided = true;
      } else if (wasAtMax) {
        next = newMetrics.maxScrollExtent;
        decided = true;
      } else if (!atTop) {
        next += bottomDelta;
        decided = true;
      }
    }
    if (!decided) return null;
    next = next
        .clamp(newMetrics.minScrollExtent, newMetrics.maxScrollExtent)
        .toDouble();
    if (anchorTop != null) {
      if (came != null) return next;
      final moved = _heldOffset(anchor!, anchorTop) - next;
      _freeAnchor = _VisibleAnchor(
        anchor.messageId,
        anchorTop - next,
        recoversCenter: anchor.recoversCenter,
        line: switch (anchor.line) {
          (:final words, :final offset) => (
            words: words,
            offset: offset + moved,
          ),
          null => null,
        },
      );
    }
    return next;
  }

  /// The scroll offset that leaves [anchor] where it is, whose row's content
  /// now begins at [contentTop].
  double _heldOffset(_VisibleAnchor anchor, double contentTop) {
    final row = _mountedRows[anchor.messageId];
    if (anchor.line case (:final words, :final offset) when row != null) {
      if (words.topIn(row) case final inRow?) {
        return contentTop - row.leadExtent + inRow - offset;
      }
    }
    return contentTop - anchor.offsetFromTopInset;
  }

  /// How far below the top inset the composer covers the words.
  double get _wordsEnd =>
      (_viewportRect?.height ?? double.infinity) -
      widget.topContentInset -
      widget.bottomPadding;

  /// The row whose content begins [offset] from the top inset, or the words
  /// first read in it where that is above the screen.
  _VisibleAnchor _anchorAt(String id, double offset, [HeldLine? held]) {
    final row = _mountedRows[id];
    final moved = switch (_dimensionedPosition) {
      final _ChatTimelineScrollPosition position => position.movedSinceLayout,
      _ => 0.0,
    };
    final rowOffset = offset - _leadOf(id);
    final words = held != null || row == null || rowOffset >= 0
        ? held
        : HeldLine.of(row, from: -rowOffset, to: _wordsEnd - rowOffset);
    return _VisibleAnchor(
      id,
      offset - moved,
      line: words == null
          ? null
          : (words: words, offset: rowOffset + words.top - moved),
    );
  }

  /// The viewport clamps its maximum to zero to keep its center reachable,
  /// even when less than a screen of content follows the center; the end
  /// of the chat would then stop short of the composer. Below zero the
  /// maximum is what the content after the center gives.
  double _resolveMaxScrollExtent(
    double minScrollExtent,
    double maxScrollExtent,
    double viewportDimension,
  ) {
    if (maxScrollExtent > 0) return maxScrollExtent;
    final center = _reserve;
    final viewport = center?.parent;
    if (center == null || viewport is! RenderViewport) return maxScrollExtent;
    var below = 0.0;
    for (
      RenderSliver? sliver = center;
      sliver != null;
      sliver = viewport.childAfter(sliver)
    ) {
      final geometry = sliver.geometry;
      if (geometry == null) return maxScrollExtent;
      below += geometry.scrollExtent;
    }
    return math.max(
      minScrollExtent,
      math.min(
        maxScrollExtent,
        below - viewportDimension * (1 - viewport.anchor),
      ),
    );
  }

  void _handleReserveAttach(
    RenderSliverTimelineReserve reserve,
    bool attached,
  ) {
    if (attached) {
      _reserve = reserve;
    } else if (identical(_reserve, reserve)) {
      _reserve = null;
    }
  }

  double _contentHeight(ChatScrollAnchor place) =>
      (_mountedRows[place.messageId]?.extent ?? 0) - _leadOf(place.messageId);

  bool _isTooShortFor(ChatScrollAnchor place) {
    final height = _contentHeight(place);
    return place.offsetForContentHeight(height) + height <= 0;
  }

  /// The lower edge the page moves with.
  double _movingBottom(double viewportDimension) =>
      viewportDimension - widget.bottomPadding + widget.dockedHeight;

  double _rowsEndIn(double viewportDimension) =>
      _end + viewportDimension - widget.topContentInset - widget.bottomPadding;

  /// How far the page of [position] can go, whose rows end at [end]: to there, and
  /// with [_holdsRoom] to where it stands.
  double _reachOf(ScrollPosition position, double end) {
    _endBefore = _end;
    _end = end;
    if (!_holdsRoom) return end;
    final anchor = _centerRecoveryPending ? _freeAnchor : null;
    final top = anchor == null ? null : _laidOutContentTop(anchor.messageId);
    if (top != null) return math.max(end, _heldOffset(anchor!, top));
    final bottom = _movingBottom(position.viewportDimension);
    final stands = position.hasContentDimensions
        // Not by pulling at the end.
        ? math.min(position.pixels, position.maxScrollExtent)
        : position.pixels;
    return math.max(end, stands + (_lastUsableBottom ?? bottom) - bottom);
  }

  /// Whether the page stands further down than its rows end.
  bool _isInRoom(ScrollPosition position) =>
      position.pixels > _end + _geometryEpsilon;

  void _layoutSettled(ScrollPosition position) {
    _lastUsableBottom = _movingBottom(position.viewportDimension);
    _rowsEnd = _rowsEndIn(position.viewportDimension);
    _docked = widget.dockedHeight;
    _endBefore = _end;
    if (_isInRoom(position)) {
      _awaited.clear();
    } else if (_awaited.isEmpty) {
      _holdsRoom = false;
    }
  }

  Object? _holdPlaceAbove(String id) {
    if (!widget.maintainVisibleAnchor) return null;
    final read = _messageIndexById[_captureVisibleMaintenanceAnchor()?.messageId];
    final row = _messageIndexById[id];
    if (read == null || row == null || read >= row) return null;
    _holdsRoom = true;
    final awaited = Object();
    _awaited.add(awaited);
    return awaited;
  }

  void _awaitsNoLonger(Object awaited) {
    // What changed last is laid out first, and nothing that changes after it.
    WidgetsBinding.instance
      ..addPostFrameCallback((_) {
        if (!mounted || !_awaited.remove(awaited)) return;
        // The room that an earlier one took is there until it is filled.
        if (_awaited.isEmpty && !_isInRoom(_scrollController.position)) {
          _holdsRoom = false;
        }
      })
      ..scheduleFrame();
  }

  bool get _holdsVisibleAnchorDuringLayout =>
      _initialPositionResolved &&
      (widget.maintainVisibleAnchor || _centerRecoveryPending) &&
      !_userDragging &&
      !_programmaticNavigationActive;

  /// Whether what is on screen stays where rows above it change.
  bool _holdsPlace() =>
      _holdsVisibleAnchorDuringLayout ||
      _heldRow() != null ||
      _scrollOwnsOffset();

  /// The row that stays at rest: a question that is pinned, also on its way to the
  /// top, or the one read.
  String? _heldRow() {
    if (!_initialPositionResolved || _userDragging) return null;
    if (widget.pinAutomatic) return widget.pinnedUserMessageId;
    if (_programmaticNavigationActive) return null;
    return _holdsVisibleAnchorDuringLayout ? _freeAnchor?.messageId : null;
  }

  /// Whether a finger or a fling moves the timeline: no other rule holds what
  /// is on screen then.
  bool _scrollOwnsOffset() =>
      _initialPositionResolved &&
      !_programmaticNavigationActive &&
      (_userDragging ||
          _scrollController.positions.any(
            (position) => position.isScrollingNotifier.value,
          ));

  /// Where row [id]'s top is laid out, as a scroll offset, or `null` when it
  /// is not laid out. Safe during layout.
  double? _laidOutRowTop(String id) => _mountedRows[id]?.laidOutTop;

  double _leadOf(String id) => _mountedRows[id]?.leadExtent ?? 0;

  double? _laidOutContentTop(String id) => switch (_laidOutRowTop(id)) {
    final top? => top + _leadOf(id),
    null => null,
  };

  @override
  void initState() {
    super.initState();
    _scrollController = _ChatTimelineScrollController(this);
    WidgetsBinding.instance.addObserver(this);
    _syncTimelineEntries();
    _setCenterMessageId(_resolveInitialCenter());
    widget.controller._attach(this);
    _scrollController.addListener(_handleControllerChanged);
    _scheduleInitialPositionCallback(_restoreInitialPosition);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // Extents remembered from another layout would misestimate unbuilt rows.
    final layoutInputs = (
      MediaQuery.sizeOf(context).width,
      MediaQuery.textScalerOf(context),
      MediaQuery.boldTextOf(context),
    );
    if (_rowExtentLayoutInputs != layoutInputs) {
      _rowExtentLayoutInputs = layoutInputs;
      _rowExtents.clear();
      _rowExtentIndex = null;
      _typicalRowExtent = null;
    }
  }

  @override
  void didUpdateWidget(covariant ChatTimelineViewport oldWidget) {
    super.didUpdateWidget(oldWidget);
    final previousMessageIds = _messageIds;
    final messageIdsChanged = !listEquals(
      oldWidget.messageIds,
      widget.messageIds,
    );
    final rowBuilderChanged = !identical(
      oldWidget.rowBuilder,
      widget.rowBuilder,
    );
    final entryConfigurationChanged =
        messageIdsChanged ||
        !identical(oldWidget.rowRebuildKeys, widget.rowRebuildKeys) ||
        rowBuilderChanged;
    final docked = widget.dockedHeight - oldWidget.dockedHeight;
    if (docked.abs() > _geometryEpsilon) {
      if (docked < 0 && _initialPositionResolved) _holdsRoom = true;
      // The height of all of it can be the same.
      _reserve?.markNeedsLayout();
    }
    if (rowBuilderChanged) _rowWidgetCache.clear();
    if (rowBuilderChanged ||
        oldWidget.horizontalPadding != widget.horizontalPadding) {
      _rowExtents.clear();
      _rowExtentIndex = null;
      _typicalRowExtent = null;
    }
    if ((oldWidget.maintainVisibleAnchor || widget.maintainVisibleAnchor) &&
        (_freeAnchor == null || _rowRect(_freeAnchor!.messageId) == null)) {
      // Capture before the new child configuration is laid out. This is the
      // exact screen coordinate that insertions and size changes must retain.
      final capturedAnchor = _captureVisibleMaintenanceAnchor();
      // A route transition can temporarily detach the row or insert an
      // unlaid-out transform above it. Keep the last valid anchor until a
      // complete render tree is measurable again.
      if (capturedAnchor != null) {
        _freeAnchor = capturedAnchor.recovering(_centerRecoveryPending);
      }
    }
    final pinnedAnew =
        oldWidget.pinnedUserMessageId != widget.pinnedUserMessageId;
    if (pinnedAnew ||
        entryConfigurationChanged &&
            !widget.maintainVisibleAnchor &&
            _restsByWords(widget.pinnedUserMessageId)) {
      _cameInPlace = _placeTakenBy(widget.pinnedUserMessageId);
      WidgetsBinding.instance.addPostFrameCallback((_) => _cameInPlace = null);
    }
    if (entryConfigurationChanged) {
      _syncTimelineEntries();
    }
    if (_pendingRecenter case final seek?
        when !seek.alignToLatest && !_messageIdSet.contains(seek.id)) {
      _pendingRecenter = null;
    }
    if (messageIdsChanged) {
      _refreshCenterIndex();
    }
    if (!identical(oldWidget.controller, widget.controller)) {
      oldWidget.controller._detach(this);
      widget.controller._attach(this);
    }
    if (pinnedAnew) {
      _pinGeometryReported = false;
      _cachedPinnedMessageId = null;
      _cachedPinnedTargetOffset = null;
    }
    if (oldWidget.ownerGeneration != widget.ownerGeneration) {
      _handleOwnerGenerationChange();
    } else {
      _recoverCenterAfterIdChange(previousMessageIds);
    }

    if (messageIdsChanged) {
      // Its message is gone, not still to come as in an older copy.
      if (_awaitedPlace case final place?
          when previousMessageIds.contains(place.messageId) &&
              !_messageIdSet.contains(place.messageId)) {
        _awaitedPlace = null;
      }
      if (!_initialPositionResolved && _messageIds.isNotEmpty) {
        final turnComes =
            _isOlderCopy(previousMessageIds) && !_isOlderCopy(_messageIds);
        if (previousMessageIds.isEmpty || turnComes) {
          // An asynchronously loaded transcript starts one bounded settlement
          // phase after the empty fallback. Layout-maintenance re-arms within
          // either phase never reset this monotonic retry budget.
          _initialPositionAttempts = 0;
        }
        // It may be on its way to the end of the older copy.
        if (turnComes) _invalidateInitialPositionCallback();
        _initialEmptyFallbackVisible = false;
        _scheduleInitialPositionCallback(_restoreInitialPosition);
      }
    }
    _scheduleLayoutMaintenance();
  }

  /// Where the row is that [id] replaces in this update, before it goes, or
  /// where its own is.
  _VisibleAnchor? _placeTakenBy(String? id) {
    if (id == null) return null;
    final index = widget.messageIds.indexOf(id);
    final row = _messageIdSet.contains(id)
        ? id
        : index < 0
        ? null
        : _messageIds.elementAtOrNull(index);
    if (row == null || row != id && widget.messageIds.contains(row)) {
      return null;
    }
    final place = _captureVisibleMaintenanceAnchorForMessage(row);
    return place == null ? null : _VisibleAnchor(id, place.offsetFromTopInset);
  }

  void _handleOwnerGenerationChange() {
    _cameInPlace = null;
    _cancelProgrammaticNavigation();
    _scrollbarDragging = false;
    if (_userDragging) {
      // The drag belonged to the previous conversation. End it now so the
      // scroll end that cancelling it sends during this build is ignored,
      // and tell the parent once the frame is done.
      _userDragging = false;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) widget.onUserDragEnd();
      });
    }
    _invalidateInitialPositionCallback();
    _setCenterMessageId(_resolveInitialCenter());
    _goesElsewhere();
    _holdsRoom = false;
    _comingRows.clear();
    _textlessRows.clear();
    _opening?.cancel();
    _opening = null;
    if (_scrollController.hasClients) {
      final position =
          _scrollController.position as _ChatTimelineScrollPosition;
      position.pendingMcpScrollOffset = null;
    }
    _pendingRecenter = null;
    _metricsSnapshot = null;
    _lastReportedMetrics = null;
    _rowWidgetCache.clear();
    _mountedRows.removeWhere(
      (id, box) => !box.attached || !_messageIdSet.contains(id),
    );
    _rowExtents.clear();
    _rowExtentIndex = null;
    _typicalRowExtent = null;
    _anchorCorrectionAttempts = 0;
    _initialPositionResolved = false;
    _initialEmptyFallbackVisible = false;
    _initialPositionAttempts = 0;
    _pinEndSpace = 0;
    _pinGeometryReported = false;
    _cachedPinnedMessageId = null;
    _cachedPinnedTargetOffset = null;
    _resetRefreshGesture();
    _scheduleInitialPositionCallback(_restoreInitialPosition);
  }

  void _recoverCenterAfterIdChange(List<String> previousMessageIds) {
    if (_messageIdSet.contains(_centerMessageId)) return;
    final rowRects = _mountedRowRectSnapshot();
    final topVisibleAnchor = _captureVisibleMaintenanceAnchor(rowRects);
    final previouslyVisibleIds = _visibleMessageIds(
      previousMessageIds,
      rowRects,
    );
    final survivingAnchor = _freeAnchor?.messageId;
    String? survivingVisible;
    for (final id in previouslyVisibleIds) {
      if (_messageIdSet.contains(id)) {
        survivingVisible = id;
        break;
      }
    }
    final survivingBoundary = _nearestSurvivingCenter(
      previousMessageIds,
      _messageIdSet,
    );
    final centerRecoveryAnchor =
        topVisibleAnchor != null &&
            _messageIdSet.contains(topVisibleAnchor.messageId)
        ? topVisibleAnchor
        : survivingVisible == null
        ? null
        : _captureVisibleMaintenanceAnchorForMessage(survivingVisible);
    _setCenterMessageId(
      survivingBoundary ??
          (survivingAnchor != null && _messageIdSet.contains(survivingAnchor)
              ? survivingAnchor
              : survivingVisible ?? _resolveInitialCenter()),
    );
    if (centerRecoveryAnchor != null) {
      _freeAnchor = centerRecoveryAnchor.recovering(true);
      _anchorCorrectionAttempts = 0;
    } else if (!widget.maintainVisibleAnchor ||
        survivingAnchor == null ||
        !_messageIdSet.contains(survivingAnchor)) {
      _freeAnchor = null;
    }
  }

  @override
  void dispose() {
    if (_userDragging) {
      // Removed mid-drag (the transcript emptied, say): the parent still
      // needs the end that releases its interaction hold, after this frame.
      final onUserDragEnd = widget.onUserDragEnd;
      WidgetsBinding.instance.addPostFrameCallback((_) => onUserDragEnd());
    }
    _opening?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    widget.controller._detach(this);
    _metricsSnapshot = null;
    _lastReportedMetrics = null;
    _scrollController
      ..removeListener(_handleControllerChanged)
      ..dispose();
    super.dispose();
  }

  @override
  void handleStatusBarTap() {
    super.handleStatusBarTap();
    if (!mounted ||
        !_scrollController.hasClients ||
        !TickerMode.valuesOf(context).enabled) {
      return;
    }
    final route = ModalRoute.of(context);
    if (route != null && !route.isCurrent) return;
    // The open sidebar covers the chat and scrolls its own list instead.
    if (sidebarCoversMainPane(context)) return;
    unawaited(
      Future<void>.sync(widget.onNativeScrollToTop)
          .catchError((Object error, StackTrace stackTrace) {
            DebugLogger.error(
              'native-scroll-to-top-failed',
              scope: 'chat/timeline/viewport',
              error: error,
              stackTrace: stackTrace,
            );
          }),
    );
  }

  String _resolveInitialCenter() {
    if (_messageIds.isEmpty) return '';
    final savedId = widget.initialAnchor?.messageId;
    if (savedId != null && _messageIdSet.contains(savedId)) {
      return savedId;
    }
    // Start near the tail without laying out the entire history. Earlier rows
    // remain available in the reverse sliver, built only as they come into view.
    return _messageIds[math.max(
      0,
      _messageIds.length - _initialCenterRowsBehindLatest,
    )];
  }

  String? _nearestSurvivingCenter(
    List<String> previousIds,
    Set<String> nextIds,
  ) {
    final previousIndex = previousIds.indexOf(_centerMessageId);
    if (previousIndex < 0 || nextIds.isEmpty) return null;
    for (var distance = 1; distance < previousIds.length; distance += 1) {
      final newerIndex = previousIndex + distance;
      if (newerIndex < previousIds.length &&
          nextIds.contains(previousIds[newerIndex])) {
        return previousIds[newerIndex];
      }
      final olderIndex = previousIndex - distance;
      if (olderIndex >= 0 && nextIds.contains(previousIds[olderIndex])) {
        return previousIds[olderIndex];
      }
    }
    return null;
  }

  void _syncTimelineEntries() {
    _rowExtentIndex = null;
    _typicalRowExtent = null;
    final seen = <String>{};
    final entries = <({String id, int sourceIndex, Object? rebuildKey})>[];
    for (var index = 0; index < widget.messageIds.length; index += 1) {
      final id = widget.messageIds[index];
      if (seen.add(id)) {
        final rebuildKey = widget.rowRebuildKeys.isEmpty
            ? widget.rowBuilder
            : widget.rowRebuildKeys[index];
        // A changed row may lay out at a different height; forget the
        // remembered extent so the estimate does not treat it as exact.
        final cached = _rowWidgetCache[id];
        if (cached != null && cached.rebuildKey != rebuildKey) {
          _rowExtents.remove(id);
        }
        entries.add((id: id, sourceIndex: index, rebuildKey: rebuildKey));
      }
    }
    _timelineEntries = List.unmodifiable(entries);
    _messageIds = List.unmodifiable(entries.map((entry) => entry.id));
    _messageIdSet = Set.unmodifiable(seen);
    _messageIndexById = Map.unmodifiable({
      for (var index = 0; index < entries.length; index += 1)
        entries[index].id: index,
    });
    _rowWidgetCache.removeWhere((id, _) => !seen.contains(id));
    _rowExtents.removeWhere((id, _) => !seen.contains(id));
    _mountedRows.removeWhere((id, box) => !box.attached || !seen.contains(id));
  }

  void _setCenterMessageId(String messageId) {
    _rowsEnd = null;
    _centerMessageId = messageId;
    _refreshCenterIndex();
  }

  void _refreshCenterIndex() {
    _centerIndex = _messageIndexById[_centerMessageId] ?? 0;
  }

  RenderBox? _renderBoxFor(GlobalKey key) {
    final renderObject = key.currentContext?.findRenderObject();
    return renderObject is RenderBox && renderObject.hasSize
        ? renderObject
        : null;
  }

  Rect? _globalRectFor(GlobalKey key) {
    final box = _renderBoxFor(key);
    return box == null ? null : _globalRectForBox(box);
  }

  Rect? _globalRectForBox(RenderBox box) {
    if (!box.attached || !box.hasSize || !_hasUsableGlobalTransform(box)) {
      return null;
    }
    final topLeft = box.localToGlobal(Offset.zero);
    if (!topLeft.isFinite) return null;
    final rect = topLeft & box.size;
    return rect.isFinite ? rect : null;
  }

  bool _hasUsableGlobalTransform(RenderBox box) {
    final owner = box.owner;
    if (!box.attached || owner == null || owner.rootNode == null) return false;

    RenderObject? current = box;
    while (current != null) {
      if (!current.attached || !identical(current.owner, owner)) return false;
      if (current is RenderBox && !current.hasSize) return false;
      if (identical(current, owner.rootNode)) return true;
      final parent = current.parent;
      if (parent is! RenderObject) return false;
      current = parent;
    }
    return false;
  }

  bool _hasUsableViewportGeometry() {
    if (_viewportRect != null) return true;
    _geometryUnavailable = true;
    _scheduleGeometryRecoveryCallback();
    return false;
  }

  void _scheduleGeometryRecoveryCallback() {
    if (_geometryRecoveryCallbackScheduled) return;
    _geometryRecoveryCallbackScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _geometryRecoveryCallbackScheduled = false;
      if (!mounted || !_geometryUnavailable) return;
      if (_viewportRect == null) {
        // Observe the next naturally scheduled frame without forcing frames
        // while this state is detached or covered by another route.
        _scheduleGeometryRecoveryCallback();
        return;
      }
      _geometryUnavailable = false;
      _scheduleMetricsCallback();
      _scheduleLayoutMaintenance();
    });
  }

  // Deliberately uncached: anchor settlement and pin seeks measure across
  // intra-frame jumpTo corrections, where a per-frame snapshot would serve a
  // pre-jump rect and double-apply corrections.
  Rect? _rowRect(String messageId) {
    final box = _mountedRows[messageId];
    return box == null || box.parked ? null : _globalRectForBox(box);
  }

  void _recordRowExtent(String id, double extent) {
    if (_rowExtents[id] == extent) return;
    _rowExtents[id] = extent;
    _typicalRowExtent = null;
    final index = _messageIndexById[id];
    if (index != null) {
      _rowExtentIndex?.update(index, extent);
      widget.onRowExtentMeasured?.call(
        _timelineEntries[index].sourceIndex,
        extent,
      );
    }
  }

  Map<String, Rect> _mountedRowRectSnapshot() {
    final viewport = _renderBoxFor(_viewportKey);
    final viewportRect = _viewportRect;
    if (viewport == null || viewportRect == null) {
      return const <String, Rect>{};
    }
    final viewportToGlobal = viewport.getTransformTo(null);
    final rects = <String, Rect>{};
    for (final entry in _mountedRows.entries) {
      final id = entry.key;
      final box = entry.value;
      if (!box.attached ||
          !box.hasSize ||
          box.parked ||
          !identical(box.owner, viewport.owner)) {
        continue;
      }
      final transform = viewportToGlobal.clone()
        ..multiply(box.getTransformTo(viewport));
      final rect = MatrixUtils.transformRect(transform, Offset.zero & box.size);
      if (rect.isFinite) rects[id] = rect;
      _recordRowExtent(id, box.size.height);
    }
    return Map<String, Rect>.unmodifiable(rects);
  }

  Map<String, Rect> _frameRowRectSnapshot() {
    final cached = _cachedFrameRowRects;
    if (cached != null && _cachedRowRectFrameStamp == _rowRectFrameStamp) {
      return cached;
    }
    final snapshot = _mountedRowRectSnapshot();
    _cachedFrameRowRects = snapshot;
    _cachedRowRectFrameStamp = _rowRectFrameStamp;
    if (!_rowRectSnapshotInvalidationScheduled) {
      _rowRectSnapshotInvalidationScheduled = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _rowRectFrameStamp += 1;
        _rowRectSnapshotInvalidationScheduled = false;
        _cachedFrameRowRects = null;
        _cachedRowRectFrameStamp = null;
      });
    }
    return snapshot;
  }

  Rect? get _viewportRect => _globalRectFor(_viewportKey);

  List<String> _visibleMessageIds([
    Iterable<String>? candidateIds,
    Map<String, Rect>? rowRects,
  ]) {
    final viewport = _viewportRect;
    if (viewport == null) return const <String>[];
    final top = viewport.top + widget.topContentInset;
    final bottom = viewport.bottom;
    final candidates = candidateIds?.toSet();
    final visible = <({String id, double top})>[];
    for (final entry in (rowRects ?? _mountedRowRectSnapshot()).entries) {
      final id = entry.key;
      if (candidates != null && !candidates.contains(id)) {
        continue;
      }
      final rect = entry.value;
      if (rect.bottom <= top || rect.top >= bottom) continue;
      visible.add((id: id, top: rect.top));
    }
    visible.sort((left, right) => left.top.compareTo(right.top));
    return List<String>.unmodifiable(visible.map((entry) => entry.id));
  }

  ({String id, Rect rect})? _topVisibleRow([Map<String, Rect>? rowRects]) {
    final viewport = _viewportRect;
    if (viewport == null) return null;
    final insetY = viewport.top + widget.topContentInset;
    ({String id, Rect rect})? intersecting;
    ({String id, Rect rect})? nearestBelow;
    for (final entry in (rowRects ?? _mountedRowRectSnapshot()).entries) {
      final id = entry.key;
      final rect = entry.value;
      if (rect.bottom <= insetY) continue;
      if (rect.top <= insetY) {
        if (intersecting == null || rect.top > intersecting.rect.top) {
          intersecting = (id: id, rect: rect);
        }
      } else if (nearestBelow == null || rect.top < nearestBelow.rect.top) {
        nearestBelow = (id: id, rect: rect);
      }
    }
    return intersecting ?? nearestBelow;
  }

  ChatScrollAnchor? _captureTopVisibleAnchor() {
    if (_awaitedPlace case final place?) return place;
    final viewport = _viewportRect;
    if (viewport == null) return null;
    final insetY = viewport.top + widget.topContentInset;
    final best = _topVisibleRow();
    if (best == null) return null;
    return ChatScrollAnchor(
      messageId: best.id,
      offsetWithinMessage: best.rect.top + _leadOf(best.id) - insetY,
      lastMessageId: _messageIds.last,
    );
  }

  WordsAtTop? _captureWordsAtTop() {
    final viewport = _viewportRect;
    final best = viewport == null ? null : _topVisibleRow();
    final row = _mountedRows[best?.id];
    if (viewport == null || best == null || row == null) return null;
    final offset = best.rect.top - viewport.top - widget.topContentInset;
    final words = HeldLine.of(
      row,
      from: math.max(0, -offset),
      to: _wordsEnd - offset,
    );
    return words == null
        ? null
        : (words: words.apart, offset: offset + words.top);
  }

  /// What is held while something around it changes: the first words on screen.
  /// So what stands above a change that is on screen stays, and what comes after
  /// it makes room.
  _VisibleAnchor? _captureVisibleMaintenanceAnchor([
    Map<String, Rect>? rowRects,
  ]) {
    final viewport = _viewportRect;
    if (viewport == null) return null;
    final top = viewport.top + widget.topContentInset;
    final bottom = viewport.bottom - widget.bottomPadding;
    if (_pressed case (row: final id, :final below)) {
      final rect = (rowRects ?? _mountedRowRectSnapshot())[id];
      final row = _mountedRows[id];
      final spot = row == null ? null : HeldLine.spotOf(row, below: below);
      if (rect != null && spot != null) {
        return _anchorAt(id, rect.top + _leadOf(id) - top, spot);
      }
    }
    final rows =
        (rowRects ?? _mountedRowRectSnapshot()).entries
            .where((row) => row.value.bottom > top)
            .toList()
          ..sort((a, b) => a.value.top.compareTo(b.value.top));
    if (widget.restsAtEnd) {
      for (final MapEntry(key: id, value: rect) in rows.reversed) {
        final row = _mountedRows[id];
        if (rect.top >= bottom || row == null) continue;
        final words = HeldLine.lastOf(
          row,
          from: top - rect.top,
          to: bottom - rect.top,
        );
        if (words != null) return _anchorAt(id, rect.top + _leadOf(id) - top, words);
      }
    }
    for (final MapEntry(key: id, value: rect) in rows) {
      if (rect.top >= bottom) break;
      final anchor = _anchorAt(id, rect.top + _leadOf(id) - top);
      // A message may show no words any more, a picture that is loading say.
      if (rect.top >= top || anchor.line != null) return anchor;
    }
    final row = rows.firstOrNull;
    return row == null
        ? null
        : _anchorAt(row.key, row.value.top + _leadOf(row.key) - top);
  }

  _VisibleAnchor? _captureVisibleMaintenanceAnchorForMessage(String messageId) {
    final rect = _rowRect(messageId);
    final viewport = _viewportRect;
    if (rect == null || viewport == null) return null;
    return _anchorAt(
      messageId,
      rect.top + _leadOf(messageId) - (viewport.top + widget.topContentInset),
    );
  }

  ScrollPosition? get _dimensionedPosition {
    if (!_scrollController.hasClients) return null;
    final position = _scrollController.position;
    return position.hasContentDimensions ? position : null;
  }

  double? _resolveLatestOffset() {
    final position = _dimensionedPosition;
    return position == null ? null : _contentLatestOffset(position);
  }

  /// How far [position] is from the chat's end. What is docked lies over the page and
  /// changes nothing of that, neither as it comes nor as it goes.
  double _distanceFromLatest(ScrollMetrics position) {
    final over = widget.pinnedUserMessageId == null ? widget.dockedHeight : 0;
    return math.max(0, _contentLatestOffset(position) - position.pixels - over);
  }

  double _contentLatestOffset(ScrollMetrics position) {
    return (_end - _pinReserve)
        .clamp(position.minScrollExtent, position.maxScrollExtent)
        .toDouble();
  }

  double? _distanceFromMessageTop(String messageId) {
    final position = _dimensionedPosition;
    if (position == null) return null;
    final measuredTarget = _targetOffsetForMessageTop(messageId);
    if (measuredTarget != null) {
      _cachedPinnedMessageId = messageId;
      _cachedPinnedTargetOffset = measuredTarget;
    }
    final target =
        measuredTarget ??
        (_cachedPinnedMessageId == messageId
            ? _cachedPinnedTargetOffset
            : null);
    return target == null ? null : (target - position.pixels).abs();
  }

  ChatTimelineViewportMetrics? _currentMetrics([Map<String, Rect>? rowRects]) {
    if (!_scrollController.hasClients) return null;
    return _metricsForCurrentPosition(
      visibleMessageIds: _visibleMessageIds(null, rowRects),
    );
  }

  ChatTimelineViewportMetrics? _metricsForCurrentPosition({
    required List<String> visibleMessageIds,
  }) {
    final position = _dimensionedPosition;
    if (position == null) return null;
    final distance = _distanceFromLatest(position);
    final realOverflow =
        (position.maxScrollExtent - position.minScrollExtent) -
            _pinReserve -
            widget.bottomPadding >
        _geometryEpsilon;
    return ChatTimelineViewportMetrics(
      pixels: position.pixels,
      minScrollExtent: position.minScrollExtent,
      maxScrollExtent: position.maxScrollExtent,
      viewportDimension: position.viewportDimension,
      distanceFromLatest: distance,
      hasRealContentOverflow: realOverflow,
      visibleMessageIds: visibleMessageIds,
    );
  }

  void _handleControllerChanged() {
    // Visible IDs are intentionally carried from the last completed frame.
    // Per-tick consumers use only these lightweight pixel/extent values; the
    // scheduled callback refreshes row geometry exactly once per frame.
    final previous = _metricsSnapshot;
    final position = _dimensionedPosition;
    if (position == null) return;
    if (previous != null &&
        previous.pixels == position.pixels &&
        previous.minScrollExtent == position.minScrollExtent &&
        previous.maxScrollExtent == position.maxScrollExtent &&
        previous.viewportDimension == position.viewportDimension) {
      return;
    }
    _metricsSnapshot =
        _metricsForCurrentPosition(
          visibleMessageIds: previous?.visibleMessageIds ?? const <String>[],
        ) ??
        previous;
    _scheduleMetricsCallback();
  }

  double? _liveDistanceFromLatest() {
    final position = _dimensionedPosition;
    if (position == null) return null;
    return _distanceFromLatest(position);
  }

  /// Reports the live distance once per frame, only when it moved.
  void _scheduleLatestDistanceReport() {
    if (widget.onLatestDistanceChanged == null ||
        _latestDistanceReportScheduled) {
      return;
    }
    _latestDistanceReportScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _latestDistanceReportScheduled = false;
      if (!mounted) return;
      final distance = _liveDistanceFromLatest();
      if (distance == null) return;
      final reported = _reportedLatestDistance;
      if (reported != null && (distance - reported).abs() <= _geometryEpsilon) {
        return;
      }
      _reportedLatestDistance = distance;
      widget.onLatestDistanceChanged?.call(distance);
    });
  }

  void _scheduleMetricsCallback() {
    if (_metricsCallbackScheduled) return;
    _metricsCallbackScheduled = true;
    final binding = WidgetsBinding.instance;
    binding.addPostFrameCallback((_) {
      _metricsCallbackScheduled = false;
      if (!mounted) return;
      if (!_hasUsableViewportGeometry()) return;
      final metrics = _currentMetrics(_frameRowRectSnapshot());
      if (metrics == null) return;
      _metricsSnapshot = metrics;
      // On its way to its first place the page is hidden.
      if (!_initialPositionResolved || metrics == _lastReportedMetrics) return;
      _lastReportedMetrics = metrics;
      widget.onMetricsChanged(metrics);
    });
    binding.scheduleFrame();
  }

  void _scheduleLayoutMaintenance() {
    if (_layoutMaintenanceScheduled) return;
    _layoutMaintenanceScheduled = true;
    final binding = WidgetsBinding.instance;
    binding.addPostFrameCallback((_) {
      _layoutMaintenanceScheduled = false;
      if (!mounted || !_scrollController.hasClients) return;
      // A route transition can leave this mounted state between render trees.
      // Do not turn that transient measurement outage into empty geometry.
      if (!_hasUsableViewportGeometry()) return;
      if (!_initialPositionResolved && _messageIds.isNotEmpty) {
        // Re-arm asynchronous transcript settlement even when the parent
        // republishes an identity-equal message-ID list after the empty or
        // unattached fallback exhausted its bounded frame polling.
        _scheduleInitialPositionCallback(_restoreInitialPosition);
      }
      final rowRects = _frameRowRectSnapshot();
      final centerRecoveryOwnedFrame = _maintainVisibleContent(rowRects);
      _updatePinGeometry();
      if (!centerRecoveryOwnedFrame &&
          widget.followLatest &&
          !widget.pinAutomatic &&
          !_userDragging &&
          !_programmaticNavigationActive &&
          !(_dimensionedPosition?.isScrollingNotifier.value ?? false)) {
        final position = _dimensionedPosition;
        if (position != null &&
            _distanceFromLatest(position) > _geometryEpsilon) {
          _jumpToLatest();
        }
      }
      _scheduleMetricsCallback();
    });
    binding.scheduleFrame();
  }

  bool _maintainVisibleContent(Map<String, Rect> rowRects) {
    final centerRecoveryOwnedFrame = _centerRecoveryPending;
    if ((!widget.maintainVisibleAnchor && !centerRecoveryOwnedFrame) ||
        _userDragging ||
        _programmaticNavigationActive) {
      return _releaseVisibleAnchorOwnership(
        centerRecoveryOwnedFrame: centerRecoveryOwnedFrame,
        rowRects: rowRects,
      );
    }
    final anchor = _freeAnchor;
    if (anchor == null) {
      return _releaseVisibleAnchorOwnership(
        centerRecoveryOwnedFrame: centerRecoveryOwnedFrame,
        rowRects: rowRects,
      );
    }
    final current = rowRects[anchor.messageId];
    final viewport = _viewportRect;
    if (current == null || viewport == null) {
      if (centerRecoveryOwnedFrame &&
          _anchorCorrectionAttempts < _maxAnchorCorrectionAttempts) {
        _anchorCorrectionAttempts += 1;
        _scheduleLayoutMaintenance();
        return true;
      }
      return _releaseVisibleAnchorOwnership(
        centerRecoveryOwnedFrame: centerRecoveryOwnedFrame,
        rowRects: rowRects,
      );
    }
    final currentOffset =
        current.top +
        _leadOf(anchor.messageId) -
        (viewport.top + widget.topContentInset);
    final delta = _heldOffset(anchor, currentOffset);
    final position = _dimensionedPosition;
    if (delta.abs() > _geometryEpsilon && position != null) {
      if (position.isScrollingNotifier.value) {
        // Ballistic activity can outlive the pointer drag. Treat it as user
        // ownership and adopt the moving viewport instead of fighting its
        // momentum with an anchor correction.
        _anchorCorrectionAttempts = 0;
        _freeAnchor = _captureVisibleMaintenanceAnchor(rowRects);
        return centerRecoveryOwnedFrame;
      }
      final target = (position.pixels + delta)
          .clamp(position.minScrollExtent, position.maxScrollExtent)
          .toDouble();
      if ((target - position.pixels).abs() > _geometryEpsilon) {
        if (_anchorCorrectionAttempts >= _maxAnchorCorrectionAttempts) {
          return _releaseVisibleAnchorOwnership(
            centerRecoveryOwnedFrame: centerRecoveryOwnedFrame,
            rowRects: rowRects,
          );
        }
        _anchorCorrectionAttempts += 1;
        position.jumpTo(target);
        // The old row geometry remains visible until the corrective jump lays
        // out. Retain the anchor and capture its settled coordinate next frame.
        _scheduleLayoutMaintenance();
        return centerRecoveryOwnedFrame;
      }
    }
    return _releaseVisibleAnchorOwnership(
      centerRecoveryOwnedFrame: centerRecoveryOwnedFrame,
      rowRects: rowRects,
    );
  }

  bool _releaseVisibleAnchorOwnership({
    required bool centerRecoveryOwnedFrame,
    required Map<String, Rect> rowRects,
  }) {
    _anchorCorrectionAttempts = 0;
    _freeAnchor = widget.maintainVisibleAnchor
        ? _captureVisibleMaintenanceAnchor(rowRects)
        : null;
    return centerRecoveryOwnedFrame;
  }

  /// Reports the space the pinned prompt's reply has yet to fill, which the
  /// reserve sliver measured during layout, once the prompt has been laid
  /// out (or is not in the transcript at all) and whenever it changes.
  void _updatePinGeometry() {
    final pinnedId = widget.pinnedUserMessageId;
    if (pinnedId == null) {
      _cachedPinnedMessageId = null;
      _cachedPinnedTargetOffset = null;
    } else {
      final measured = _reserve?.anchorMeasured ?? false;
      if (!measured && _messageIdSet.contains(pinnedId)) return;
      final scrolling =
          _scrollController.hasClients &&
          _scrollController.position.isScrollingNotifier.value;
      final pinnedTarget = scrolling
          ? null
          : _targetOffsetForMessageTop(pinnedId);
      if (pinnedTarget != null) {
        _cachedPinnedMessageId = pinnedId;
        _cachedPinnedTargetOffset = pinnedTarget;
      }
    }
    final next = _pinReserve;
    final changed = (next - _pinEndSpace).abs() > _geometryEpsilon;
    if (changed) _pinEndSpace = next;
    if (!changed && _pinGeometryReported) return;
    _pinGeometryReported = true;
    widget.onPinEndSpaceChanged(next);
  }

  /// A settled pin skips the maintenance that reports its space while the
  /// reply streams, so tell the page during layout when the space runs out
  /// or comes back, the change it acts on.
  void _scheduleReserveExhaustionReport() {
    if (!_pinGeometryReported || _reserveReportScheduled) return;
    if ((_pinReserve <= _geometryEpsilon) ==
        (_pinEndSpace <= _geometryEpsilon)) {
      return;
    }
    _reserveReportScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _reserveReportScheduled = false;
      if (mounted) _updatePinGeometry();
    });
  }

  void _restoreInitialPosition() {
    final ownerGeneration = widget.ownerGeneration;
    // The message it began with can be out of reach by now.
    final saved = _messageIdSet.contains(_walkedTo?.messageId)
        ? _walkedTo
        : widget.initialAnchor;
    if (_messageIds.isEmpty) {
      // The transcript can arrive asynchronously, with or without a saved
      // anchor. Keep settlement unresolved so a later message-list update can
      // restore the anchor or settle authoritatively at latest.
      if (_initialPositionAttempts >= _maxInitialPositionAttempts) {
        // Stop frame polling without marking restoration complete. A later
        // non-empty message-list update re-arms exact anchor restoration.
        if (!_initialEmptyFallbackVisible) {
          setState(() => _initialEmptyFallbackVisible = true);
        }
        return;
      }
      _initialPositionAttempts += 1;
      _scheduleInitialPositionCallback(_restoreInitialPosition);
      return;
    }
    _opening ??= Timer(_maxOpening, _openAnyway);
    if (!_scrollController.hasClients) {
      if (_initialPositionAttempts >= _maxInitialPositionAttempts) {
        _finishInitialPosition(ownerGeneration);
        return;
      }
      _initialPositionAttempts += 1;
      _scheduleInitialPositionCallback(_restoreInitialPosition);
      return;
    }
    _updatePinGeometry();
    if (saved != null && _messageIdSet.contains(saved.messageId)) {
      _settleInitialSavedAnchor(saved, ownerGeneration);
      return;
    }
    _settleInitialLatestPosition(ownerGeneration);
  }

  bool _ownsInitialPosition(int ownerGeneration) {
    return mounted &&
        (!_initialPositionResolved || _walksOn) &&
        widget.ownerGeneration == ownerGeneration;
  }

  void _scheduleInitialPositionCallback(VoidCallback callback) {
    if (_initialPositionResolved && !_walksOn) return;
    if (_initialPositionCallbackScheduled) return;
    _initialPositionCallbackScheduled = true;
    final callbackGeneration = ++_initialPositionCallbackGeneration;
    final ownerGeneration = widget.ownerGeneration;
    final binding = WidgetsBinding.instance;
    binding.addPostFrameCallback((_) {
      if (!mounted ||
          callbackGeneration != _initialPositionCallbackGeneration) {
        return;
      }
      _initialPositionCallbackScheduled = false;
      if (_ownsInitialPosition(ownerGeneration)) callback();
    });
    binding.scheduleFrame();
  }

  void _invalidateInitialPositionCallback() {
    _initialPositionCallbackGeneration += 1;
    _initialPositionCallbackScheduled = false;
  }

  void _settleInitialSavedAnchor(ChatScrollAnchor saved, int ownerGeneration) {
    if (!_ownsInitialPosition(ownerGeneration) ||
        !_scrollController.hasClients) {
      return;
    }
    final rect = _rowRect(saved.messageId);
    final viewport = _viewportRect;
    final inset = (viewport?.top ?? 0) + widget.topContentInset;
    if (rect == null && _isAtWords) {
      _goBy(_fromWordsAtTop(inset) ?? 0, saved, ownerGeneration);
      return;
    }
    if (rect == null && viewport != null && _soughtRow != saved.messageId) {
      // The list stands as far down as in the chat before. This frame is no attempt.
      _soughtRow = saved.messageId;
      _recenterForSeek(saved.messageId, 0);
      _scheduleInitialPositionCallback(
        () => _settleInitialSavedAnchor(saved, ownerGeneration),
      );
      return;
    }
    if (rect == null || viewport == null) {
      _walksOn
          ? _finishInitialPosition(ownerGeneration)
          : _settleInitialLatestPosition(ownerGeneration);
      return;
    }
    // What is on screen on the way is no place to hold: that would undo the next step.
    _freeAnchor = null;
    final lead = _leadOf(saved.messageId);
    _awaitedPlace = _isTooShortFor(saved) ? saved : null;
    final isHiddenTooLong = !_walksOn && _opening?.isActive == false;
    if (_awaitedPlace != null &&
        _initialPositionAttempts <
            (isHiddenTooLong ? 1 : _maxInitialPositionAttempts) &&
        // One that is whole by its second frame won't get longer.
        (_initialPositionAttempts == 0 ||
            saved.continuesIn.isEmpty ||
            _comingRows.contains(saved.messageId))) {
      // An answer whose blocks come over a few frames is whole before it shows.
      _initialPositionAttempts += 1;
      _scheduleInitialPositionCallback(
        () => _settleInitialSavedAnchor(saved, ownerGeneration),
      );
      return;
    }
    if (!_comingRows.contains(saved.messageId)) _awaitedPlace = null;
    if (_awaitedPlace == null &&
        _isTooShortFor(saved) &&
        saved.continuesIn.isNotEmpty) {
      // The place is in the next one: from this one's end on.
      final height = _contentHeight(saved);
      if (_dimensionedPosition case final position?) {
        position.jumpTo(
          (position.pixels + rect.bottom - inset)
              .clamp(position.minScrollExtent, position.maxScrollExtent)
              .toDouble(),
        );
      }
      _initialPositionAttempts = 0;
      final next = ChatScrollAnchor(
        messageId: saved.continuesIn.first,
        offsetWithinMessage: saved.offsetForContentHeight(height) + height,
        continuesIn: saved.continuesIn.sublist(1),
      );
      _walkedTo = next;
      _scheduleInitialPositionCallback(
        () => _settleInitialSavedAnchor(next, ownerGeneration),
      );
      return;
    }
    if (_awaitedPlace != null) {
      // Then its message's top, rather than what comes after it.
      if (_dimensionedPosition case final position?) {
        position.jumpTo(
          (position.pixels + rect.top + lead - inset)
              .clamp(position.minScrollExtent, position.maxScrollExtent)
              .toDouble(),
        );
      }
      _finishInitialPosition(ownerGeneration);
      return;
    }
    final words = _fromWordsAtTop(inset);
    _isAtWords = words != null;
    final height = rect.height - lead;
    _goBy(
      words ?? rect.top + lead - inset - saved.offsetForContentHeight(height),
      saved,
      ownerGeneration,
    );
  }

  /// The place is [delta] further down, by where [saved] or its words are.
  void _goBy(double delta, ChatScrollAnchor saved, int ownerGeneration) {
    if (delta.abs() <= _geometryEpsilon ||
        _initialPositionAttempts >= _maxInitialPositionAttempts) {
      _finishInitialPosition(ownerGeneration);
      return;
    }
    _freeAnchor = null;
    if (_dimensionedPosition case final position?) {
      position.jumpTo(
        (position.pixels + delta)
            .clamp(position.minScrollExtent, position.maxScrollExtent)
            .toDouble(),
      );
    }
    _initialPositionAttempts += 1;
    _scheduleInitialPositionCallback(
      () => _settleInitialSavedAnchor(saved, ownerGeneration),
    );
  }

  /// How far the words of [widget.initialWords] are from where they were.
  double? _fromWordsAtTop(double inset) {
    final (at, first) = (widget.initialWords, widget.initialAnchor);
    if (at == null || first == null) return null;
    return nearestMoveOf(at, [
      for (final id in [first.messageId, ...first.continuesIn])
        if ((_mountedRows[id], _rowRect(id)) case (final row?, final rect?))
          (row: row, top: rect.top - inset),
    ]);
  }

  void _settleInitialLatestPosition(int ownerGeneration) {
    if (!_ownsInitialPosition(ownerGeneration) ||
        !_scrollController.hasClients) {
      return;
    }
    final position = _dimensionedPosition;
    if (position == null) {
      if (_initialPositionAttempts >= _maxInitialPositionAttempts) {
        _finishInitialPosition(ownerGeneration);
        return;
      }
      _initialPositionAttempts += 1;
      _scheduleInitialPositionCallback(
        () => _settleInitialLatestPosition(ownerGeneration),
      );
      return;
    }
    _goesElsewhere();
    position.jumpTo(_contentLatestOffset(position));
    _scheduleInitialPositionCallback(() {
      if (!_ownsInitialPosition(ownerGeneration) ||
          !_scrollController.hasClients) {
        return;
      }
      if (_messageIds.isEmpty) {
        _restoreInitialPosition();
        return;
      }
      final position = _dimensionedPosition;
      if (position == null) {
        _settleInitialLatestPosition(ownerGeneration);
        return;
      }
      final endReady = _laidOutRowTop(_messageIds.last) != null;
      final atLatest =
          (_contentLatestOffset(position) - position.pixels).abs() <=
          _geometryEpsilon;
      if (endReady && !atLatest && _comingRows.contains(_messageIds.last)) {
        // Its last blocks stand; the others come in above them.
        position.jumpTo(_contentLatestOffset(position));
      } else if ((!endReady || !atLatest) &&
          _initialPositionAttempts < _maxInitialPositionAttempts) {
        _initialPositionAttempts += 1;
        _settleInitialLatestPosition(ownerGeneration);
        return;
      }
      _finishInitialPosition(ownerGeneration);
    });
  }

  /// Whether [messages] lack the last one there was as the chat was left.
  bool _isOlderCopy(List<String> messages) {
    final last = widget.initialAnchor?.lastMessageId;
    return last != null && !messages.contains(last);
  }

  /// Whether the chat is on its way to its end, for the first time.
  bool get _opensAtEnd =>
      !_initialPositionResolved &&
      !_messageIdSet.contains(widget.initialAnchor?.messageId);

  void _finishInitialPosition(int ownerGeneration) {
    if (!_ownsInitialPosition(ownerGeneration) || _awaitsText()) return;
    _invalidateInitialPositionCallback();
    if (_walksOn) _lastReportedMetrics = null; // So that it is told of the place.
    _walksOn = false;
    _walkedTo = null;
    _soughtRow = null;
    _isAtWords = false;
    if (_isOlderCopy(_messageIds)) _awaitedPlace = widget.initialAnchor;
    _freeAnchor = _captureVisibleMaintenanceAnchor()?.recovering(
      _centerRecoveryPending,
    );
    setState(() {
      _initialPositionResolved = true;
      _initialEmptyFallbackVisible = false;
    });
    _scheduleMetricsCallback();
  }

  /// The page is taken to another place: neither what is held nor a remembered
  /// place still waited for counts any more.
  void _goesElsewhere() {
    _awaited.clear();
    _pressed = null;
    _awaitedPlace = null;
    _walksOn = false;
    _walkedTo = null;
    _soughtRow = null;
    _isAtWords = false;
    _freeAnchor = null;
  }

  void _jumpToLatest() {
    final position = _dimensionedPosition;
    if (position == null) return;
    _goesElsewhere();
    if (_messageIds.isNotEmpty && _rowRect(_messageIds.last) == null) {
      _recenterForSeek(_messageIds.last, 0, alignToLatest: true);
    } else {
      position.jumpTo(_contentLatestOffset(position));
    }
  }

  void _prepositionOneViewportFromLatest() {
    if (_dimensionedPosition == null) return;
    _cancelProgrammaticNavigation();
    final generation = _navigationGeneration;
    _goesElsewhere();
    void applyBoundedPosition() {
      final position = _dimensionedPosition;
      if (position == null) return;
      final latest = _contentLatestOffset(position);
      position.jumpTo(
        math.max(position.minScrollExtent, latest - position.viewportDimension),
      );
    }

    if (_messageIds.isNotEmpty && _rowRect(_messageIds.last) == null) {
      // From deep history a direct jump would lay out every row in between
      // in one frame. Recenter near the end instead.
      _recenterForSeek(
        _messageIds.last,
        0,
        alignToLatest: true,
        viewportOffset: -1,
      );
    } else {
      applyBoundedPosition();
    }
    // A lazy sliver can refine maxScrollExtent after the jump builds its next
    // viewport of children. Re-apply once after layout so the visible staging
    // point never ends farther than one viewport from the real target.
    final binding = WidgetsBinding.instance;
    binding.addPostFrameCallback((_) {
      if (!mounted ||
          _userDragging ||
          generation != _navigationGeneration ||
          _programmaticNavigationActive) {
        return;
      }
      applyBoundedPosition();
    });
    binding.scheduleFrame();
  }

  /// The latest offset, live until the turn on screen ends.
  double Function(ScrollMetrics) _latestOfTurn() {
    final endedBefore = widget.turnEnded;
    double? latest;
    return (position) => latest != null && !endedBefore && widget.turnEnded
        ? latest!
        : latest = _contentLatestOffset(position);
  }

  Future<void> _animateToLatest({required Duration duration}) async {
    final latest = _latestOfTurn();
    var position = _dimensionedPosition;
    if (position == null) return;
    final velocity = _springVelocity();
    if (_programmaticNavigationActive) {
      _cancelProgrammaticNavigation();
    }
    final generation = ++_navigationGeneration;
    _programmaticNavigationActive = true;
    _goesElsewhere();
    try {
      final distance = (_contentLatestOffset(position) - position.pixels).abs();
      if (distance > position.viewportDimension && _messageIds.isNotEmpty) {
        _recenterForSeek(
          _messageIds.last,
          0,
          alignToLatest: true,
          viewportOffset: -1,
        );
        await WidgetsBinding.instance.endOfFrame;
        if (!mounted || generation != _navigationGeneration) {
          return;
        }
        if (_dimensionedPosition == null) return;
      }
      await _springTo(
        () => switch (_dimensionedPosition) {
          final position? => latest(position),
          null => null,
        },
        duration: duration,
        velocity: velocity,
      );
    } finally {
      _endNavigation(generation);
    }
  }

  Future<void> _animateToTop(double globalTop) async {
    final velocity = _springVelocity();
    if (_programmaticNavigationActive) _cancelProgrammaticNavigation();
    final (position, viewport) = (_dimensionedPosition, _viewportRect);
    if (position == null || viewport == null) return;
    final target =
        position.pixels + globalTop - viewport.top - widget.topContentInset;
    final generation = ++_navigationGeneration;
    _programmaticNavigationActive = true;
    _goesElsewhere();
    try {
      await _springTo(
        () => switch (_dimensionedPosition) {
          final position? => math.max(
            position.minScrollExtent,
            math.min(target, _contentLatestOffset(position)),
          ),
          null => null,
        },
        duration: const Duration(milliseconds: 300),
        velocity: velocity,
      );
    } finally {
      _endNavigation(generation);
    }
  }

  Future<bool> _animateToOldest({
    required Duration duration,
    required Curve curve,
  }) async {
    var position = _dimensionedPosition;
    if (_messageIds.isEmpty || position == null) return false;
    if (_programmaticNavigationActive) {
      _cancelProgrammaticNavigation();
    }
    final generation = ++_navigationGeneration;
    _programmaticNavigationActive = true;
    _goesElsewhere();
    try {
      if (position.pixels - position.minScrollExtent >
          position.viewportDimension) {
        _recenterForSeek(_messageIds.first, 0, viewportOffset: 1);
        await WidgetsBinding.instance.endOfFrame;
        if (!mounted || generation != _navigationGeneration) return false;
        position = _dimensionedPosition;
        if (position == null) return false;
      }
      await _scrollController.animateTo(
        position.minScrollExtent,
        duration: duration,
        curve: curve,
      );
      return await _settleAtOldest(generation);
    } finally {
      _endNavigation(generation);
    }
  }

  Future<bool> _jumpToOldest() async {
    final position = _dimensionedPosition;
    if (_messageIds.isEmpty || position == null) return false;
    _cancelProgrammaticNavigation();
    final generation = _navigationGeneration;
    _programmaticNavigationActive = true;
    _goesElsewhere();
    try {
      _recenterForSeek(_messageIds.first, 0);
      await WidgetsBinding.instance.endOfFrame;
      return await _settleAtOldest(generation);
    } finally {
      _endNavigation(generation);
    }
  }

  Future<bool> _settleAtOldest(int generation) async {
    final binding = WidgetsBinding.instance;
    for (var attempt = 0; attempt < _maxOldestSettleAttempts; attempt += 1) {
      if (!mounted || generation != _navigationGeneration) return false;
      final position = _dimensionedPosition;
      if (position == null) return false;
      final target = position.minScrollExtent;
      if ((position.pixels - target).abs() > _geometryEpsilon) {
        position.jumpTo(target);
      }
      binding.scheduleFrame();
      await binding.endOfFrame;
      if (!mounted || generation != _navigationGeneration) return false;
      final settledPosition = _dimensionedPosition;
      if (settledPosition != null &&
          (settledPosition.pixels - settledPosition.minScrollExtent).abs() <=
              _geometryEpsilon &&
          _rowRect(_messageIds.first) != null) {
        return true;
      }
    }
    return false;
  }

  Future<bool> _moveMessageToTop(
    String messageId, {
    required Duration duration,
  }) async {
    final targetIndex = _messageIndexById[messageId];
    final initialPosition = _dimensionedPosition;
    if (targetIndex == null || initialPosition == null) {
      return false;
    }
    final velocity = _springVelocity();
    final pinnedPrompt = messageId == widget.pinnedUserMessageId;
    if (_programmaticNavigationActive) {
      _cancelProgrammaticNavigation();
    }
    final generation = ++_navigationGeneration;
    _programmaticNavigationActive = true;
    _goesElsewhere();
    try {
      var target = _targetOffsetForMessageTop(messageId);
      if (target == null) {
        final visibleIndices =
            _visibleMessageIds(null, _mountedRowRectSnapshot())
                .map((id) => _messageIndexById[id])
                .whereType<int>()
                .toList(growable: false);
        final direction = _seekDirectionForMessage(targetIndex, visibleIndices);
        final viewportDimension = initialPosition.viewportDimension;
        final nearTail =
            widget.pinnedUserMessageId == null &&
            _extentBetween(targetIndex, _messageIds.length) +
                    widget.bottomPadding <
                viewportDimension;
        if (nearTail) {
          _recenterForSeek(
            _messageIds.last,
            0,
            alignToLatest: true,
            viewportOffset: -1,
          );
          await WidgetsBinding.instance.endOfFrame;
          if (!mounted || generation != _navigationGeneration) return false;
          target = _targetOffsetForMessageTop(messageId);
          if (target == null) {
            final position = _dimensionedPosition;
            if (position == null) return false;
            target = _contentLatestOffset(position);
          }
        } else {
          _recenterForSeek(
            messageId,
            0,
            viewportOffset: direction > 0 ? -1 : 1,
          );
          await WidgetsBinding.instance.endOfFrame;
          if (!mounted || generation != _navigationGeneration) return false;
          final position = _dimensionedPosition;
          if (position == null) return false;
          target =
              _targetOffsetForMessageTop(messageId) ??
              0.0
                  .clamp(position.minScrollExtent, position.maxScrollExtent)
                  .toDouble();
        }
      }
      if (!mounted ||
          generation != _navigationGeneration ||
          _dimensionedPosition == null) {
        return false;
      }
      // A pin that hands over to following the reply mid-flight carries on
      // to the latest with the velocity it has.
      bool handedOff() =>
          pinnedPrompt &&
          widget.pinnedUserMessageId == null &&
          (widget.followLatest || widget.turnEnded);
      final latest = _latestOfTurn();
      double? destination(ScrollMetrics position) => handedOff()
          ? latest(position)
          : _targetOffsetForMessageTop(messageId);
      var lastTarget = target;
      final arrived = await _springTo(
        () => switch (_dimensionedPosition) {
          final position? => lastTarget = destination(position) ?? lastTarget,
          null => null,
        },
        duration: duration,
        velocity: velocity,
      );
      if (!arrived || !mounted || generation != _navigationGeneration) {
        return false;
      }
      // The spring lands during the ticker phase, before this frame lays the
      // rows out; check the settled rect once it has.
      WidgetsBinding.instance.scheduleFrame();
      await WidgetsBinding.instance.endOfFrame;
      if (!mounted || generation != _navigationGeneration) return false;
      final position = _dimensionedPosition;
      final settled = position == null ? null : destination(position);
      if (position == null || settled == null) return false;
      if ((position.pixels - settled).abs() > _geometryEpsilon) {
        position.jumpTo(settled);
      }
      return true;
    } finally {
      _endNavigation(generation);
    }
  }

  void _endNavigation(int generation) {
    if (!mounted || generation != _navigationGeneration) return;
    _programmaticNavigationActive = false;
    _pendingRecenter = null;
    _freeAnchor = null;
    _scheduleLayoutMaintenance();
  }

  Future<bool> _jumpMessageToTop(String messageId) async {
    final targetIndex = _messageIndexById[messageId];
    final initialPosition = _dimensionedPosition;
    if (targetIndex == null || initialPosition == null) {
      return false;
    }
    final target = _targetOffsetForMessageTop(messageId);
    _cancelProgrammaticNavigation();
    _goesElsewhere();
    if (target != null) {
      _scrollController.position.jumpTo(target);
      _scheduleLayoutMaintenance();
      return true;
    }
    final generation = ++_navigationGeneration;
    _programmaticNavigationActive = true;
    try {
      final viewportDimension = initialPosition.viewportDimension;
      final nearTail =
          widget.pinnedUserMessageId == null &&
          _extentBetween(targetIndex, _messageIds.length) +
                  widget.bottomPadding <
              viewportDimension;
      if (nearTail) {
        _recenterForSeek(_messageIds.last, 0, alignToLatest: true);
      } else {
        _recenterForSeek(messageId, 0);
      }
      await WidgetsBinding.instance.endOfFrame;
      if (!mounted || generation != _navigationGeneration) return false;
      var settled = _targetOffsetForMessageTop(messageId);
      if (settled == null && nearTail) {
        _recenterForSeek(messageId, 0);
        await WidgetsBinding.instance.endOfFrame;
        if (!mounted || generation != _navigationGeneration) return false;
        settled = _targetOffsetForMessageTop(messageId);
      }
      final position = _dimensionedPosition;
      if (settled == null || position == null) return false;
      if ((position.pixels - settled).abs() > _geometryEpsilon) {
        position.jumpTo(settled);
      }
      return true;
    } finally {
      _endNavigation(generation);
    }
  }

  int _seekDirectionForMessage(int targetIndex, List<int> visibleIndices) {
    if (visibleIndices.isNotEmpty) {
      final firstVisible = visibleIndices.reduce(math.min);
      final lastVisible = visibleIndices.reduce(math.max);
      if (targetIndex < firstVisible) return -1;
      if (targetIndex > lastVisible) return 1;
    }
    return targetIndex < _centerIndex ? -1 : 1;
  }

  bool _restsByWords(String? id) =>
      id != null && (_reserve?.restsByWords(id) ?? false);

  /// Where row [id] begins for resting under the toolbar.
  double? _restingTop(String id) =>
      _restsByWords(id) ? _laidOutContentTop(id) : _laidOutRowTop(id);

  /// The offset that puts [messageId]'s top under the toolbar: its laid-out
  /// top, since the viewport's anchor sits at the top content inset. It does
  /// not depend on the current offset, so it holds mid-frame too.
  double? _targetOffsetForMessageTop(String messageId) {
    final position = _dimensionedPosition;
    final top = _restingTop(messageId);
    if (position == null || top == null) return null;
    return top
        .clamp(position.minScrollExtent, position.maxScrollExtent)
        .toDouble();
  }

  void _cancelProgrammaticNavigation() {
    _pendingRecenter = null;
    final wasActive = _programmaticNavigationActive;
    _navigationGeneration += 1;
    _programmaticNavigationActive = false;
    if (wasActive && _scrollController.hasClients) {
      final position = _scrollController.position;
      position.jumpTo(position.pixels);
    }
  }

  double _springVelocity() => switch (_dimensionedPosition) {
    final _ChatTimelineScrollPosition position => position.springVelocity,
    _ => 0,
  };

  /// Moves to the live [target] with a spring that settles in about
  /// [duration], starting at [velocity]; jumps when motion is reduced.
  /// Completes with whether it arrived.
  Future<bool> _springTo(
    double? Function() target, {
    required Duration duration,
    required double velocity,
  }) {
    final position = _dimensionedPosition;
    final first = target();
    if (position is! _ChatTimelineScrollPosition || first == null) {
      return Future<bool>.value(false);
    }
    final clamped = first
        .clamp(position.minScrollExtent, position.maxScrollExtent)
        .toDouble();
    if (context.reduceMotion || duration <= Duration.zero) {
      position.jumpTo(clamped);
      return Future<bool>.value(true);
    }
    final activity = SpringScrollActivity(
      position,
      spring: SpringDescription.withDurationAndBounce(duration: duration),
      target: clamped,
      velocity: velocity,
      resolveTarget: target,
    );
    position.beginActivity(activity);
    return activity.done;
  }

  void _handleUserDragStart() {
    if (_userDragging) return;
    _goesElsewhere();
    _userDragging = true;
    _anchorCorrectionAttempts = 0;
    _cancelProgrammaticNavigation();
    _freeAnchor = _captureVisibleMaintenanceAnchor();
    widget.onUserDragStart();
  }

  void _handleUserDragEnd() {
    if (!_userDragging) return;
    _userDragging = false;
    _anchorCorrectionAttempts = 0;
    _freeAnchor = _captureVisibleMaintenanceAnchor();
    widget.onUserDragEnd();
    _refreshTriggered = false;
    _trailingOverscroll = 0;
    _scheduleLayoutMaintenance();
  }

  void _resetRefreshGesture() {
    _refreshGeneration += 1;
    _refreshTriggered = false;
    _trailingOverscroll = 0;
    if (_refreshActive) {
      _refreshActive = false;
      if (mounted) setState(() {});
    }
  }

  void _handleTrailingOverscroll(OverscrollNotification notification) {
    if (!_userDragging || _refreshActive) {
      _trailingOverscroll = 0;
      return;
    }
    if (notification.metrics.extentAfter > 1) {
      _trailingOverscroll = 0;
      return;
    }
    _trailingOverscroll = math.max(
      0,
      _trailingOverscroll + notification.overscroll,
    );
    if (_refreshTriggered || _trailingOverscroll < _refreshThreshold) return;
    _refreshTriggered = true;
    final generation = ++_refreshGeneration;
    setState(() => _refreshActive = true);
    unawaited(
      Future<void>.sync(widget.onTrailingRefresh)
          .timeout(_trailingRefreshTimeout)
          .catchError((Object error, StackTrace stackTrace) {
            DebugLogger.error(
              error is TimeoutException
                  ? 'trailing-refresh-timeout'
                  : 'trailing-refresh-failed',
              scope: 'chat/timeline/viewport',
              error: error,
              stackTrace: stackTrace,
            );
          })
          .whenComplete(() {
            if (!mounted || generation != _refreshGeneration) return;
            setState(() => _refreshActive = false);
          }),
    );
  }

  /// Whether the scroll indicator reacts to [notification]. Like UIKit's,
  /// it shows only while the user scrolls (a drag, a fling after it, or a
  /// wheel): the app's own moves — pinning a sent message, following a
  /// streaming reply, restoring a position — happen without it. Every
  /// scroll end still reaches it so an indicator on screen fades out.
  bool _scrollbarFollows(ScrollNotification notification) {
    if (notification.depth != 0) return false;
    return _userDragging || notification is ScrollEndNotification;
  }

  bool _handleScrollNotification(ScrollNotification notification) {
    if (notification.depth != 0) return false;
    final position = _dimensionedPosition as _ChatTimelineScrollPosition?;
    if (notification is ScrollUpdateNotification &&
        position?.pendingMcpScrollOffset != null) {
      position!.pendingMcpScrollOffset =
          position.pendingMcpScrollOffset! + (notification.scrollDelta ?? 0);
    }
    if (notification is ScrollStartNotification &&
        notification.dragDetails != null) {
      _handleUserDragStart();
    } else if (notification is OverscrollNotification) {
      _handleTrailingOverscroll(notification);
    } else if (notification is ScrollEndNotification) {
      // A seek recenters, which stops a fling still running underneath a
      // held thumb; that end is not the end of the person's drag.
      if (!_scrollbarDragging) _handleUserDragEnd();
    } else if (notification is UserScrollNotification) {
      // Pointer-signal scrolling (mouse wheels and trackpads) has no
      // dragDetails, but it does publish a non-idle user direction. Driven
      // animateTo activity does not, so it cannot steal manual ownership.
      //
      // direction == idle is deliberately NOT treated as drag end: Flutter
      // publishes it when the ballistic phase STARTS (goBallistic), not when
      // motion stops. Ending the drag there ran mode flips and jump-to-latest
      // arming mid-fling; ScrollEndNotification above fires at actual rest
      // for drags, flings, and pointer-signal scrolling alike.
      if (notification.direction != ScrollDirection.idle) {
        _handleUserDragStart();
      }
    }
    return false;
  }

  Widget _buildRow(BuildContext context, int chronologicalIndex) {
    final entry = _timelineEntries[chronologicalIndex];
    final id = entry.id;
    final cached = _rowWidgetCache[id];
    if (cached != null &&
        cached.sourceIndex == entry.sourceIndex &&
        cached.rebuildKey == entry.rebuildKey) {
      return cached.widget;
    }
    final row = TimelineRowLayout(
      messageId: id,
      onLayout: _handleRowLayout,
      onAttach: _handleRowAttach,
      onDetach: _handleRowDetach,
      child: IndexedSemantics(
        index: chronologicalIndex,
        child: Builder(
          builder: (context) => widget.rowBuilder(context, entry.sourceIndex),
        ),
      ),
    );
    final builtRow = KeyedSubtree(key: _TimelineRowKey(id), child: row);
    _rowWidgetCache[id] = (
      sourceIndex: entry.sourceIndex,
      rebuildKey: entry.rebuildKey,
      widget: builtRow,
    );
    return builtRow;
  }

  int? _olderChildIndexForKey(Key key, int centerIndex) {
    if (key is! _TimelineRowKey) return null;
    final chronologicalIndex = _messageIndexById[key.value];
    if (chronologicalIndex == null || chronologicalIndex >= centerIndex) {
      return null;
    }
    return centerIndex - 1 - chronologicalIndex;
  }

  int? _centerChildIndexForKey(Key key, int centerIndex) {
    if (key is! _TimelineRowKey) return null;
    final chronologicalIndex = _messageIndexById[key.value];
    if (chronologicalIndex == null || chronologicalIndex < centerIndex) {
      return null;
    }
    return chronologicalIndex - centerIndex;
  }

  double _extentBetween(int start, int end) {
    final index = _rowExtentIndex ??= RowExtentIndex([
      for (final entry in _timelineEntries)
        _rowExtents[entry.id] ??
            widget.estimateRowExtent?.call(entry.sourceIndex),
    ]);
    final unknown = index.unknownBefore(end) - index.unknownBefore(start);
    if (unknown > 0 && _typicalRowExtent == null) {
      final measured = _rowExtents.values.toList()..sort();
      _typicalRowExtent = measured.isEmpty
          ? 96
          : measured[measured.length ~/ 2];
    }
    return index.sum(end) -
        index.sum(start) +
        unknown * (_typicalRowExtent ?? 0);
  }

  void _handleRowLayout(
    String messageId,
    double extent,
    RenderTimelineRowLayout box,
  ) {
    _mountedRows[messageId] = box;
    _recordRowExtent(messageId, extent);
  }

  void _handleRowAttach(String messageId, RenderTimelineRowLayout box) {
    _mountedRows[messageId] = box;
  }

  void _handleRowDetach(String messageId, RenderTimelineRowLayout box) {
    if (identical(_mountedRows[messageId], box)) {
      _mountedRows.remove(messageId);
    }
    if (!_comingRows.contains(messageId)) return;
    // Gone for good it can't say that it is whole. A route's transition takes
    // it out for a moment only.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && !_mountedRows.containsKey(messageId)) _comesNoMore(messageId);
    });
  }

  void _comesNoMore(String row) {
    _comingRows.remove(row);
    _textThere([row]);
    // A place that is waited for may be given up now.
    if (_awaitedPlace != null) _reserve?.markNeedsLayout();
  }

  FixedScrollMetrics? _scrollbarMetrics() {
    final position = _dimensionedPosition;
    final viewport = _viewportRect;
    if (position == null || viewport == null || _messageIds.isEmpty) {
      return null;
    }
    final rects = _mountedRowRectSnapshot();
    if (rects.isEmpty) return null;
    // A message occupies one fixed unit, with continuous progress inside it.
    // Its measured height only maps the visible fraction, never the full range.
    double coordinateAt(double edge) {
      double? nearest;
      var distance = double.infinity;
      for (final entry in rects.entries) {
        final index = _messageIndexById[entry.key];
        final rect = entry.value;
        if (index == null || rect.height <= 0) continue;
        final fraction = ((edge - rect.top) / rect.height).clamp(0.0, 1.0);
        final gap = (edge - (rect.top + fraction * rect.height)).abs();
        if (gap < distance) {
          distance = gap;
          nearest = (index + fraction) * 1000;
        }
      }
      return nearest ?? 0;
    }

    final total = _messageIds.length * 1000.0;
    final before = coordinateAt(viewport.top + widget.topContentInset);
    final bottom = coordinateAt(viewport.bottom - widget.bottomPadding);
    final inside = (bottom - before).clamp(1.0, total);
    final maximum = total - inside;
    _scrollbarScale = position.viewportDimension / inside;
    return FixedScrollMetrics(
      minScrollExtent: 0,
      maxScrollExtent: maximum * _scrollbarScale,
      pixels: before.clamp(0.0, maximum) * _scrollbarScale,
      viewportDimension: position.viewportDimension,
      axisDirection: AxisDirection.down,
      devicePixelRatio: position.devicePixelRatio,
    );
  }

  void _seekFromScrollbar(double offset) {
    if (_messageIds.isEmpty || !_scrollController.hasClients) return;
    final coordinate = (offset / _scrollbarScale / 1000).clamp(
      0.0,
      _messageIds.length - .000001,
    );
    final index = coordinate.floor();
    final id = _messageIds[index];
    _cancelProgrammaticNavigation();
    _goesElsewhere();
    final fraction = coordinate - index;
    final below =
        _extentBetween(index, _messageIds.length) -
        fraction * _extentBetween(index, index + 1);
    final viewportDimension = _scrollController.position.viewportDimension;
    if (below < viewportDimension) {
      // Less than a screen follows: this position is the end of the chat.
      _recenterForSeek(_messageIds.last, 0, alignToLatest: true);
      return;
    }
    _recenterForSeek(id, fraction);
  }

  void _recenterForSeek(
    String id,
    double fraction, {
    bool alignToLatest = false,
    double viewportOffset = 0,
    String? centerId,
  }) {
    final position = _scrollController.position as _ChatTimelineScrollPosition;
    final center =
        centerId ??
        (alignToLatest
            ? _latestRecenterCenterId(position.viewportDimension)
            : id);
    position.prepareForRecenter();
    setState(() {
      _setCenterMessageId(center);
      _pendingRecenter = (
        id: id,
        fraction: fraction,
        alignToLatest: alignToLatest,
        viewportOffset: viewportOffset,
      );
    });
  }

  /// The row a jump to the latest centers on. The viewport cannot scroll
  /// before its center row, so centering the newest row would leave a short
  /// final reply under the toolbar with empty space below it. Center far
  /// enough back that the estimated content below fills two screens.
  String _latestRecenterCenterId(double viewportDimension) {
    final count = _messageIds.length;
    var index = count - 1;
    while (index > 0 && _extentBetween(index, count) < 2 * viewportDimension) {
      index -= 1;
    }
    return _messageIds[index];
  }

  void _preserveMcpAppScrollPosition(BuildContext context, double delta) {
    if (!_initialPositionResolved ||
        !widget.maintainVisibleAnchor ||
        // The last words on screen are held as they are laid out.
        (widget.restsAtEnd && _freeAnchor?.line != null) ||
        _programmaticNavigationActive) {
      return;
    }
    final row = context.findAncestorWidgetOfExactType<TimelineRowLayout>();
    final index = row == null ? null : _messageIndexById[row.messageId];
    final box = context.findRenderObject();
    final viewport = _viewportRect;
    final position = _dimensionedPosition as _ChatTimelineScrollPosition?;
    if (index == null ||
        box is! RenderBox ||
        !box.hasSize ||
        viewport == null ||
        position == null) {
      return;
    }
    final above =
        box.localToGlobal(Offset(0, box.size.height)).dy <=
        viewport.top + widget.topContentInset;
    // The older sliver grows upwards; the center sliver grows downwards.
    // Preserve content below an app above the viewport, or above one below it.
    final correction =
        (above ? delta : 0.0) - (index < _centerIndex ? delta : 0.0);
    position.pendingMcpScrollOffset =
        (position.pendingMcpScrollOffset ?? position.pixels) + correction;
    // Row-top anchoring would undo this correction for a growing reverse row.
    _freeAnchor = null;
    _scheduleLayoutMaintenance();
  }

  bool _noteAnswer(AnswerNotification answer) {
    if (answer.row case final row?) {
      switch (answer) {
        case AnswerComesNotification():
          _comingRows.add(row);
          if (!answer.hasText) {
            _textlessRows.add(row);
          } else {
            _textThere([row]);
          }
        case AnswerWholeNotification():
          _comesNoMore(row);
          // It has all its height now, and the place was found if there is one in it.
          if (_awaitedPlace case final place? when place.messageId == row) {
            _awaitedPlace = null;
            if (_initialPositionResolved &&
                place.continuesIn.isNotEmpty &&
                _isTooShortFor(place)) {
              _walksOn = true;
              _initialPositionAttempts = 1;
              final owner = widget.ownerGeneration;
              _scheduleInitialPositionCallback(
                () => _settleInitialSavedAnchor(place, owner),
              );
            }
          }
        case AnswerVersionNotification(:final below):
          _goesElsewhere();
          _pressed = (row: row, below: below);
          _freeAnchor = _captureVisibleMaintenanceAnchor();
      }
    }
    return false;
  }

  /// Whether what the chat would open on is still prepared. Words shown in the
  /// meantime would be replaced under whoever began to read them.
  bool _awaitsText() {
    final viewport = _viewportRect;
    if (viewport == null || _walksOn || _opening?.isActive != true) return false;
    return _textlessRows.any(
      (row) => _rowRect(row)?.overlaps(viewport) ?? false,
    );
  }

  /// Shows the page as it is.
  void _openAnyway() {
    if (_initialPositionResolved) return;
    _initialPositionAttempts = _maxInitialPositionAttempts;
    _invalidateInitialPositionCallback();
    _scheduleInitialPositionCallback(_restoreInitialPosition);
  }

  void _textThere(List<String> rows) {
    final waited = _textlessRows.length;
    _textlessRows.removeAll(rows);
    if (_textlessRows.length == waited || _initialPositionResolved) return;
    if (_opening?.isActive ?? false) _initialPositionAttempts = 0;
    _scheduleInitialPositionCallback(_restoreInitialPosition);
  }

  double? _resolveRecenterOffset(ScrollMetrics metrics) {
    final seek = _pendingRecenter;
    if (seek == null) return null;
    if (seek.alignToLatest) {
      _pendingRecenter = null;
      return _contentLatestOffset(metrics) +
          seek.viewportOffset * metrics.viewportDimension;
    }
    final box = _mountedRows[seek.id];
    if (box == null || !box.attached || box.parked) return null;
    _pendingRecenter = null;
    return seek.fraction * box.extent +
        seek.viewportOffset * metrics.viewportDimension;
  }

  void _beginScrollbarDrag() {
    _scrollbarDragging = true;
    _handleUserDragStart();
  }

  void _endScrollbarDrag() {
    _scrollbarDragging = false;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      // A thumb grabbed again before this frame owns a new drag.
      if (mounted &&
          !_scrollbarDragging &&
          !(_dimensionedPosition?.isScrollingNotifier.value ?? false)) {
        _handleUserDragEnd();
      }
    });
    WidgetsBinding.instance.scheduleFrame();
  }

  @override
  Widget build(BuildContext context) {
    final centerIndex = _centerIndex;
    final shouldHide =
        (!_initialPositionResolved && !_initialEmptyFallbackVisible) ||
        widget.hideUntilSettled;
    return LayoutBuilder(
      builder: (context, constraints) {
        final viewportHeight = constraints.maxHeight;
        final anchor = !viewportHeight.isFinite || viewportHeight <= 0
            ? 0.0
            : (widget.topContentInset / viewportHeight).clamp(0.0, 1.0);
        return _buildViewport(
          centerIndex: centerIndex,
          anchor: anchor,
          shouldHide: shouldHide,
        );
      },
    );
  }

  /// Whether a chat's first turn was laid out where it stays: under the top
  /// bar, and at the list's end, where the list looks for its place first. One
  /// that doesn't fit with all that follows it is moved there and back.
  bool _firstTurnIsInPlace() {
    final position = _dimensionedPosition;
    final viewport = _viewportRect;
    final first = _rowRect(_messageIds.first);
    if (position == null || viewport == null || first == null) return false;
    bool same(double a, double b) => (a - b).abs() <= _geometryEpsilon;
    return same(first.top, viewport.top + widget.topContentInset) &&
        same(_contentLatestOffset(position), position.pixels);
  }

  Widget _buildTranscript({required int centerIndex, required double anchor}) {
    return NotificationListener<ScrollMetricsNotification>(
      onNotification: (notification) {
        if (notification.depth == 0) _scheduleLatestDistanceReport();
        // A settled automatic pin owns a fixed pixel target, and the reserve
        // under it follows streamed growth during layout, so avoid
        // remeasuring the whole transcript for every markdown extent update.
        // Attached latest-follow corrects its extent synchronously from the
        // custom ScrollPosition, so a post-frame pass would only schedule a
        // redundant second frame. Explicit widget/controller changes still
        // request maintenance.
        if (notification.depth == 0 &&
            !(widget.pinAutomatic &&
                _pinGeometryReported &&
                !_userDragging &&
                !_programmaticNavigationActive) &&
            !_maintainsLatestDuringLayout) {
          _scheduleLayoutMaintenance();
        }
        return false;
      },
      child: NotificationListener<ScrollNotification>(
        onNotification: _handleScrollNotification,
        child: Listener(
          behavior: HitTestBehavior.translucent,
          onPointerDown: (_) {
            _cancelProgrammaticNavigation();
            _freeAnchor = _freeAnchor?.recovering(false);
            _pressed = null;
            widget.onPointerDown();
          },
          child: CustomScrollView(
            key: const ValueKey<String>('actual_messages'),
            controller: _scrollController,
            center: _centerSliverKey,
            anchor: anchor,
            semanticChildCount: _messageIds.length,
            scrollCacheExtent: ScrollCacheExtent.pixels(widget.cacheExtent),
            keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
            physics: widget.physics,
            slivers: [
              SliverToBoxAdapter(
                child: SizedBox(
                  key: const ValueKey<String>('chat-oldest-edge-clearance'),
                  height: math.max(0, widget.topContentInset),
                ),
              ),
              if (widget.leadingContent case final leadingContent?)
                SliverPadding(
                  padding: EdgeInsets.symmetric(
                    horizontal: widget.horizontalPadding,
                  ),
                  sliver: SliverToBoxAdapter(
                    key: _leadingContentSliverKey,
                    child: leadingContent,
                  ),
                ),
              SliverPadding(
                padding: EdgeInsets.symmetric(
                  horizontal: widget.horizontalPadding,
                ),
                sliver: ChatTimelineSliverList(
                  holdsPlace: _holdsPlace,
                  isScrolled: _scrollOwnsOffset,
                  blocksCome: () => _comingRows.isNotEmpty,
                  heldRow: _heldRow,
                  topInset: widget.topContentInset,
                  delegate: _TimelineRowDelegate(
                    (context, index) =>
                        _buildRow(context, centerIndex - 1 - index),
                    childCount: centerIndex,
                    findChildIndexCallback: (key) =>
                        _olderChildIndexForKey(key, centerIndex),
                    rowBuilder: widget.rowBuilder,
                    entries: _timelineEntries,
                    centerIndex: centerIndex,
                    reverse: true,
                    extentBetween: _extentBetween,
                  ),
                ),
              ),
              SliverTimelineReserve(
                key: _centerSliverKey,
                anchorId: widget.pinnedUserMessageId,
                anchorTopOf: (id) => switch (_laidOutRowTop(id)) {
                  final top? => (top: top, lead: _leadOf(id)),
                  null => null,
                },
                topInset: widget.topContentInset,
                bottomInset: widget.bottomPadding,
                onAttach: _handleReserveAttach,
                children: [
                  SliverPadding(
                    padding: EdgeInsets.symmetric(
                      horizontal: widget.horizontalPadding,
                    ),
                    sliver: ChatTimelineSliverList(
                      holdsPlace: _holdsPlace,
                      isScrolled: _scrollOwnsOffset,
                      blocksCome: () => _comingRows.isNotEmpty,
                      heldRow: _heldRow,
                      topInset: widget.topContentInset,
                      delegate: _TimelineRowDelegate(
                        (context, index) =>
                            _buildRow(context, centerIndex + index),
                        childCount: _messageIds.length - centerIndex,
                        findChildIndexCallback: (key) =>
                            _centerChildIndexForKey(key, centerIndex),
                        rowBuilder: widget.rowBuilder,
                        entries: _timelineEntries,
                        centerIndex: centerIndex,
                        reverse: false,
                        extentBetween: _extentBetween,
                      ),
                    ),
                  ),
                  if (widget.liveFooter case final liveFooter?)
                    SliverPadding(
                      padding: EdgeInsets.symmetric(
                        horizontal: widget.horizontalPadding,
                      ),
                      sliver: SliverToBoxAdapter(
                        key: _liveFooterSliverKey,
                        child: liveFooter,
                      ),
                    ),
                  if (widget.trailingContent case final trailingContent?)
                    SliverPadding(
                      padding: EdgeInsets.symmetric(
                        horizontal: widget.horizontalPadding,
                      ),
                      sliver: SliverToBoxAdapter(
                        key: _trailingContentSliverKey,
                        child: trailingContent,
                      ),
                    ),
                ],
              ),
              SliverToBoxAdapter(
                key: _composerSpacerSliverKey,
                child: SizedBox(
                  key: const ValueKey<String>('chat-composer-spacer'),
                  height: widget.bottomPadding,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildViewport({
    required int centerIndex,
    required double anchor,
    required bool shouldHide,
  }) {
    final transcript = NotificationListener<AnswerNotification>(
      onNotification: _noteAnswer,
      child: BlocksFromTheEnd(
        when: () => _pressed?.below ?? (widget.restsAtEnd || _opensAtEnd),
        child: _buildTranscript(centerIndex: centerIndex, anchor: anchor),
      ),
    );

    // Platform scrollbars take their track insets from MediaQuery padding.
    // The toolbar and composer float over the transcript, so give the
    // scrollbar those insets while the rows keep the real window padding.
    final mediaQuery = MediaQuery.of(context);
    final insetTranscript = MediaQuery(data: mediaQuery, child: transcript);
    final scrollbarMediaQuery = mediaQuery.copyWith(
      padding: mediaQuery.padding.copyWith(
        top: math.max(0, widget.topContentInset),
        bottom: math.max(0, widget.bottomPadding),
      ),
    );
    final scrollableTranscript = MediaQuery(
      data: scrollbarMediaQuery,
      child: AdaptiveMappedScrollbar(
        ownerGeneration: widget.ownerGeneration,
        metrics: _scrollbarMetrics,
        onSeek: _seekFromScrollbar,
        onDragStart: _beginScrollbarDrag,
        onDragEnd: _endScrollbarDrag,
        notificationPredicate: _scrollbarFollows,
        child: insetTranscript,
      ),
    );

    final startsChat =
        _messageIds.isNotEmpty &&
        _messageIds.first == widget.pinnedUserMessageId;
    return Stack(
      key: _viewportKey,
      children: [
        Positioned.fill(
          child: Opacity(
            key: const ValueKey<String>('sliver-transcript-visibility'),
            opacity: shouldHide && !startsChat ? 0 : 1,
            child: PaintedWhen(
              shouldHide && startsChat ? _firstTurnIsInPlace : null,
              child: ExcludeSemantics(
                excluding: shouldHide,
                child: IgnorePointer(
                  key: const ValueKey<String>('sliver-transcript-interaction'),
                  ignoring: shouldHide,
                  child: scrollableTranscript,
                ),
              ),
            ),
          ),
        ),
        if (_refreshActive)
          Positioned(
            left: 0,
            right: 0,
            bottom: widget.bottomPadding,
            child: const IgnorePointer(
              child: Center(
                child: SizedBox.square(
                  dimension: 22,
                  child: CircularProgressIndicator.adaptive(strokeWidth: 2),
                ),
              ),
            ),
          ),
      ],
    );
  }
}

/// SliverChildBuilderDelegate whose `shouldRebuild` defaults to true, which
/// made every shell rebuild (drag-start setState, keyboard insets, pin
/// transitions) rebuild every mounted row. Row content is derived entirely
/// from [rowBuilder] and [entries]; per-row Consumers pick up message-level
/// changes on their own, so identical inputs mean no rebuild is needed.
///
/// Unbuilt extents come from an indexed sum, updated when a row is measured.
/// Layout must not scan the remaining history on every scroll frame.
class _TimelineRowDelegate extends SliverChildBuilderDelegate {
  const _TimelineRowDelegate(
    super.builder, {
    required super.childCount,
    required super.findChildIndexCallback,
    required this.rowBuilder,
    required this.entries,
    required this.centerIndex,
    required this.reverse,
    required this.extentBetween,
  }) : super(addSemanticIndexes: false);

  final ChatTimelineRowBuilder rowBuilder;
  final List<({String id, int sourceIndex, Object? rebuildKey})> entries;
  final int centerIndex;
  final bool reverse;
  final double Function(int start, int end) extentBetween;

  @override
  double? estimateMaxScrollOffset(
    int firstIndex,
    int lastIndex,
    double leadingScrollOffset,
    double trailingScrollOffset,
  ) {
    final remaining = reverse
        ? extentBetween(0, centerIndex - lastIndex - 1)
        : extentBetween(centerIndex + lastIndex + 1, entries.length);
    return trailingScrollOffset + remaining;
  }

  @override
  bool shouldRebuild(covariant _TimelineRowDelegate oldDelegate) {
    return !identical(rowBuilder, oldDelegate.rowBuilder) ||
        !identical(entries, oldDelegate.entries) ||
        centerIndex != oldDelegate.centerIndex;
  }
}
