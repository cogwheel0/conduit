import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:conduit/features/chat/widgets/chat_timeline_viewport.dart';
import 'package:conduit/features/direct_connections/widgets/direct_mcp_app_view.dart'
    show directMcpAppBridgeMessageAllowed, directMcpAppWebViewSettings;
import 'package:conduit/features/hermes/services/hermes_dashboard_webview_policy.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/shared/theme/theme_extensions.dart';
import 'package:conduit/shared/widgets/held_web_view.dart';
import 'package:conduit/shared/widgets/horizontal_gesture_ownership.dart';
import 'package:conduit/shared/widgets/markdown/compiled_markdown_document.dart';
import 'package:conduit/shared/widgets/page_touches.dart';
import 'package:conduit/shared/widgets/themed_dialogs.dart';
import 'package:conduit_core/features/visualizations/visualization_arguments.dart';
import 'package:conduit_core/features/visualizations/visualization_call.dart';
import 'package:conduit_core/features/visualizations/visualization_frame.dart';
import 'package:conduit_core/features/visualizations/visualization_libraries.dart';
import 'package:conduit_core/features/visualizations/visualization_recorded.dart';
import 'package:conduit/shared/widgets/web_embed_rule_wait.dart';
import 'package:conduit/shared/widgets/web_embed_scope.dart';
import 'package:conduit_core/features/web_embed/web_embed_document.dart'
    show webEmbedShownHeight;
import 'package:conduit_core/providers/app_providers.dart'
    show activeConversationProvider;
import 'package:conduit_core/utils/debug_logger.dart';

/// How often a streaming preview is redrawn at most.
const Duration kVisualizationPreviewInterval = Duration(milliseconds: 100);

/// How long the frame may take to start before it is said not to.
const Duration _startTimeout = Duration(seconds: 10);

const double _defaultHeight = 160;
const double _maxHeight = 2400;

/// Heights measured for visualizations, by their place in a message, so one
/// that comes back on screen takes the room it had.
final LinkedHashMap<String, double> _measuredHeights =
    LinkedHashMap<String, double>();
const int _measuredHeightsKept = 256;

void _rememberHeight(String? key, double height) {
  if (key == null) return;
  _measuredHeights
    ..remove(key)
    ..[key] = height;
  while (_measuredHeights.length > _measuredHeightsKept) {
    _measuredHeights.remove(_measuredHeights.keys.first);
  }
}

/// Whether a visualization between [top] and [bottom] (global coordinates)
/// is on a screen [viewportHeight] tall, or within half a screen of it: its
/// web view exists only then.
@visibleForTesting
bool visualizationFrameNearViewport({
  required double top,
  required double bottom,
  required double viewportHeight,
}) {
  final margin = viewportHeight / 2;
  return bottom >= -margin && top <= viewportHeight + margin;
}

/// The visualizations, by their block's state id, whose request to send a
/// message the user declined. They ask no more while the app runs, whatever
/// page they start again in.
final _declinedVisualizationSendsProvider = Provider<Set<String>>(
  (ref) => <String>{},
);

/// The answer around a visualization: what it recorded for the
/// visualizations it may run, and how it sends the user's next message.
class VisualizationMessageScope extends InheritedWidget {
  VisualizationMessageScope({
    super.key,
    required this.output,
    required this.send,
    required super.child,
  });

  /// The shown answer's Open WebUI `output`.
  final List<Map<String, dynamic>>? output;

  /// Sends with nothing from the composer, and says whether the chat took
  /// it: null where none may be sent (a read-only chat, or while the answer
  /// is still being written).
  final Future<bool> Function(String text)? send;

  late final Map<String, RecordedVisualization> _recorded =
      recordedVisualizations(output);

  static Future<bool> Function(String text)? of(BuildContext context) =>
      context.getInheritedWidgetOfExactType<VisualizationMessageScope>()?.send;

