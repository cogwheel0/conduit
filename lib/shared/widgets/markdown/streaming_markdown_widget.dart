import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:conduit_core/models/chat_message.dart';

import '../../utils/ask_conduit_context_menu.dart';
import '../horizontal_gesture_ownership.dart';
import 'compiled_markdown_document.dart';
import '../deferred_embedded_preview.dart'
    show scheduleEmbeddedPreviewEligibilityRecheck;
import 'markdown_config.dart';
import 'markdown_compile_service.dart';
import 'markdown_display_part.dart';
import 'markdown_document_controller.dart';
import 'markdown_render_gate.dart';
import 'answer_keeper.dart';
import 'markdown_loading_skeleton.dart';

import 'package:conduit_core/utils/streaming_markdown_preparation.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:conduit/features/chat/widgets/visualization_tool_call.dart'
    show VisualizationSlot;

import 'renderer/latex_rendering_server.dart';
import 'renderer/block_renderer.dart';
import 'renderer/chunked_block_column.dart';
import 'renderer/conduit_markdown_widget.dart';
import 'renderer/fading_words.dart';

const int _streamingDiagnosticsSampleInterval = 16;

@visibleForTesting
bool debugShouldSampleStreamingMarkdownDiagnostics(
  int revision, {
  bool diagnosticsEnabled = true,
}) =>
    diagnosticsEnabled &&
    (revision == 1 || revision % _streamingDiagnosticsSampleInterval == 0);

@visibleForTesting
Map<String, Object> buildStreamingMarkdownSnapshotForTesting(
  String content, {
  bool streaming = true,
}) {
  return _buildMarkdownSnapshot(content, streaming: streaming).toMap();
}

_MarkdownRenderSnapshot _buildMarkdownSnapshot(
  String content, {
  required bool streaming,
}) {
  return _MarkdownRenderSnapshot.full(
    prepareMarkdownContent(content, streaming: streaming),
  );
}

class _MarkdownRenderSnapshot {
  const _MarkdownRenderSnapshot.empty()
    : preparedContent = const PreparedMarkdownText.empty(),
      patch = null;

  _MarkdownRenderSnapshot.full(String normalizedContent)
    : preparedContent = PreparedMarkdownText.fromString(normalizedContent),
      patch = null;

  const _MarkdownRenderSnapshot.prepared({
    required this.preparedContent,
    required this.patch,
  });

  final PreparedMarkdownText preparedContent;
  final MarkdownPreparationPatch? patch;

  String get normalizedContent => preparedContent.materialize();
  int get length => preparedContent.length;
  bool get isBlank => preparedContent.isBlank;

  Map<String, Object> toMap() => {'normalizedContent': normalizedContent};

  @override
  bool operator ==(Object other) {
    if (other is! _MarkdownRenderSnapshot) return false;
    if (patch != null || other.patch != null) {
      return patch?.sessionId == other.patch?.sessionId &&
          patch?.revision == other.patch?.revision;
    }
    return other.preparedContent == preparedContent;
  }

  @override
  int get hashCode => patch == null
      ? preparedContent.hashCode
      : Object.hash(patch!.sessionId, patch!.revision);
}

class StreamingMarkdownWidget extends ConsumerStatefulWidget {
  const StreamingMarkdownWidget({
    super.key,
    required this.content,
    required this.isStreaming,
    this.onTapLink,
    this.imageBuilderOverride,
    this.sources,
    this.onSourceTap,
    this.askConduitComposerTargetId,
    this.stateScopeId,
    this.answerId,
    this.keeper,
    this.enableStreamingTextFade = true,
    this.isFirst = true,
    this.isLast = true,
    this.isSelectable = true,
    this.isNew = false,
    this.fadingOrder,
    this.debugTreatAsWidgetTest,
    this.debugRenderInterval,
    this.debugOnCompiledViewMounted,
    this.debugOnCompiledViewDisposed,
    this.debugOnStreamingRefreshFrame,
    this.debugOnBaseRender,
  });

  final String content;
  final bool isStreaming;
  final MarkdownLinkTapCallback? onTapLink;
  final Widget Function(Uri uri, String? title, String? alt)?
  imageBuilderOverride;

  /// Sources for inline citation badge rendering.
  /// When provided, [1] patterns will be rendered as clickable badges.
  final List<ChatSourceReference>? sources;

  /// Callback when a source badge is tapped.
  final void Function(int sourceIndex)? onSourceTap;

  /// Composer target that should receive "Ask Conduit" insertions.
  ///
  /// When null, this markdown surface uses Flutter's default selection menu.
  final String? askConduitComposerTargetId;

  /// Optional scope used to preserve state for remounted markdown blocks.
  final String? stateScopeId;

  /// The answer the text is of. When only [stateScopeId] changes, another
  /// version of it comes: the text shown stays until that one is prepared.
  final String? answerId;

  /// Told while text that ended is not all laid out. Its formulas ask it, too.
  final AnswerKeeper? keeper;

  /// Whether the text begins, and ends, what it is a part of. Where it doesn't, its
  /// first and last block keep the room they have between two blocks.
  final bool isFirst;
  final bool isLast;

  /// False where what it is a part of is selected as one.
  final bool isSelectable;

  /// Whether it came while what it is a part of was on screen: its first words
  /// come in, too. All of them do so in one [fadingOrder].
  final bool isNew;
  final FadingOrder? fadingOrder;

  /// Controls fading newly appended visible text while streaming.
  ///
  /// It is painted alone: [FadingWords].
  final bool enableStreamingTextFade;

  @visibleForTesting
  final bool? debugTreatAsWidgetTest;

  @visibleForTesting
  final Duration? debugRenderInterval;

  @visibleForTesting
  final VoidCallback? debugOnCompiledViewMounted;