  /// What the answer around [context] recorded in its `output` for the
  /// visualization call [id], when the block at [context] is the one that
  /// draws it ([VisualizationSlot]), and whether another row of the answer
  /// carries the id (`shared` in [RecordedVisualization.argumentsFor]).
  /// Only such a call runs, and only as recorded; outside an answer, none
  /// does.
  static ({RecordedVisualization record, bool shared})? recorded(
    BuildContext context,
    String id,
  ) {
    final slot = context
        .dependOnInheritedWidgetOfExactType<VisualizationSlot>();
    if (slot == null || slot.callId != id) return null;
    final record = context
        .dependOnInheritedWidgetOfExactType<VisualizationMessageScope>()
        ?._recorded[id];
    return record == null ? null : (record: record, shared: slot.shared);
  }

  @override
  bool updateShouldNotify(VisualizationMessageScope oldWidget) =>
      oldWidget.send != send || !identical(oldWidget.output, output);
}

/// Marks the part of an answer that holds the visualization call [callId]'s
/// block, when it is the first block in the answer with that id and the
/// arguments recorded for it ([RecordedVisualization.matches]): only that
/// one draws it. Any other with the id is a plain tool row.
class VisualizationSlot extends InheritedWidget {
  const VisualizationSlot({
    super.key,
    required this.callId,
    this.shared = false,
    required super.child,
  });

  /// Null for a part that does not draw its call.
  final String? callId;

  /// Another part of the answer carries [callId] too.
  final bool shared;

  /// The rows [around] is to fill for the markdown at [context], whose
  /// display parts are [parts], when it is an answer's own. Null outside an
  /// answer, and in markdown nested in a part of one, such as a reasoning
  /// body: that draws no call, so each is drawn once answer-wide.
  static VisualizationRows? rowsIn(
    BuildContext context,
    Iterable<CompiledMarkdownDocument> parts,
  ) =>
      context.getInheritedWidgetOfExactType<VisualizationMessageScope>() !=
              null &&
          context.getInheritedWidgetOfExactType<VisualizationSlot>() == null
      ? VisualizationRows._(parts)
      : null;

  /// [parts], an answer's markdown, marked so markdown nested in it draws
  /// no call ([rowsIn]).
  static Widget owning(VisualizationRows? rows, Widget parts) =>
      rows == null ? parts : VisualizationSlot(callId: null, child: parts);

  /// [child], drawing the answer's display part [document] at [context],
  /// marked when the part is a visualization's block; [rows] holds the call
  /// ids the parts before it draw.
  static Widget around(
    BuildContext context,
    CompiledMarkdownDocument document,
    VisualizationRows? rows,
    Widget child,
  ) {
    if (rows == null) return child;
    if (_callIn(document) case final call?) {
      final recorded = context
          .dependOnInheritedWidgetOfExactType<VisualizationMessageScope>()
          ?._recorded[call.callId];
      final draws =
          recorded != null &&
          recorded.matches(call.argumentsText) &&
          rows._drawn.add(call.callId);
      return VisualizationSlot(
        callId: draws ? call.callId : null,
        shared: (rows._count[call.callId] ?? 0) > 1,
        child: child,
      );
    }
    return child;
  }

  static CompiledMarkdownToolCallData? _callIn(
    CompiledMarkdownDocument document,
  ) => switch (document.blocks) {
    [CompiledMarkdownDetailsBlock(:final detailsData)]
        when detailsData.isVisualization =>
      detailsData.toolCallData,
    _ => null,
  };

  @override
  bool updateShouldNotify(VisualizationSlot oldWidget) =>
      oldWidget.callId != callId || oldWidget.shared != shared;
}

/// The display parts of an answer that may draw a visualization
/// ([VisualizationSlot.around]): how many carry each call id, and the ids
/// the parts built so far draw.
class VisualizationRows {
  VisualizationRows._(Iterable<CompiledMarkdownDocument> parts) {
    for (final part in parts) {
      if (VisualizationSlot._callIn(part) case final call?) {
        _count.update(call.callId, (count) => count + 1, ifAbsent: () => 1);
      }
    }
  }