  @visibleForTesting
  final VoidCallback? debugOnCompiledViewDisposed;

  @visibleForTesting
  final VoidCallback? debugOnStreamingRefreshFrame;

  /// Invoked each time the compiled view rebuilds its cached base span tree
  /// (once per content change, never per fade frame).
  @visibleForTesting
  final VoidCallback? debugOnBaseRender;

  @override
  ConsumerState<StreamingMarkdownWidget> createState() =>
      _StreamingMarkdownWidgetState();
}

class _StreamingMarkdownWidgetState
    extends ConsumerState<StreamingMarkdownWidget>
    with WidgetsBindingObserver {
  late final MarkdownCompileService _compileService;
  late final MarkdownDocumentController _documentController;
  final GlobalKey _markdownContentKey = GlobalKey();
  final Map<String, CompiledMarkdownDocument> _displayPartDocumentCache =
      <String, CompiledMarkdownDocument>{};
  // buildMarkdownDisplayParts re-derives one sub-document per root block and
  // deep-compares each against the cache — O(whole message) string work. The
  // widget rebuilds far more often than the compiled document changes (shell
  // rebuilds, fade frames), so memoize the split by document identity.
  CompiledMarkdownDocument? _displayPartsSourceDocument;
  bool _displayPartsWereStreaming = false;
  List<MarkdownDisplayPart>? _displayPartsMemo;

  /// Whether some of the text is on screen: a part that comes now is new.
  late bool _hasBuiltParts = widget.isNew;
  late final FadingOrder _fadingOrder = widget.fadingOrder ?? FadingOrder();
  /// The [StreamingMarkdownWidget.stateScopeId] of the version still shown
  /// while the chosen one is prepared.
  String? _shownScopeId;
  int _versionsShown = 0;

  String? get _scopeId => _shownScopeId ?? widget.stateScopeId;

  // Unique per-instance prefix used when no stateScopeId is supplied, so two
  // scope-less StreamingMarkdownWidgets on the same route don't share
  // PageStorage keys (markdown_compile_service reuses block ids across unrelated
  // documents, so a raw partId is not unique on its own).
  static int _scopelessInstanceCounter = 0;
  static int _preparationSessionCounter = 0;
  late final String _scopelessFallbackScopeId =
      'sm${_scopelessInstanceCounter++}';
  String? _preparationSessionId;
  int _nextPreparationRevision = 1;
  int _acknowledgedPreparationRevision = 0;
  PreparedMarkdownText _preparedStreamingContent =
      const PreparedMarkdownText.empty();
  _MarkdownRenderSnapshot _snapshot = const _MarkdownRenderSnapshot.empty();
  Timer? _debugStreamingDelayTimer;
  bool _snapshotInFlight = false;
  bool _settledSnapshotInFlight = false;
  bool _settledPreparationPending = false;
  ({String content, int generation, bool clearStaleDocument})?
  _pendingSettledSnapshot;
  bool _streamingRefreshFrameScheduled = false;
  String? _pendingStreamingContent;
  int _snapshotGeneration = 0;
  bool _isAppForeground = true;
  bool _isRouteVisible = true;
  ImageBuilder? _adaptedImageBuilder;
  // Chunked block inflation registers here while revealing; completion
  // re-arms SelectionArea wrapping via the listener.
  final MarkdownRenderGate _renderGate = MarkdownRenderGate();

  CompiledMarkdownDocument? get _compiledDocument =>
      _documentController.compiledDocument;

  String get _compiledPreparedContent =>
      _documentController.compiledPreparedContent;

  bool _compiledMatchesSnapshot(_MarkdownRenderSnapshot snapshot) {
    final patch = snapshot.patch;
    if (patch == null) {
      return _compiledPreparedContent == snapshot.normalizedContent;
    }
    return _documentController.compiledStreamingSessionId == patch.sessionId &&
        _documentController.compiledStreamingRevision == patch.revision;
  }

  void _handleRenderGateChanged() {
    if (!mounted) return;
    _tellKeeper();
    // The gate flips to incomplete while a chunked descendant inflates —
    // that is mid-build, where an ancestor setState is illegal. Both edges
    // of the gate only need to take visual effect by the next frame.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _renderGate.addListener(_handleRenderGateChanged);
    _isAppForeground = _isLifecycleForeground(
      WidgetsBinding.instance.lifecycleState,
    );
    _compileService = ref.read(markdownCompileServiceProvider);
    _adaptedImageBuilder = _adaptImageBuilder(widget.imageBuilderOverride);
    _documentController = MarkdownDocumentController(
      readCompiler: () => _compileService,
      isWidgetTest: () => _isWidgetTest,
      onStateChanged: _applyCompiledDocumentState,
    );
    final compiler = _compileService;
    if (widget.isStreaming) _startFormulasFor(widget.content, seen: 0);
    if (!widget.isStreaming) {
      _mountSettledContent(compiler);
    } else if (widget.content.length <= _synchronousMountCharCap) {
      // A row built anew while its answer runs already had its height: empty
      // for a frame, it would let the transcript fall back and return.
      final prepared = prepareMarkdownContent(widget.content, streaming: true);
      _snapshot = _MarkdownRenderSnapshot.full(prepared);
      _documentController.applyDirectDocument(
        compiler.compilePreparedSynchronously(prepared),
      );
    } else if (widget.content.trim().isNotEmpty) {
      _initStreamingDeferredMount();
    }
    _tellKeeper();
  }

  /// Above this size a settled mount never prepares/compiles synchronously:
  /// the multi-pass normalization + parse of a very large body froze the UI
  /// for over a second when opening a conversation cold. Over-cap bodies
  /// mount an approximate skeleton and compile off-frame; the one-time
  /// extent correction when the real document lands is absorbed by the
  /// timeline's anchor maintenance / latest-follow, and is invisible next to
  /// a freeze. Typical assistant messages stay well below this cap, so
  /// scroll-up-through-history keeps its exact-extent mount guarantee.
  static const int _synchronousMountCharCap = 20000;

  /// Resolves a settled body at mount time.
  ///
  /// Settled rows must mount at their final extent or the timeline jumps
  /// while scrolling through history, so mounts are synchronous when cheap:
  /// memoized prepare + cached compile apply directly with no string work,
  /// and uncached bodies under [_synchronousMountCharCap] prepare and
  /// compile in-frame. Only over-cap giants go async behind a skeleton.
  void _mountSettledContent(MarkdownCompileService compiler) {
    final content = widget.content;
    final memoizedPrepared = compiler.peekSettledPrepared(content);
    if (memoizedPrepared != null) {
      final cachedDocument = compiler.peekPrepared(memoizedPrepared);
      if (cachedDocument != null) {
        _snapshot = _MarkdownRenderSnapshot.full(memoizedPrepared);
        _documentController.applyDirectDocument(cachedDocument);
        return;
      }
    }
    // Widget tests stay on the synchronous deterministic path so settled
    // fixtures render fully on the first pump regardless of size.
    if (_isWidgetTest || content.length <= _synchronousMountCharCap) {
      final prepared =
          memoizedPrepared ?? prepareMarkdownContent(content, streaming: false);
      compiler.memoizeSettledPrepared(content, prepared);
      _snapshot = _MarkdownRenderSnapshot.full(prepared);
      final document =
          compiler.peekPrepared(prepared) ??
          compiler.compilePreparedSynchronously(prepared);
      _documentController.applyDirectDocument(document);
      return;
    }
    _queueSettledSnapshot(content, generation: _snapshotGeneration);
  }

  /// After one `$` a command or a single letter: no price, and no `$NAME`.
  static final _formulaOpens = RegExp(
    r'\$\$|\\[(\[]|\\begin\{|(?<!\\)\$(?:\\[A-Za-z]|[A-Za-z][^A-Za-z])',
  );

  /// Starts the engine as a formula opens in the stream: it takes longer than
  /// the formula does to be written.
  static void _startFormulasFor(String content, {required int seen}) {
    if (LatexRenderingServer.isStarted || content.length <= seen) return;
    if (_formulaOpens.hasMatch(content.substring(math.max(0, seen - 6)))) {
      LatexRenderingServer.prewarm();
    }
  }

  void _initStreamingDeferredMount() {
    // Long normalization performs several full-string passes. For a row that
    // mounts mid-stream, keep it off the first UI frame and let the existing
    // generation checks reject stale results as the stream advances.
    if (widget.content.length > markdownSynchronousPrepareThreshold) {
      // Route a long initial snapshot through the same coalescing window as
      // subsequent token updates. Starting it immediately would make the
      // seed snapshot consume a worker slot even when a newer stream value
      // arrives during the first frame.
      _markPendingStreamingContent(widget.content);
      _scheduleStreamingRefresh();
    } else {
      // Test doubles and platform-specific backends may still request the
      // async path for small inputs. Those are cheap and should remain
      // available on the initial frame.
      unawaited(_refreshStreamingSnapshot(widget.content));
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _updateRouteVisibility();
  }

  @override
  void didUpdateWidget(covariant StreamingMarkdownWidget oldWidget) {
    super.didUpdateWidget(oldWidget);
    final scopeChanged = widget.stateScopeId != oldWidget.stateScopeId;
    final imageBuilderChanged = !identical(
      widget.imageBuilderOverride,
      oldWidget.imageBuilderOverride,
    );
    if (scopeChanged) {
      _retirePreparationSession();
    }
    if (imageBuilderChanged) {
      _adaptedImageBuilder = _adaptImageBuilder(widget.imageBuilderOverride);
    }
    if (!identical(widget.sources, oldWidget.sources) ||
        widget.onSourceTap != oldWidget.onSourceTap ||
        widget.onTapLink != oldWidget.onTapLink ||
        imageBuilderChanged ||
        scopeChanged) {
      setState(() {});
    }
    if (!scopeChanged &&
        widget.content == oldWidget.content &&
        widget.isStreaming == oldWidget.isStreaming) {
      return;
    }

    if (!widget.isStreaming) {
      final isOtherVersion =
          scopeChanged &&
          !oldWidget.isStreaming &&
          widget.answerId != null &&
          widget.answerId == oldWidget.answerId;
      if (isOtherVersion) _shownScopeId ??= oldWidget.stateScopeId;
      final clearsText = scopeChanged && !isOtherVersion;
      _retirePreparationSession();
      _invalidatePendingAsyncSnapshot();
      final compiler = _compileService;
      if (oldWidget.isStreaming &&
          !scopeChanged &&
          widget.content.length <= _synchronousMountCharCap) {
        // The answer's buttons come in this frame: words still being compiled
        // would push them down afterwards.
        _mountSettledContent(compiler);
      } else if (compiler.shouldPrepareSynchronously(
        widget.content,
        widgetTest: _isWidgetTest,
      )) {
        _settledPreparationPending = false;
        _applyPreparedSnapshotIfNeeded(
          prepareMarkdownContent(widget.content, streaming: false),
          // A scope change means a new message/version, not a continuation of
          // the current content. Clear stale content while the new body compiles.
          clearStaleDocument: clearsText,
        );
      } else {
        if (clearsText) {
          _documentController.clearDocument();
        }
        final generation = _snapshotGeneration;
        _queueSettledSnapshot(
          widget.content,
          generation: generation,
          clearStaleDocument: clearsText,
        );
      }
      _tellKeeper();
      return;
    }

    _startFormulasFor(widget.content, seen: oldWidget.content.length);
    final compiler = _compileService;
    if (_canActivelyRefreshStreamingMarkdown &&
        compiler.shouldPrepareSynchronously(
          widget.content,
          widgetTest: _isWidgetTest,
        )) {
      _retirePreparationSession();
      final preparedContent = prepareMarkdownContent(
        widget.content,
        streaming: true,
      );
      if (_needsPreparedSnapshotUpdate(preparedContent)) {
        widget.debugOnStreamingRefreshFrame?.call();
      }
      _invalidatePendingAsyncSnapshot();
      _applyPreparedSnapshotIfNeeded(
        preparedContent,
        clearStaleDocument: scopeChanged,
      );
      return;
    }

    // Deferred streaming path: the body needs an async compile, so the new
    // document won't be ready this frame. On a scope change, clear the previous
    // scope's document now — deferring the clear to the scheduled refresh would
    // let the old document paint for one frame under the new scope (#541). The
    // scheduled refresh below then compiles the new content. (The sync paths
    // above clear/replace the document synchronously and don't need this.)
    // A settled preparation may still be running from the previous widget
    // state. Its generation check prevents publication, while clearing its
    // queued successor and loading flag keeps streaming blank until its own
    // snapshot is ready (streaming must never show the settled skeleton).
    _pendingSettledSnapshot = null;
    _settledPreparationPending = false;
    if (scopeChanged || !_grew(oldWidget.content, widget.content)) {
      _retirePreparationSession();
      _invalidatePendingAsyncSnapshot();
    }
    if (scopeChanged) _documentController.clearDocument();
    _markPendingStreamingContent(widget.content);
    _scheduleStreamingRefresh();
  }

  /// Whether [text] is [before] with more in it: at its end, or inside, as a
  /// thought grows whose block is closed behind it. What is being made of
  /// [before] is worth drawing then: where text comes faster than it is made,
  /// there would be nothing to draw otherwise.
  static bool _grew(String before, String text) {
    if (text.startsWith(before)) return true;
    if (text.length < before.length) return false;
    var same = 0;
    while (before.codeUnitAt(same) == text.codeUnitAt(same)) {
      same++;
    }
    return text.endsWith(before.substring(same));
  }

  bool get _isWidgetTest =>
      widget.debugTreatAsWidgetTest ??
      WidgetsBinding.instance.runtimeType.toString().contains('Test');

  String _ensurePreparationSession() {
    final existing = _preparationSessionId;
    if (existing != null) return existing;
    final scope = widget.stateScopeId ?? _scopelessFallbackScopeId;
    final sessionId = 'markdown-${_preparationSessionCounter++}:$scope';
    _preparationSessionId = sessionId;
    _nextPreparationRevision = 1;
    _acknowledgedPreparationRevision = 0;
    _preparedStreamingContent = const PreparedMarkdownText.empty();
    return sessionId;
  }

  void _retirePreparationSession() {
    final sessionId = _preparationSessionId;
    _preparationSessionId = null;
    _nextPreparationRevision = 1;
    _acknowledgedPreparationRevision = 0;
    _preparedStreamingContent = const PreparedMarkdownText.empty();
    if (sessionId == null) return;
    unawaited(_compileService.releaseStreamingPreparationSession(sessionId));
  }

  @override
  void dispose() {
    final keeper = widget.keeper;
    if (keeper != null) {
      WidgetsBinding.instance.addPostFrameCallback(
        (_) => keeper.prepared(this),
      );
    }
    WidgetsBinding.instance.removeObserver(this);
    _renderGate
      ..removeListener(_handleRenderGateChanged)
      ..dispose();
    _debugStreamingDelayTimer?.cancel();
    _retirePreparationSession();
    _documentController.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final nextIsForeground = _isLifecycleForeground(state);
    if (_isAppForeground == nextIsForeground) {
      return;
    }
    _isAppForeground = nextIsForeground;
    if (!nextIsForeground) {
      _compileService.retireIdleWorkers();
    }
    _handleStreamingRefreshVisibilityChanged();
  }

  @override
  void didHaveMemoryPressure() {
    _displayPartDocumentCache.clear();
    _displayPartsSourceDocument = null;
    _displayPartsMemo = null;
    _compileService.handleMemoryPressure();
  }

  void _scheduleStreamingRefresh() {
    if (!widget.isStreaming || !_canActivelyRefreshStreamingMarkdown) {
      _debugStreamingDelayTimer?.cancel();
      _debugStreamingDelayTimer = null;
      return;
    }
    if (_streamingRefreshFrameScheduled || _debugStreamingDelayTimer != null) {
      return;
    }
    final interval = _isWidgetTest ? Duration.zero : widget.debugRenderInterval;
    if (interval != null && interval > Duration.zero) {
      _debugStreamingDelayTimer = Timer(
        interval,
        _scheduleStreamingRefreshFrame,
      );
      return;
    }
    _scheduleStreamingRefreshFrame();
  }

  void _invalidatePendingAsyncSnapshot() {
    _debugStreamingDelayTimer?.cancel();
    _debugStreamingDelayTimer = null;
    _pendingStreamingContent = null;
    _pendingSettledSnapshot = null;
    _settledPreparationPending = false;
    _snapshotGeneration += 1;
    _documentController.invalidatePending();
  }

  void _markPendingStreamingContent(String content) {
    if (_pendingStreamingContent == content) {
      return;
    }
    // What is being prepared stays good: this one is that with more in it.
    _pendingStreamingContent = content;
  }

  void _scheduleStreamingRefreshFrame() {
    _debugStreamingDelayTimer?.cancel();
    _debugStreamingDelayTimer = null;
    if (!widget.isStreaming ||
        !_canActivelyRefreshStreamingMarkdown ||
        _streamingRefreshFrameScheduled ||
        _snapshotInFlight) {
      return;
    }
    _streamingRefreshFrameScheduled = true;
    // Start preparation before the build phase. A post-frame callback would
    // consume a platform-view composition frame just to launch the work, then
    // require another frame to show the result. The native Liquid Glass chrome
    // stays mounted; only the mutable Markdown tail is refreshed.
    WidgetsBinding.instance.scheduleFrameCallback((_) {
      _streamingRefreshFrameScheduled = false;
      if (!mounted ||
          !widget.isStreaming ||
          !_canActivelyRefreshStreamingMarkdown) {
        return;
      }
      final pendingContent = _pendingStreamingContent;
      if (pendingContent == null) {
        return;
      }
      if (_snapshotInFlight) {
        return;
      }
      widget.debugOnStreamingRefreshFrame?.call();
      _pendingStreamingContent = null;
      unawaited(_refreshStreamingSnapshot(pendingContent));
    });
  }

  Future<void> _refreshStreamingSnapshot(String content) async {
    if (_snapshotInFlight) {
      _markPendingStreamingContent(content);
      return;
    }

    _snapshotInFlight = true;
    final generation = _snapshotGeneration;
    try {
      final compiler = _compileService;
      if (compiler.shouldPrepareSynchronously(
        content,
        widgetTest: _isWidgetTest,
      )) {
        final synchronousPrepared = prepareMarkdownContent(
          content,
          streaming: true,
        );
        _applyPreparedSnapshotIfNeeded(synchronousPrepared);
        return;
      }
      final sessionId = _ensurePreparationSession();
      final revision = _nextPreparationRevision++;
      final collectDiagnostics =
          !kReleaseMode &&
          debugShouldSampleStreamingMarkdownDiagnostics(revision);
      final patch = await compiler.prepareStreamingContent(
        MarkdownPreparationRequest(
          sessionId: sessionId,
          revision: revision,
          expectedBaseRevision: _acknowledgedPreparationRevision,
          content: content,
          streaming: true,
          collectMetrics: collectDiagnostics,
          verifyParity: kDebugMode && collectDiagnostics,
        ),
      );
      if (_preparationSessionId != sessionId || patch.isStale) {
        return;
      }
      if (patch.isIncremental &&
          patch.baseRevision != _acknowledgedPreparationRevision) {
        _retirePreparationSession();
        if (mounted && generation == _snapshotGeneration) {
          _applyPreparedSnapshotIfNeeded(
            prepareMarkdownContent(content, streaming: true),
          );
        }
        return;
      }

      final previousPreparedContent = _preparedStreamingContent;
      final preparedContent = previousPreparedContent.applyPatch(patch);
      _preparedStreamingContent = preparedContent;
      _acknowledgedPreparationRevision = patch.revision;
      final preparedChanged =
          patch.preparedRetainLength != previousPreparedContent.length ||
          patch.replacementTail.isNotEmpty;
      final visibleAlreadyMatches =
          !preparedChanged && _snapshot.preparedContent == preparedContent;
      if ((!preparedChanged && visibleAlreadyMatches) ||
          !mounted ||
          generation != _snapshotGeneration) {
        return;
      }
      _applyPreparedPatchIfNeeded(preparedContent, patch);
    } catch (_) {
      if (!mounted || generation != _snapshotGeneration) {
        return;
      }
      _retirePreparationSession();
      _applyPreparedSnapshotIfNeeded(
        prepareMarkdownContent(content, streaming: true),
      );
    } finally {
      _snapshotInFlight = false;
      if (_pendingStreamingContent != null &&
          (generation != _snapshotGeneration ||
              _pendingStreamingContent != content) &&
          mounted) {
        _scheduleStreamingRefresh();
      }
    }
  }

  Future<void> _refreshSettledSnapshot(
    String content, {
    required int generation,
    bool clearStaleDocument = false,
  }) async {
    String preparedContent;
    try {
      preparedContent = await ref
          .read(markdownCompileServiceProvider)
          .prepareContent(content, streaming: false);
    } catch (_) {
      // Preserve rendering if the long-lived worker is unavailable. The
      // service normally handles this fallback itself; this also protects test
      // doubles and unexpected disposal races.
      preparedContent = prepareMarkdownContent(content, streaming: false);
    }
    if (!mounted ||
        generation != _snapshotGeneration ||
        widget.isStreaming ||
        widget.content != content) {
      // A stale refresh must not leave the pending flag set forever: when no
      // newer settled snapshot is queued to clear it, a blank snapshot would
      // otherwise render an indefinite loading skeleton.
      if (mounted && _pendingSettledSnapshot == null) {
        _settledPreparationPending = false;
      }
      return;
    }

    final needsUpdate = _needsPreparedSnapshotUpdate(preparedContent);
    _settledPreparationPending = false;
    if (needsUpdate) {
      _applyPreparedSnapshotIfNeeded(
        preparedContent,
        clearStaleDocument: clearStaleDocument,
      );
    } else {
      setState(() {});
    }
    _tellKeeper();
  }

  void _tellKeeper() {
    final whole =
        widget.isStreaming ||
        !_settledPreparationPending &&
            _renderGate.isComplete &&
            (_snapshot.isBlank ||
                _compiledDocument != null &&
                    _compiledMatchesSnapshot(_snapshot));
    if (whole) {
      widget.keeper?.prepared(this);
    } else {
      widget.keeper?.preparing(this, hasText: _compiledDocument != null);
    }
  }

  void _queueSettledSnapshot(
    String content, {
    required int generation,
    bool clearStaleDocument = false,
  }) {
    final previous = _pendingSettledSnapshot;
    _pendingSettledSnapshot = (
      content: content,
      generation: generation,
      clearStaleDocument:
          clearStaleDocument || (previous?.clearStaleDocument ?? false),
    );
    _settledPreparationPending = true;
    if (!_settledSnapshotInFlight) {
      unawaited(_drainSettledSnapshots());
    }
  }

  Future<void> _drainSettledSnapshots() async {
    if (_settledSnapshotInFlight) return;
    _settledSnapshotInFlight = true;
    try {
      while (mounted) {
        final pending = _pendingSettledSnapshot;
        if (pending == null) break;
        _pendingSettledSnapshot = null;
        await _refreshSettledSnapshot(
          pending.content,
          generation: pending.generation,
          clearStaleDocument: pending.clearStaleDocument,
        );
      }
    } finally {
      _settledSnapshotInFlight = false;
      if (mounted && _pendingSettledSnapshot != null) {
        unawaited(_drainSettledSnapshots());
      }
    }
  }

  void _applySnapshot(
    _MarkdownRenderSnapshot nextSnapshot, {
    bool clearStaleDocument = false,
  }) {
    final changed = _snapshot != nextSnapshot;
    if (!changed) {
      if (_compiledDocument == null ||
          !_compiledMatchesSnapshot(nextSnapshot)) {
        _resolveCompiledDocument(
          nextSnapshot,
          clearStaleDocument: clearStaleDocument,
        );
      }
      return;
    }
    if (!mounted) {
      _snapshot = nextSnapshot;
      _resolveCompiledDocument(
        nextSnapshot,
        clearStaleDocument: clearStaleDocument,
      );
      return;
    }
    setState(() => _snapshot = nextSnapshot);
    _resolveCompiledDocument(
      nextSnapshot,
      clearStaleDocument: clearStaleDocument,
    );
  }

  /// Adapts the legacy [imageBuilderOverride] callback
  /// to the [ImageBuilder] signature used by the custom
  /// renderer.
  ImageBuilder? _adaptImageBuilder(
    Widget Function(Uri uri, String? title, String? alt)? override,
  ) {
    if (override == null) return null;
    return (String src, String? alt, String? title) {
      final uri = Uri.tryParse(src);
      if (uri == null) return const SizedBox.shrink();
      return override(uri, title, alt);
    };
  }

  @override
  Widget build(BuildContext context) {
    final keeper = widget.keeper;
    final text = _buildText(context);
    return keeper == null
        ? text
        : AnswerKeeperScope(keeper: keeper, child: text);
  }

  Widget _buildText(BuildContext context) {
    final snapshot = _snapshot;
    if (snapshot.isBlank) {
      if (_settledPreparationPending && widget.content.trim().isNotEmpty) {
        return MarkdownLoadingSkeleton(contentLength: widget.content.length);
      }
      return const SizedBox.shrink();
    }

    final compiledDocument = _compiledDocument;
    final hasFreshCompiledDocument =
        compiledDocument != null && _compiledMatchesSnapshot(snapshot);
    if (_shouldShowLoadingSkeleton(
      snapshot: snapshot,
      compiledDocument: compiledDocument,
      hasFreshCompiledDocument: hasFreshCompiledDocument,
    )) {
      return MarkdownLoadingSkeleton(contentLength: snapshot.length);
    }
    if (compiledDocument == null) {
      return const SizedBox.shrink();
    }
    if (_shownScopeId != null &&
        hasFreshCompiledDocument &&
        !_settledPreparationPending) {
      _shownScopeId = null;
      _versionsShown += 1;
    }
    // Once a compiled document exists, always render it — even when it is stale
    // (a newer snapshot is still compiling). Replacing already-rendered content
    // with a placeholder/blank causes the streaming body to flash whenever the
    // turn phase flips to non-streaming mid-response (issue #540). The stale
    // document is valid markdown and is superseded by `_applyCompiledDocumentState`
    // within a frame once the fresh compile lands.

    final result = KeyedSubtree(
      key: _markdownContentKey,
      child: MarkdownRenderGateScope(
        gate: _renderGate,
        child: _buildMarkdownDisplayParts(compiledDocument),
      ),
    );

    // Only wrap in SelectionArea when not streaming, no settled normalization
    // is pending, AND the rendered document is fresh for the current content.
    // A stale/equivalent document shown during ongoing updates (the
    // responseDone-gap growing-content path that #540's fix now keeps on screen)
    // must not be made selectable: SelectionArea over rapidly-changing content
    // triggers concurrent-modification errors in Flutter's selection system.
    // Chunked inflation mutates children per frame, so it also holds this off.
    // A version that stays until another is prepared doesn't change.
    if (!widget.isSelectable ||
        widget.isStreaming ||
        _shownScopeId == null &&
            (_settledPreparationPending || !hasFreshCompiledDocument) ||
        !_renderGate.isComplete) {
      return result;
    }

    return AnswerSelectionArea(
      composerTargetId: widget.askConduitComposerTargetId,
      child: result,
    );
  }

  Widget _buildMarkdownDisplayParts(CompiledMarkdownDocument document) {
    var stableParts = _displayPartsMemo;
    if (stableParts == null ||
        !identical(document, _displayPartsSourceDocument) ||
        widget.isStreaming != _displayPartsWereStreaming) {
      final parts = buildMarkdownDisplayParts(
        document,
        isStreaming: widget.isStreaming,
      );
      stableParts = parts.isEmpty
          ? const <MarkdownDisplayPart>[]
          : _reuseStableDisplayPartDocuments(parts);
      _displayPartsSourceDocument = document;
      _displayPartsWereStreaming = widget.isStreaming;
      _displayPartsMemo = stableParts;
    }
    if (stableParts.isEmpty) {
      _displayPartDocumentCache.clear();
      return _buildMarkdownWithCitations(
        document: document,
        stateScopeId: _scopeId,
        trimLastBlockBottomPadding: widget.isLast,
        trimFirstBlockTopPadding: widget.isFirst,
      );
    }

    final visualizationRows = VisualizationSlot.rowsIn(
      context,
      stableParts.map((part) => part.document),
    );
    final partWidgets = <Widget>[
      for (var index = 0; index < stableParts.length; index += 1)
        KeyedSubtree(
          key: ValueKey<String>(
            'markdown-display-part:${stableParts[index].partId}',
          ),
          child: VisualizationSlot.around(
            context,
            stableParts[index].document,
            visualizationRows,
            FadingWords(
              enabled: widget.isStreaming && widget.enableStreamingTextFade,
              isWanted: widget.enableStreamingTextFade,
              isNew: _hasBuiltParts,
              order: _fadingOrder,
              child: _buildMarkdownWithCitations(
                document: stableParts[index].document,
                stateScopeId: _stateScopeIdForPart(stableParts[index]),
                trimLastBlockBottomPadding:
                    widget.isLast && index == stableParts.length - 1,
                trimFirstBlockTopPadding: widget.isFirst && index == 0,
              ),
            ),
          ),
        ),
    ];

    _hasBuiltParts = true;

    // This column — not the per-part block columns — is where a giant
    // settled message inflates: the display-part split produces one
    // single-block sub-document per root block, so the sub-documents are
    // always under ConduitMarkdownWidget's own chunk threshold and the
    // freeze lives in inflating thousands of parts here in one frame.
    //
    // The chunked column is used unconditionally (it renders a plain Column
    // when everything is revealed) so the body's widget type never changes.
    // An earlier version latched a type choice on the first build, which
    // left a body that mounted small and later grew past the threshold —
    // e.g. a local stub replaced by full server content — on the plain
    // column, re-creating the multi-second inflation freeze. Streaming
    // reveals immediately (blocks arrive one at a time; the live tail must
    // never trail the pin/extent math), and that progress is monotonic, so
    // the streaming→settled flip re-inflates nothing.
    return VisualizationSlot.owning(
      visualizationRows,
      ChunkedBlockColumn(
        // Laid out anew for another version, from the end that is read.
        key: ValueKey(_versionsShown),
        revealImmediately: widget.isStreaming,
        children: partWidgets,
      ),
    );
  }

  List<MarkdownDisplayPart> _reuseStableDisplayPartDocuments(
    List<MarkdownDisplayPart> parts,
  ) {
    final activePartIds = <String>{};
    final stableParts = <MarkdownDisplayPart>[];
    for (final part in parts) {
      activePartIds.add(part.partId);
      final previousDocument = _displayPartDocumentCache[part.partId];
      final stableDocument =
          previousDocument != null && previousDocument == part.document
          ? previousDocument
          : part.document;
      _displayPartDocumentCache[part.partId] = stableDocument;
      stableParts.add(part.copyWith(document: stableDocument));
    }
    _displayPartDocumentCache.removeWhere(
      (partId, _) => !activePartIds.contains(partId),
    );
    return stableParts;
  }

  /// Builds markdown with inline citation badges.
  ///
  /// Citations like [1], [2] are rendered as clickable
  /// badges inline with the text.
  Widget _buildMarkdownWithCitations({
    required CompiledMarkdownDocument document,
    required String? stateScopeId,
    required bool trimLastBlockBottomPadding,
    required bool trimFirstBlockTopPadding,
  }) {
    return ConduitMarkdownWidget(
      compiledDocument: document,
      onLinkTap: widget.onTapLink,
      imageBuilder: _adaptedImageBuilder,
      sources: widget.sources,
      onSourceTap: widget.onSourceTap,
      stateScopeId: stateScopeId,
      heavyBlockPolicy: widget.isStreaming
          ? MarkdownHeavyBlockPolicy.defer
          : MarkdownHeavyBlockPolicy.eager,
      trimLastBlockBottomPadding: trimLastBlockBottomPadding,
      trimFirstBlockTopPadding: trimFirstBlockTopPadding,
      debugOnCompiledViewMounted: widget.debugOnCompiledViewMounted,
      debugOnCompiledViewDisposed: widget.debugOnCompiledViewDisposed,
      debugOnBaseRender: widget.debugOnBaseRender,
    );
  }

  String? _stateScopeIdForPart(MarkdownDisplayPart part) {
    final scope = _scopeId;
    if (scope == null || scope.isEmpty) {
      return '$_scopelessFallbackScopeId:${part.partId}';
    }
    return '$scope:${part.partId}';
  }

  void _resolveCompiledDocument(
    _MarkdownRenderSnapshot snapshot, {
    bool clearStaleDocument = false,
  }) {
    if (widget.isStreaming) {
      final patch = snapshot.patch;
      if (patch != null) {
        _documentController.resolveStreamingPreparedPatch(
          snapshot.preparedContent,
          patch,
          clearDocumentWhenAsync: clearStaleDocument,
        );
      } else {
        _documentController.resolveStreamingPrepared(
          snapshot.normalizedContent,
          clearDocumentWhenAsync: clearStaleDocument,
        );
      }
      return;
    }
    _documentController.resolvePrepared(
      snapshot.normalizedContent,
      clearDocumentWhenAsync: clearStaleDocument,
    );
  }

  bool _needsPreparedSnapshotUpdate(String preparedContent) {
    if (preparedContent != _snapshot.normalizedContent) {
      return true;
    }
    return _compiledDocument == null ||
        _compiledPreparedContent != preparedContent;
  }

  void _applyPreparedSnapshotIfNeeded(
    String preparedContent, {
    bool clearStaleDocument = false,
  }) {
    if (!_needsPreparedSnapshotUpdate(preparedContent)) {
      return;
    }
    _applySnapshot(
      _MarkdownRenderSnapshot.full(preparedContent),
      clearStaleDocument: clearStaleDocument,
    );
  }

  void _applyPreparedPatchIfNeeded(
    PreparedMarkdownText preparedContent,
    MarkdownPreparationPatch patch, {
    bool clearStaleDocument = false,
  }) {
    final nextSnapshot = _MarkdownRenderSnapshot.prepared(
      preparedContent: preparedContent,
      patch: patch,
    );
    if (_snapshot == nextSnapshot &&
        _compiledDocument != null &&
        _compiledMatchesSnapshot(nextSnapshot)) {
      return;
    }
    _applySnapshot(nextSnapshot, clearStaleDocument: clearStaleDocument);
  }

  bool get _canActivelyRefreshStreamingMarkdown =>
      _isAppForeground && _isRouteVisible;

  bool _isLifecycleForeground(AppLifecycleState? state) =>
      state == null ||
      state == AppLifecycleState.resumed ||
      state == AppLifecycleState.inactive;

  bool _computeRouteVisibility() {
    return TickerMode.valuesOf(context).enabled &&
        (ModalRoute.isCurrentOf(context) ?? true);
  }

  void _updateRouteVisibility() {
    final nextIsRouteVisible = _computeRouteVisibility();
    if (_isRouteVisible == nextIsRouteVisible) {
      return;
    }
    _isRouteVisible = nextIsRouteVisible;
    _handleStreamingRefreshVisibilityChanged();
  }

  void _handleStreamingRefreshVisibilityChanged() {
    if (!widget.isStreaming) {
      return;
    }
    if (!_canActivelyRefreshStreamingMarkdown) {
      _debugStreamingDelayTimer?.cancel();
      _debugStreamingDelayTimer = null;
      return;
    }
    if (_pendingStreamingContent != null) {
      _scheduleStreamingRefresh();
    }
  }

  bool _shouldShowLoadingSkeleton({
    required _MarkdownRenderSnapshot snapshot,
    required CompiledMarkdownDocument? compiledDocument,
    required bool hasFreshCompiledDocument,
  }) {
    if (widget.isStreaming || snapshot.isBlank) {
      return false;
    }
    if (hasFreshCompiledDocument) {
      return false;
    }
    // The loading skeleton is strictly a first-paint state: it may only appear
    // when no compiled document exists yet. Once any valid document has been
    // rendered, a stale-but-valid document is kept on screen during async
    // recompiles instead of regressing to the skeleton (issue #540).
    if (compiledDocument != null) {
      return false;
    }
    return true;
  }

  void _applyCompiledDocumentState(CompiledMarkdownDocument? document) {
    if (!mounted) {
      return;
    }
    // Rebuild so the freshly compiled document (or a cleared document) is
    // reflected. Any stale document already on screen is superseded here.
    setState(() {});
    _tellKeeper();
    scheduleEmbeddedPreviewEligibilityRecheck();
  }
}

extension StreamingMarkdownExtension on String {
  Widget toMarkdown({
    required BuildContext context,
    bool isStreaming = false,
    bool enableStreamingTextFade = true,
    MarkdownLinkTapCallback? onTapLink,
    List<ChatSourceReference>? sources,
    void Function(int sourceIndex)? onSourceTap,
    String? askConduitComposerTargetId,
    String? stateScopeId,
  }) {
    return StreamingMarkdownWidget(
      content: this,
      isStreaming: isStreaming,
      enableStreamingTextFade: enableStreamingTextFade,
      onTapLink: onTapLink,
      sources: sources,
      onSourceTap: onSourceTap,
      askConduitComposerTargetId: askConduitComposerTargetId,
      stateScopeId: stateScopeId,
    );
  }
}

class MarkdownWithLoading extends StatelessWidget {
  const MarkdownWithLoading({
    super.key,
    this.content,
    required this.isLoading,
    this.enableStreamingTextFade = true,
  });

  final String? content;
  final bool isLoading;
  final bool enableStreamingTextFade;

  @override
  Widget build(BuildContext context) {
    final value = content ?? '';
    if (isLoading && value.trim().isEmpty) {
      return const Center(child: AdaptiveProgressIndicator());
    }

    return StreamingMarkdownWidget(
      content: value,
      isStreaming: isLoading,
      enableStreamingTextFade: enableStreamingTextFade,
    );
  }
}

/// Lets the text under it be selected, as one. Not around text that still
/// changes: Flutter's selection fails on it.
class AnswerSelectionArea extends ConsumerStatefulWidget {
  const AnswerSelectionArea({
    required this.composerTargetId,
    required this.child,
    super.key,
  });

  /// As `StreamingMarkdownWidget.askConduitComposerTargetId`.
  final String? composerTargetId;
  final Widget child;

  @override
  ConsumerState<AnswerSelectionArea> createState() =>
      _AnswerSelectionAreaState();
}

class _AnswerSelectionAreaState extends ConsumerState<AnswerSelectionArea> {
  String? _selectedText;

  @override
  Widget build(BuildContext context) => HorizontalGestureExclusion(
    child: SelectionArea(
      magnifierConfiguration: nativeIosTextMagnifierConfiguration,
      contextMenuBuilder: (context, selectableRegionState) {
        return buildAskConduitSelectionAreaContextMenu(
          selectableRegionState: selectableRegionState,
          ref: ref,
          selectedText: _selectedText,
          composerTargetId: widget.composerTargetId,
        );
      },
      onSelectionChanged: (content) {
        _selectedText = content?.plainText;
      },
      child: PrioritizedHorizontalGesture(child: widget.child),
    ),
  );
}