  final _count = <String, int>{};
  final _drawn = <String>{};
}

/// Sends [text], which a visualization asked to send (`openwebui.sendMessage`),
/// as the user's next message, only once [confirm] says the user agreed, and
/// only into the chat that was open when it asked ([currentChat]) while it
/// may take one ([sender]). Whether the chat took it.
@visibleForTesting
Future<bool> sendVisualizationMessage({
  required String? text,
  required String? Function() currentChat,
  required Future<bool> Function(String text)? Function() sender,
  required Future<bool> Function(String text) confirm,
}) async {
  if (text == null) return false;
  final chat = currentChat();
  if (chat == null || sender() == null) return false;
  if (!await confirm(text)) return false;
  final send = sender();
  if (currentChat() != chat || send == null) return false;
  return send(text);
}

/// A chart, diagram or explainer the model drew with Open WebUI's
/// `render_visualization` tool, in its place in the answer, as the web
/// client's `VisualizationToolCall.svelte` draws it.
///
/// It runs in a web view only while it is on screen or about to be; off
/// screen it keeps the height it last had. The model's HTML runs in a
/// sandboxed frame with no loads, storage or navigation, given the
/// libraries the user's own server serves; the frame can only report its
/// height and errors and ask to send a message, which the user confirms.
class VisualizationToolCall extends ConsumerStatefulWidget {
  const VisualizationToolCall({
    super.key,
    required this.arguments,
    required this.result,
    required this.resultStatus,
    required this.status,
    required this.callDone,
    required this.toolRow,
    this.heightKey,
  });

  /// The call's arguments and result as written, the status of the item
  /// holding that result, and the call's status.
  final String arguments;
  final String result;
  final String resultStatus;
  final String? status;

  /// The call ended: a preview that was never accepted is incomplete.
  final bool callDone;

  /// The call's tool row, shown above it when the call waits on the user or
  /// ended without running, and in its place when it cannot be drawn.
  final WidgetBuilder toolRow;

  /// Its place in the message, under which its height is kept.
  final String? heightKey;

  @override
  ConsumerState<VisualizationToolCall> createState() =>
      _VisualizationToolCallState();
}

/// One web view's page: an origin of its own under `.invalid`, and the
/// names its bridge goes by.
final class _Page {
  _Page(this.serverRule)
    : url = Uri.parse(
        'https://visualization-${_randomHex(18)}.invalid/index.html',
      ),
      handlerName = 'conduit_visualization_${_randomHex(12)}',
      token = _randomHex(24),
      deliverName = '__conduitVisualization_${_randomHex(12)}';

  /// The policy of the server's admin it is under, empty for none.
  final String serverRule;
  final Uri url;
  final String handlerName;
  final String token;
  final String deliverName;

  String get origin => url.origin;
}

class _VisualizationToolCallState extends ConsumerState<VisualizationToolCall> {
  final VisualizationArgumentDecoder _decoder = VisualizationArgumentDecoder();
  late VisualizationCall _call = _read();
  late double _height =
      _measuredHeights[widget.heightKey ?? ''] ?? _defaultHeight;

  late final _touches = PageTouches(this);

  bool _near = false;
  bool _opening = false;
  VisualizationContext? _context;

  /// What the page was last given. It takes a change only once `ready`:
  /// one made after `init` is sent then, ahead of the first draw.
  VisualizationContext? _pageContext;

  /// Null while the server's rule isn't known: nothing is drawn then.
  String? _serverRule;

  _Page? _page;
  InAppWebViewController? _controller;
  String? _purifier;
  bool _documentLoaded = false;
  bool _frameLoaded = false;
  bool _connected = false;
  bool _ready = false;
  String? _submittedKey;
  Timer? _previewTimer;
  Timer? _startTimer;

  /// Bumped whenever the page goes, so late answers for it are dropped.
  int _generation = 0;
  bool _confirming = false;
  bool _declinedHere = false;

  bool _everInitialized = false;

  /// This page ran the accepted HTML. Its scripts may ask to send while they
  /// start, before it says so: that request waits for it.
  bool _pageInitialized = false;
  VisualizationSendMessage? _heldRequest;

  bool _didNotStart = false;
  bool _librariesUnavailable = false;
  bool _webViewTooOld = false;

  /// Libraries that could not load are tried again once the chart has left
  /// the screen and comes back.
  bool _retryLibraries = false;
  String? _runtimeError;

  VisualizationCall _read() => visualizationCallOf(
    toolId: kRenderVisualizationToolId,
    arguments: widget.arguments,
    result: widget.result,
    resultStatus: widget.resultStatus,
    status: widget.status,
    decoder: _decoder,
  )!;

  bool get _shows =>
      !kIsWeb &&
      !_librariesUnavailable &&
      !_webViewTooOld &&
      _call.state != VisualizationState.invalid &&
      _call.html.isNotEmpty;

  @override
  void initState() {
    super.initState();
    _watchViewport();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final next = _contextOf(context);
    if (next != _context) {
      _context = next;
      if (_ready) _sendContext(next);
    }
  }

  @override
  void didUpdateWidget(covariant VisualizationToolCall oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.arguments == widget.arguments &&
        oldWidget.result == widget.result &&
        oldWidget.resultStatus == widget.resultStatus &&
        oldWidget.status == widget.status) {
      return;
    }
    final previousHtml = _call.html;
    _call = _read();
    if (_call.html != previousHtml) _runtimeError = null;
    final submitted = _submittedKey;
    if (submitted != null && submitted != _finalKey(_call)) {
      // Accepted content that changed runs in a frame of its own.
      _closePage(rebuild: false);
    } else {
      _push();
    }
  }

  @override
  void dispose() {
    _previewTimer?.cancel();
    _startTimer?.cancel();
    _generation++;
    // The bridge's handler checks its page against this one, so a message
    // the web view sends while it is torn down reaches no disposed state.
    _page = null;
    _controller = null;
    super.dispose();
  }

  VisualizationContext _contextOf(BuildContext context) {
    final theme = context.conduitTheme;
    return VisualizationContext(
      dark: theme.isDark,
      language: Localizations.maybeLocaleOf(context)?.toLanguageTag() ?? 'en',
      rightToLeft: Directionality.of(context) == TextDirection.rtl,
      reducedMotion: MediaQuery.disableAnimationsOf(context),
      textScale: MediaQuery.textScalerOf(context).scale(1),
      colors: VisualizationColors(
        background: theme.surfaceBackground.toARGB32(),
        surface: theme.surfaceContainer.toARGB32(),
        text: theme.textPrimary.toARGB32(),
        muted: theme.textSecondary.toARGB32(),
        border: theme.cardBorder.toARGB32(),
        accent: theme.accentText.toARGB32(),
      ),
    );
  }

  // -- On screen or not --

  /// Checks where it is after every frame while it is mounted, which asks
  /// for no frame of its own: a scroll moves it, and so does content around
  /// it growing or shrinking with no scroll at all, such as a chart above
  /// that measured itself or a section opening. No scroll notification
  /// reaches a scrollable's content when only its extent changes.
  void _watchViewport() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _checkViewport();
      _watchViewport();
    });
  }

  void _checkViewport() {
    final box = context.findRenderObject();
    if (box is! RenderBox || !box.hasSize || !box.attached) return;
    final top = box.localToGlobal(Offset.zero).dy;
    _near =
        TickerMode.valuesOf(context).enabled &&
        visualizationFrameNearViewport(
          top: top,
          bottom: top + box.size.height,
          viewportHeight: MediaQuery.sizeOf(context).height,
        );
    if (!_near) {
      if (_librariesUnavailable) _retryLibraries = true;
      if (_page != null && !_confirming) _closePage();
    } else if (_page == null && !_opening) {
      if (_shows) {
        unawaited(_openPage());
      } else if (_librariesUnavailable && _retryLibraries) {
        unawaited(_reloadLibraries());
      }
    }
  }

  /// Keeps the tool row and the error until the libraries load.
  Future<void> _reloadLibraries() async {
    _retryLibraries = false;
    _opening = true;
    final libraries = ref.read(visualizationLibrariesProvider);
    try {
      _purifier ??= await libraries.load(VisualizationLibrary.purifier);
      if (_call.chartjs) await libraries.load(VisualizationLibrary.chartjs);
    } on VisualizationLibraryUnavailable {
      return;
    } finally {
      _opening = false;
    }
    if (mounted) setState(() => _librariesUnavailable = false);
  }

  Future<void> _openPage() async {
    final rule = _serverRule;
    if (rule == null) return;
    _opening = true;
    final generation = _generation;
    if (!await HermesDashboardWebViewPolicy.documentStartScriptsSupported()) {
      _opening = false;
      if (mounted) setState(() => _webViewTooOld = true);
      return;
    }
    if (!mounted) return;
    try {
      _purifier ??= await ref
          .read(visualizationLibrariesProvider)
          .load(VisualizationLibrary.purifier);
    } on VisualizationLibraryUnavailable catch (error) {
      _opening = false;
      _unavailable(error);
      return;
    }
    _opening = false;
    if (!mounted) return;
    if (generation != _generation) {
      // Closed meanwhile. Whether it opens again is looked at after a frame.
      WidgetsBinding.instance.scheduleFrame();
      return;
    }
    if (!_near || !_shows) return;
    final page = _Page(rule);
    setState(() {
      _page = page;
      _controller = null;
      _documentLoaded = false;
      _frameLoaded = false;
      _connected = false;
      _ready = false;
      _pageInitialized = false;
      _heldRequest = null;
      _submittedKey = null;
      _didNotStart = false;
      _runtimeError = null;
    });
  }

  void _startClock(_Page page) {
    if (page != _page) return;
    _startTimer?.cancel();
    _startTimer = Timer(_startTimeout, () {
      if (mounted && _page == page && !_ready) {
        setState(() => _didNotStart = true);
      }
    });
  }

  void _closePage({bool rebuild = true}) {
    _generation++;
    _previewTimer?.cancel();
    _previewTimer = null;
    _startTimer?.cancel();
    void reset() {
      _page = null;
      _controller = null;
      _connected = false;
      _ready = false;
      _pageInitialized = false;
      _heldRequest = null;
      _submittedKey = null;
    }

    rebuild ? setState(reset) : reset();
  }

  void _unavailable(VisualizationLibraryUnavailable error) {
    DebugLogger.warning(
      'libraries-unavailable',
      scope: 'chat/visualization',
      data: {'library': error.library.name},
    );
    if (!mounted) return;
    _closePage(rebuild: false);
    setState(() => _librariesUnavailable = true);
  }

  // -- The page --

  void _onWebViewCreated(InAppWebViewController controller, _Page page) {
    if (page != _page) return;
    _controller = controller;
    _touches.listen(controller);
    controller.addJavaScriptHandler(
      handlerName: page.handlerName,
      // Typed: the plugin hands a handler that takes any argument only the
      // bare arguments, without the origin the bridge checks.
      callback: (JavaScriptHandlerFunctionData data) {
        if (page != _page ||
            !directMcpAppBridgeMessageAllowed(
              data,
              expectedOrigin: page.origin,
              expectedToken: page.token,
            )) {
          return false;
        }
        final message = VisualizationFrameMessage.parse(data.args[1] as String);
        if (message == null) return false;
        _receive(message);
        return true;
      },
    );
  }

  void _receive(VisualizationFrameMessage message) {
    switch (message) {
      case VisualizationConnected():
        final purifier = _purifier;
        final context = _context;
        if (_connected || purifier == null || context == null) return;
        _connected = true;
        _pageContext = context;
        _deliver(
          VisualizationHostMessage.init(
            purifierSource: purifier,
            context: context,
          ),
        );
      case VisualizationReady():
        _startTimer?.cancel();
        _ready = true;
        if (_didNotStart) setState(() => _didNotStart = false);
        if (_context case final context? when context != _pageContext) {
          _sendContext(context);
        }
        _push();
      case VisualizationInitialized():
        _pageInitialized = true;
        if (!_everInitialized) setState(() => _everInitialized = true);
        if (_heldRequest case final held?) {
          _heldRequest = null;
          unawaited(_requestSend(held));
        }
      case VisualizationHeight(:final value):
        _resize(value);
      case VisualizationError(:final message):
        setState(() => _runtimeError = message);
      case VisualizationSendMessage() when !_pageInitialized:
        // The frame asks one request at a time.
        _heldRequest ??= message;
      case VisualizationSendMessage():
        unawaited(_requestSend(message));
    }
  }

  void _sendContext(VisualizationContext context) {
    _pageContext = context;
    _deliver(VisualizationHostMessage.context(context));
  }

  String _finalKey(VisualizationCall call) => '${call.chartjs}:${call.html}';

  /// Sends the frame what it should show now: the accepted HTML once, or the
  /// latest preview at most every [kVisualizationPreviewInterval].
  void _push() {
    if (!_ready) return;
    if (_call.state == VisualizationState.accepted) {
      _previewTimer?.cancel();
      _previewTimer = null;
      unawaited(_finalize(_call));
      return;
    }
    if (_submittedKey != null) return;
    _previewTimer ??= Timer(kVisualizationPreviewInterval, () {
      _previewTimer = null;
      if (_ready &&
          _submittedKey == null &&
          _call.state == VisualizationState.streaming) {
        _deliver(VisualizationHostMessage.preview(_call.html));
      }
    });
  }

  Future<void> _finalize(VisualizationCall call) async {
    final key = _finalKey(call);
    if (_submittedKey == key) return;
    _submittedKey = key;
    final generation = _generation;
    String? chart;
    if (call.chartjs) {
      try {
        chart = await ref
            .read(visualizationLibrariesProvider)
            .load(VisualizationLibrary.chartjs);
      } on VisualizationLibraryUnavailable catch (error) {
        if (mounted && generation == _generation) _unavailable(error);
        return;
      }
    }
    if (!mounted || generation != _generation || _submittedKey != key) return;
    _deliver(
      VisualizationHostMessage.finalize(html: call.html, chartSource: chart),
    );
  }

  void _deliver(String message) {
    final controller = _controller;
    final page = _page;
    if (controller == null || page == null) return;
    unawaited(
      controller
          .evaluateJavascript(
            source: '${page.deliverName}(${jsonEncode(message)});',
          )
          .catchError((Object _) => null),
    );
  }

  void _resize(double value) {
    final next = webEmbedShownHeight(
      value,
      min: 1,
      max: _maxHeight,
    ).ceilToDouble();
    if ((next - _height).abs() <= 1) return;
    ChatTimelineViewport.preserveMcpAppScrollPosition(context, next - _height);
    setState(() => _height = next);
    _rememberHeight(widget.heightKey, next);
  }

  Future<void> _requestSend(VisualizationSendMessage request) async {
    final generation = _generation;
    var sent = false;
    final declined = ref.read(_declinedVisualizationSendsProvider);
    final key = widget.heightKey;
    if (!_confirming &&
        !_declinedHere &&
        !(key != null && declined.contains(key))) {
      _confirming = true;
      final container = ProviderScope.containerOf(context, listen: false);
      final l10n = AppLocalizations.of(context)!;
      try {
        sent = await sendVisualizationMessage(
          text: request.text,
          currentChat: () => mounted && generation == _generation
              ? container.read(activeConversationProvider)?.id
              : null,
          sender: () => mounted ? VisualizationMessageScope.of(context) : null,
          confirm: (text) async {
            final agreed =
                mounted &&
                await ThemedDialogs.confirm(
                  context,
                  title: l10n.visualizationSendMessageTitle,
                  message: text,
                  confirmText: l10n.send,
                );
            // Once declined, the chart asks no more this session, so
            // repeated prompts cannot wear the user down.
            if (!agreed) {
              _declinedHere = true;
              if (key != null) declined.add(key);
            }
            return agreed;
          },
        );
      } finally {
        _confirming = false;
      }
    }
    if (generation == _generation) {
      _deliver(
        VisualizationHostMessage.sendResult(
          requestId: request.requestId,
          sent: sent,
        ),
      );
    }
  }

  // -- Drawing --

  ({String text, bool isError})? _statusLine(AppLocalizations l10n) {
    if (_webViewTooOld) return (text: l10n.webViewTooOldForPage, isError: true);
    if (_librariesUnavailable) {
      return (text: l10n.visualizationLibrariesUnavailable, isError: true);
    }
    // An accepted call whose HTML repairs to nothing never opens a page.
    if (_call.state == VisualizationState.invalid ||
        (_call.state == VisualizationState.accepted && _call.html.isEmpty)) {
      return (text: l10n.visualizationInvalidArguments, isError: true);
    }
    if (_runtimeError case final error?) return (text: error, isError: true);
    if (_serverRule == null) {
      return (text: l10n.weCouldntReachServer, isError: true);
    }
    if (_didNotStart) {
      return (text: l10n.visualizationCouldNotStart, isError: true);
    }
    if (_call.state == VisualizationState.accepted) {
      return _everInitialized
          ? null
          : (text: l10n.visualizationPreparing, isError: false);
    }
    return (
      text: widget.callDone
          ? l10n.visualizationIncomplete
          : l10n.visualizationDrawingPreview,
      isError: false,
    );
  }

  @override
  Widget build(BuildContext context) {
    if (kIsWeb) return widget.toolRow(context);
    final rule = WebEmbedServerScope.ruleOf(context, ref);
    if (rule != _serverRule) {
      _serverRule = rule;
      // Under another rule it starts again, while it is near the screen: also one
      // that is still being opened.
      _closePage(rebuild: false);
    }
    final l10n = AppLocalizations.of(context)!;
    final theme = context.conduitTheme;
    final title = _call.title.trim().isEmpty
        ? l10n.visualizationFallbackTitle
        : _call.title.trim();
    final status = _statusLine(l10n);
    final page = _page;
    return Semantics(
      container: true,
      explicitChildNodes: true,
      label: title,
      child: Padding(
        padding: const EdgeInsets.only(bottom: Spacing.xs),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            ExcludeSemantics(
              child: Text(
                title,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: AppTypography.labelSmallStyle.copyWith(
                  color: theme.textSecondary,
                ),
              ),
            ),
            if (_call.showsToolRow ||
                _didNotStart ||
                _serverRule == null ||
                _librariesUnavailable ||
                _webViewTooOld ||
                _call.state == VisualizationState.invalid ||
                (widget.callDone &&
                    _call.state != VisualizationState.accepted) ||
                (_call.state == VisualizationState.accepted &&
                    _call.html.isEmpty))
              widget.toolRow(context),
            if (_shows)
              Padding(
                padding: const EdgeInsets.only(top: Spacing.xs),
                child: SizedBox(
                  key: const ValueKey<String>('visualization-frame'),
                  height: _height,
                  child: page == null
                      ? const SizedBox.expand()
                      : HeldWebViewTurn(
                          key: ValueKey<String>(page.origin),
                          onTurn: () => _startClock(page),
                          builder: (_, loading) =>
                              _webView(page, title, loading),
                        ),
                ),
              ),
            if (status != null)
              Padding(
                padding: const EdgeInsets.only(top: Spacing.xs),
                child: switch (Text(
                  status.text,
                  style: AppTypography.bodySmallStyle.copyWith(
                    color: status.isError ? theme.error : theme.textSecondary,
                  ),
                )) {
                  final line when _serverRule == null => WaitsForServerRule(
                    child: line,
                  ),
                  final line => line,
                },
              ),
          ],
        ),
      ),
    );
  }

  Widget _webView(_Page page, String title, VoidCallback loading) {
    final origin = page.origin;
    return HorizontalGestureExclusion(
      excludePrioritizedGestures: true,
      child: InAppWebView(
        gestureRecognizers: _touches.recognizers,
        initialData: InAppWebViewInitialData(
          data: visualizationHostPage(
            title: title,
            serverRule: page.serverRule,
            bridge: nativeBridgeScript(
              handlerName: page.handlerName,
              token: page.token,
            ),
            deliverName: page.deliverName,
          ),
          baseUrl: WebUri(page.url.toString()),
        ),
        initialUserScripts: UnmodifiableListView([
          heldNetworkScript(),
          PageTouches.script,
        ]),
        initialSettings: directMcpAppWebViewSettings(origin)
          ..transparentBackground = true,
        onWebViewCreated: (controller) => _onWebViewCreated(controller, page),
        // Android loads the page without asking shouldOverrideUrlLoading, so
        // its start is what marks it loaded there.
        onLoadStart: (_, url) {
          if (page == _page && url?.uriValue == page.url) {
            _documentLoaded = true;
            loading();
          }
        },
        shouldOverrideUrlLoading: (_, action) async {
          final url = action.request.url?.uriValue;
          if (action.isForMainFrame == true) {
            if (page == _page && url == page.url && !_documentLoaded) {
              _documentLoaded = true;
              return NavigationActionPolicy.ALLOW;
            }
            return NavigationActionPolicy.CANCEL;
          }
          // The sandboxed frame's own srcdoc document, once. It may go nowhere
          // after that, not to an empty page either.
          if (page == _page && '$url' == 'about:srcdoc' && !_frameLoaded) {
            _frameLoaded = true;
            return NavigationActionPolicy.ALLOW;
          }
          return NavigationActionPolicy.CANCEL;
        },
        shouldInterceptRequest: (_, request) async {
          final url = request.url.uriValue;
          if (url == page.url ||
              const {'about', 'data', 'blob'}.contains(url.scheme)) {
            return null;
          }
          return WebResourceResponse(
            statusCode: 403,
            reasonPhrase: 'Blocked',
            headers: const {},
            contentType: 'text/plain',
            contentEncoding: 'utf-8',
            data: Uint8List(0),
          );
        },
        shouldInterceptAjaxRequest: (_, request) async {
          request.action = AjaxRequestAction.ABORT;
          return request;
        },
        shouldInterceptFetchRequest: (_, request) async {
          request.action = FetchRequestAction.ABORT;
          return request;
        },
        onCreateWindow: (_, _) async => false,
        onPermissionRequest: (_, _) async =>
            PermissionResponse(action: PermissionResponseAction.DENY),
        onShowFileChooser: (_, _) async =>
            ShowFileChooserResponse(handledByClient: true, filePaths: null),
        onDownloadStarting: (_, _) async => DownloadStartResponse(
          action: DownloadStartResponseAction.CANCEL,
          handled: true,
        ),
      ),
    );
  }
}

String _randomHex(int bytes) {
  final random = Random.secure();
  return [
    for (var i = 0; i < bytes; i++)
      random.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ].join();
}
