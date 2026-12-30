import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/platform/tailscale_webview_proxy.dart';
import 'package:conduit_core/features/web_embed/web_embed_document.dart';
import 'package:conduit_core/features/web_embed/web_embed_media.dart';
import 'package:conduit_core/features/web_embed/web_embed_media_account.dart';
import 'package:conduit_core/features/web_embed/web_embed_policy.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';

import '../../features/direct_connections/widgets/direct_mcp_app_view.dart'
    show directMcpAppBridgeMessageAllowed;
import '../theme/theme_extensions.dart';
import '../utils/external_link_launcher.dart';
import 'deferred_embedded_preview.dart';
import 'held_web_view.dart';
import 'horizontal_gesture_ownership.dart';
import 'page_touches.dart';
import 'web_embed_media_player.dart';
import 'web_embed_rule_wait.dart';
import 'web_embed_scope.dart';
import 'webview_content_height.dart';

part 'web_content_embed_cards.dart';
part 'web_content_embed_opening.dart';

const _embedDefaultHeight = kWebEmbedDefaultHeight;
const _embedFallbackHeight = kWebEmbedFallbackHeight;

class WebContentEmbed extends StatefulWidget {
  const WebContentEmbed({
    super.key,
    required this.source,
    this.argsText = '',
    this.deferUntilExpanded = true,
    this.initiallyExpanded = false,
    this.showChrome = true,
    this.fillAvailableHeight = false,
    this.previewTitle,
    this.previewDescription,
    this.opensItself = false,
    this.onResize,
    this.placeId,
    @visibleForTesting this.debugTreatAsSupported,
    @visibleForTesting this.debugSeedControllerForTesting = false,
    @visibleForTesting this.debugOnControllerReset,
  });

  final String source;
  final String argsText;
  final bool deferUntilExpanded;
  final bool initiallyExpanded;
  final bool showChrome;
  final bool fillAvailableHeight;
  final String? previewTitle;
  final String? previewDescription;

  /// Whether HTML is drawn without anybody having opened it, as a page that
  /// loads nothing. A web address, and a page that needs more, wait for a tap.
  final bool opensItself;

  /// Told by a page that opened itself how much higher it gets, before it does.
  final void Function(BuildContext context, double by)? onResize;

  /// Where such a page stands, to give it the room it had when it comes back.
  final String? placeId;
  @visibleForTesting
  final bool? debugTreatAsSupported;
  @visibleForTesting
  final bool debugSeedControllerForTesting;
  @visibleForTesting
  final VoidCallback? debugOnControllerReset;

  @visibleForTesting
  static String debugWrapHtmlDocument(
    String source, {
    String argsText = '',
    bool fillAvailableHeight = false,
  }) {
    return _WebContentFrameState._wrapHtmlDocument(
      source,
      argsText: argsText,
      fillAvailableHeight: fillAvailableHeight,
    );
  }

  @visibleForTesting
  static String debugWrapRemoteDocument(
    String source, {
    bool fillAvailableHeight = false,
  }) => _WebContentFrameState._wrapRemoteDocument(
    Uri.parse(source),
    fillAvailableHeight: fillAvailableHeight,
  );

  @visibleForTesting
  static String debugFrameBootstrapScript(String argsText) =>
      _WebContentFrameState._frameBootstrapScript(argsText);

  @visibleForTesting
  static String debugAllFrameBootstrapScript() =>
      _WebContentFrameState._allFrameBootstrapScript;

  @visibleForTesting
  static String debugInlineArgumentsScript(String argsText) =>
      _WebContentFrameState._inlineArgumentsScript(argsText);

  @visibleForTesting
  static Future<bool> debugOpenExternalLink(
    String rawUrl, {
    required Future<bool> Function(String url) launcher,
  }) => _WebContentFrameState._openAllowedExternalLink(
    rawUrl,
    launcher: launcher,
  );

  @visibleForTesting
  static bool debugShouldOpenNavigationExternally({
    required String targetUrl,
    String? currentUrl,
    required bool userActivated,
  }) => _WebContentFrameState._shouldOpenNavigationExternally(
    targetUrl: targetUrl,
    currentUrl: currentUrl,
    userActivated: userActivated,
  );

  @visibleForTesting
  static bool debugShouldAllowAutomaticNavigation(String targetUrl) =>
      _WebContentFrameState._shouldAllowAutomaticNavigation(targetUrl);

  @visibleForTesting
  static bool debugShouldHandleCreateWindow({
    required bool requestIsCurrent,
    required String? targetUrl,
  }) => _WebContentFrameState._shouldHandleCreateWindow(
    requestIsCurrent: requestIsCurrent,
    targetUrl: targetUrl,
  );

  @visibleForTesting
  static bool debugShouldResolvePopupUrl({
    required bool requestIsCurrent,
    required String? targetUrl,
    required bool android,
  }) => _WebContentFrameState._shouldResolvePopupUrl(
    requestIsCurrent: requestIsCurrent,
    targetUrl: targetUrl,
    android: android,
  );

  @visibleForTesting
  static bool debugHasUserActivationEvidence({
    required bool? hasGesture,
  }) => _WebContentFrameState._hasUserActivationEvidence(
    hasGesture: hasGesture,
  );

  @visibleForTesting
  static bool debugShouldAllowInlineFragmentNavigation(String targetUrl) =>
      _WebContentFrameState._shouldAllowInlineFragmentNavigation(targetUrl);

  @visibleForTesting
  static bool debugShouldSurfaceLoadFailure({
    required bool isForMainFrame,
    required Iterable<String> remoteEmbedUrls,
    required String requestUrl,
  }) => _WebContentFrameState._shouldSurfaceLoadFailure(
    isForMainFrame: isForMainFrame,
    remoteEmbedUrls: remoteEmbedUrls,
    requestUrl: requestUrl,
  );

  @override
  State<WebContentEmbed> createState() => _WebContentEmbedState();
}

/// Under a [WebEmbedServerScope] that allows it, takes the audio and
/// video an inline page names on the active account's server out of it
/// ([extractWebEmbedServerMedia]) and plays them in the app's own players
/// beside the page, which shows in a [WebContentFrame] unless nothing else is
/// left in it. It follows the active account: another server reads the page
/// again, and another account starts the players over.
class _WebContentEmbedState extends State<WebContentEmbed> {
  WebEmbedServerMedia? _media;
  String? _mediaSource;
  Uri? _mediaServer;

  WebEmbedServerMedia _serverMedia(WebEmbedMediaAccount? account) {
    final server = account == null ? null : Uri.tryParse(account.server.url);
    final cached = _media;
    if (cached != null &&
        _mediaSource == widget.source &&
        _mediaServer == server) {
      return cached;
    }
    _mediaSource = widget.source;
    _mediaServer = server;
    return _media = extractWebEmbedServerMedia(widget.source, server: server);
  }

  Widget _frame(String source, String? rule) =>
      widget.opensItself && !isRemoteWebEmbedSource(source)
      ? _SelfOpeningPage(
          source: source,
          serverRule: rule,
          argsText: widget.argsText,
          placeId: widget.placeId,
          onResize: widget.onResize,
          debugTreatAsSupported: widget.debugTreatAsSupported,
          asked: ({required open}) => _askedFrame(source, rule, open: open),
        )
      : _askedFrame(source, rule);

  /// The page as somebody opens it, with all it asks for. [open], they have.
  Widget _askedFrame(String source, String? rule, {bool open = false}) =>
      WebContentFrame(
        source: source,
        serverRule: rule,
        argsText: widget.argsText,
        deferUntilExpanded: widget.deferUntilExpanded,
        initiallyExpanded: open || widget.initiallyExpanded,
        showChrome: widget.showChrome,
        fillAvailableHeight: widget.fillAvailableHeight,
        previewTitle: widget.previewTitle,
        previewDescription: widget.previewDescription,
        debugTreatAsSupported: widget.debugTreatAsSupported,
        debugSeedControllerForTesting: widget.debugSeedControllerForTesting,
        debugOnControllerReset: widget.debugOnControllerReset,
      );

  @override
  Widget build(BuildContext context) {
    final scope = WebEmbedServerScope.of(context);
    if (scope == null || isRemoteWebEmbedSource(widget.source)) {
      return _frame(widget.source, '');
    }
    return Consumer(
      builder: (context, ref, _) {
        final rule = WebEmbedServerScope.ruleOf(context, ref);
        if (!scope.playsMedia) return _frame(widget.source, rule);
        final account = ref.watch(webEmbedMediaAccountProvider);
        return _withPlayers(_serverMedia(account), account, rule);
      },
    );
  }

  Widget _withPlayers(
    WebEmbedServerMedia media,
    WebEmbedMediaAccount? account,
    String? rule,
  ) {
    final frame = _frame(media.html, rule);
    if (media.items.isEmpty) return frame;

    final players = Padding(
      padding: widget.showChrome
          ? EdgeInsets.only(top: media.mediaOnly ? 0 : Spacing.sm)
          : const EdgeInsets.all(Spacing.sm),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final (index, item) in media.items.indexed) ...[
            if (index > 0) const SizedBox(height: Spacing.sm),
            // The account is part of each player's identity: another account
            // on the same server must never reuse one that fetched or cached
            // the media as this one.
            WebEmbedMediaPlayer(
              key: ValueKey((index, item, account)),
              item: item,
            ),
          ],
        ],
      ),
    );
    Widget stacked() => media.mediaOnly
        ? players
        : Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [frame, players],
          );

    if (!widget.fillAvailableHeight) return stacked();
    return LayoutBuilder(
      builder: (context, constraints) {
        if (!constraints.hasBoundedHeight) return stacked();
        if (media.mediaOnly) return SingleChildScrollView(child: players);
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Expanded(child: frame),
            ConstrainedBox(
              constraints: BoxConstraints(
                maxHeight: constraints.maxHeight * 0.4,
              ),
              child: SingleChildScrollView(child: players),
            ),
          ],
        );
      },
    );
  }
}

/// A way from a held page to the app: the page posts to [bridge], a JavaScript
/// expression, and is handed each answer by its global function [deliverName].
class WebContentChannel {
  WebContentChannel(this.receive);

  /// What to hand to the page for one message of it, in order.
  final Future<List<String>> Function(String message) receive;

  final String _handlerName = 'conduit_page_${_random()}';
  final String _token = _random();
  final String deliverName = 'conduitDeliver_${_random()}';

  String get bridge =>
      nativeBridgeScript(handlerName: _handlerName, token: _token);

  static String _random() {
    final random = Random.secure();
    return [
      for (var i = 0; i < 16; i++)
        random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ].join();
  }

  void listen(InAppWebViewController controller, String origin) {
    controller.addJavaScriptHandler(
      handlerName: _handlerName,
      // Typed: the plugin hands a handler that takes any argument only the bare
      // arguments, without the origin checked here.
      callback: (JavaScriptHandlerFunctionData data) async {
        if (!directMcpAppBridgeMessageAllowed(
          data,
          expectedOrigin: origin,
          expectedToken: _token,
        )) {
          return false;
        }
        final messages = await receive(data.args[1] as String);
        if (messages.isEmpty) return true;
        // In one script: another answer's messages must not come between.
        await controller.evaluateJavascript(
          source: [
            for (final message in messages)
              '$deliverName(${jsonEncode(message)});',
          ].join('\n'),
        );
        return true;
      },
    );
  }
}

/// The web view [WebContentEmbed] shows a page in, exactly as given.
class WebContentFrame extends StatefulWidget {
  const WebContentFrame({
    super.key,
    required this.source,
    this.serverRule = '',
    this.argsText = '',
    this.deferUntilExpanded = true,
    this.initiallyExpanded = false,
    this.showChrome = true,
    this.fillAvailableHeight = false,
    this.previewTitle,
    this.previewDescription,
    this.debugTreatAsSupported,
    this.debugSeedControllerForTesting = false,
    this.debugOnControllerReset,
  }) : offline = false,
       hosts = const [],
       anySite = false,
       address = null,
       onLink = null,
       channel = null,
       initialHeight = null,
       onHeight = null,
       onStopped = null,
       onFailure = null;

  /// An untrusted file's page, filling the space it is given and loading
  /// nothing from the network. Android's web view before version 152 may still
  /// look up or connect to a host ahead of a load ([heldPageAnswer]). [document]
  /// is the whole page, made by the core's `htmlFilePage`, never a file's text.
  const WebContentFrame.offline({
    super.key,
    required String document,
    this.debugTreatAsSupported,
  }) : source = document,
       offline = true,
       argsText = '',
       serverRule = '',
       deferUntilExpanded = false,
       initiallyExpanded = true,
       showChrome = false,
       fillAvailableHeight = true,
       previewTitle = null,
       previewDescription = null,
       debugSeedControllerForTesting = false,
       debugOnControllerReset = null,
       hosts = const [],
       anySite = false,
       address = null,
       onLink = null,
       channel = null,
       initialHeight = null,
       onHeight = null,
       onStopped = null,
       onFailure = null;

  /// As [WebContentFrame.offline], as high as the page is, for one that is drawn
  /// among other things.
  const WebContentFrame.drawn({
    super.key,
    required String document,
    this.showChrome = false,
    this.initialHeight,
    this.onHeight,
    this.onStopped,
    this.onFailure,
    this.debugTreatAsSupported,
  }) : source = document,
       offline = true,
       argsText = '',
       serverRule = '',
       deferUntilExpanded = false,
       initiallyExpanded = true,
       fillAvailableHeight = false,
       previewTitle = null,
       previewDescription = null,
       debugSeedControllerForTesting = false,
       debugOnControllerReset = null,
       hosts = const [],
       anySite = false,
       address = null,
       onLink = null,
       channel = null;

  /// As [WebContentFrame.offline], for a page that loads from [hosts] and
  /// nowhere else, or from any site with [anySite], given at [address].
  ///
  /// It gets no cookies and no storage. On iOS its store is its own and goes with
  /// it. Android has one for the whole app, whose file cache may keep what other
  /// sites sent. The web view opens no link: a tapped one goes to [onLink].
  const WebContentFrame.held({
    super.key,
    required String document,
    required String this.address,
    required this.hosts,
    required this.anySite,
    required void Function(Uri link) this.onLink,
    this.channel,
    this.debugTreatAsSupported,
  }) : source = document,
       offline = true,
       argsText = '',
       serverRule = '',
       deferUntilExpanded = false,
       initiallyExpanded = true,
       showChrome = false,
       fillAvailableHeight = true,
       previewTitle = null,
       previewDescription = null,
       debugSeedControllerForTesting = false,
       debugOnControllerReset = null,
       initialHeight = null,
       onHeight = null,
       onStopped = null,
       onFailure = null;

  final String source;

  /// The policy of the server's admin the page is under
  /// (`webEmbedServerRuleProvider`), empty for none. Null while it isn't known:
  /// the page is not shown.
  final String? serverRule;

  /// Whether the page is held to [hosts], none for a file's, unless [anySite].
  final bool offline;
  final List<String> hosts;
  final bool anySite;
  final String? address;
  final void Function(Uri link)? onLink;

  /// How the page itself, never a frame in it, reaches the app.
  final WebContentChannel? channel;
  final String argsText;
  final bool deferUntilExpanded;
  final bool initiallyExpanded;
  final bool showChrome;
  final bool fillAvailableHeight;
  final String? previewTitle;
  final String? previewDescription;

  /// How high it is until its page is measured.
  final double? initialHeight;

  /// Told a new height of the page, and by how much, before it takes it.
  final void Function(BuildContext context, double height, double by)? onHeight;

  /// Told that a load of the page was stopped, and whether it was one of its
  /// start ([kWebEmbedStoppedHandler]).
  final void Function(bool atStart)? onStopped;

  /// Told in place of saying it here that the page can't be shown.
  final VoidCallback? onFailure;
  final bool? debugTreatAsSupported;
  final bool debugSeedControllerForTesting;
  final VoidCallback? debugOnControllerReset;

  @override
  State<WebContentFrame> createState() => _WebContentFrameState();
}

class _WebContentFrameState extends State<WebContentFrame> with OpensLater {
  late final _touches = PageTouches(
    this,
    fills: () => widget.fillAvailableHeight,
  );
  final _taps = PageTaps();

  InAppWebViewController? _controller;
  final Set<HeadlessInAppWebView> _popupWebViews = {};
  final Set<String> _remoteFrameDocumentUrls = {};
  late double _height = _startHeight;
  bool _isLoading = true;
  bool _loadScheduled = false;
  bool _retryLoadScheduled = false;
  _EmbedLoadFailure? _loadError;
  int _loadRequestId = 0;
  Timer? _startTimer;
  late bool _isExpanded;
  bool _debugHasSeededController = false;
  bool _shouldRenderWebView = false;

  bool get _isRunningInTestEnvironment {
    return WidgetsBinding.instance.runtimeType.toString().contains(
      'TestWidgetsFlutterBinding',
    );
  }

  bool get _isSupported {
    if (widget.debugTreatAsSupported != null) {
      return widget.debugTreatAsSupported!;
    }
    if (kIsWeb) {
      return false;
    }
    if (_isRunningInTestEnvironment) {
      return false;
    }

    return switch (defaultTargetPlatform) {
      TargetPlatform.android ||
      TargetPlatform.iOS ||
      TargetPlatform.macOS => true,
      _ => false,
    };
  }

  double get _startHeight => widget.initialHeight ?? _embedDefaultHeight;

  /// Whether an offline page may reach a server all the same.
  bool get _hasHosts => widget.hosts.isNotEmpty;

  String get _address => widget.address ?? webEmbedBaseUrl(widget.source);

  /// Whether WebKit's content rules keep an offline page from the network.
  /// `blockNetworkLoads` is Android's, and the page's policy does not stop
  /// WebKit from connecting to a host for `<link rel="preconnect">`.
  bool get _rulesHoldTheNetwork =>
      widget.offline && !widget.anySite && webViewTakesHostRules;

  /// Whether the page is the app's answer to its own address
  /// ([heldPageAnswer]), rather than text given to the web view.
  bool get _isAnswered =>
      widget.offline &&
      widget.address == null &&
      defaultTargetPlatform == TargetPlatform.android;

  bool get _isRemoteUrl => isRemoteWebEmbedSource(widget.source);

  Uri? get _resolvedRemoteUri => resolveRemoteWebEmbedUri(widget.source);

  bool get _hasController =>
      _controller != null || _debugHasSeededController || _shouldRenderWebView;

  String get _unsupportedMessage {
    if (_isRunningInTestEnvironment) {
      return 'Embedded content preview is unavailable in widget tests.';
    }
    return 'Embedded content is available on supported mobile and macOS builds.';
  }

  @override
  void initState() {
    super.initState();
    _resetRemoteFrameDocumentUrls();
    _isExpanded = widget.initiallyExpanded || !widget.deferUntilExpanded;
    if (widget.debugSeedControllerForTesting) {
      _debugHasSeededController = true;
      _isLoading = false;
    }
  }

  /// Whether the app is dark: an inline page is read on its ground.
  bool? _dark;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final dark = Theme.of(context).brightness == Brightness.dark;
    if (dark == _dark) return;
    _dark = dark;
    unawaited(_tellDark());
  }

  /// Said again once the page is there: one still loading doesn't hear it.
  Future<void> _tellDark() async {
    if (_isRemoteUrl) return;
    await _controller?.evaluateJavascript(
      source: 'window.$kWebEmbedDarkFunction?.($_dark);',
    );
  }

  @override
  void didUpdateWidget(covariant WebContentFrame oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.source != widget.source ||
        oldWidget.offline != widget.offline ||
        oldWidget.argsText != widget.argsText ||
        oldWidget.deferUntilExpanded != widget.deferUntilExpanded ||
        oldWidget.initiallyExpanded != widget.initiallyExpanded ||
        oldWidget.fillAvailableHeight != widget.fillAvailableHeight) {
      _loadScheduled = false;
      _retryLoadScheduled = false;
      _isExpanded = widget.initiallyExpanded || !widget.deferUntilExpanded;
      _resetControllerState(isLoading: _isExpanded);
      if (_isExpanded) {
        unawaited(_initializeController(reuseCurrentRequestId: true));
      }
    } else if (oldWidget.serverRule != widget.serverRule && _isExpanded) {
      _loadScheduled = false;
      _resetControllerState(isLoading: true);
      unawaited(_initializeController(reuseCurrentRequestId: true));
    }
  }

  void _resetControllerState({required bool isLoading}) {
    _heightTimer?.cancel();
    _heightTimer = null;
    _disposePopupWebViews();
    _resetRemoteFrameDocumentUrls();
    final hadController = _hasController;
    if (mounted) {
      setState(() {
        _loadRequestId += 1;
        _controller = null;
        _debugHasSeededController = false;
        _shouldRenderWebView = false;
        _height = _startHeight;
        _isLoading = isLoading;
        _loadError = null;
      });
    } else {
      _loadRequestId += 1;
      _controller = null;
      _debugHasSeededController = false;
      _shouldRenderWebView = false;
      _height = _startHeight;
      _isLoading = isLoading;
      _loadError = null;
    }
    if (hadController) {
      widget.debugOnControllerReset?.call();
    }
  }

  void _resetRemoteFrameDocumentUrls() {
    _remoteFrameDocumentUrls.clear();
    final remoteUri = _resolvedRemoteUri;
    if (remoteUri != null) {
      _remoteFrameDocumentUrls.add(remoteUri.toString());
    }
  }

  void _disposePopupWebViews() {
    final popupWebViews = _popupWebViews.toList(growable: false);
    _popupWebViews.clear();
    for (final popupWebView in popupWebViews) {
      unawaited(popupWebView.dispose());
    }
  }

  @override
  void dispose() {
    _heightTimer?.cancel();
    _startTimer?.cancel();
    _disposePopupWebViews();
    super.dispose();
  }

  void _scheduleControllerInitialization(BuildContext context) {
    if (!_isExpanded ||
        _loadScheduled ||
        _shouldRenderWebView ||
        !_isSupported) {
      return;
    }

    if (Scrollable.recommendDeferredLoadingForContext(context)) {
      if (_retryLoadScheduled) {
        return;
      }
      _retryLoadScheduled = true;
      Future<void>.delayed(const Duration(milliseconds: 250), () {
        if (!mounted) {
          return;
        }
        _retryLoadScheduled = false;
        if (!_hasController && !_loadScheduled) {
          setState(() {});
        }
      });
      return;
    }

    _retryLoadScheduled = false;
    _loadScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) {
        return;
      }
      unawaited(_initializeController());
    });
  }

  Future<void> _initializeController({
    bool reuseCurrentRequestId = false,
  }) async {
    if (!_isSupported || !_isExpanded || widget.serverRule == null) {
      _loadScheduled = false;
      return;
    }

    if (_isRemoteUrl && _resolvedRemoteUri == null) {
      _loadScheduled = false;
      if (!mounted) {
        return;
      }
      setState(() {
        _isLoading = false;
        _loadError = const _EmbedLoadFailure();
      });
      return;
    }

    if (!reuseCurrentRequestId) _loadRequestId += 1;
    final requestId = _loadRequestId;
    // An offline page asks for no host, so it needs no rule for any.
    // One that may load from any site may ask for one the rule is for, besides
    // its own server.
    final mayLoad =
        widget.offline && !_hasHosts ||
        await TailscaleWebViewGate.embedReady(
              _hasHosts ? Uri.parse(widget.hosts.first) : _resolvedRemoteUri,
            ) &&
            (!widget.anySite || await TailscaleWebViewGate.embedReady());
    if (!mounted || requestId != _loadRequestId) return;
    if (!mayLoad) {
      _loadScheduled = false;
      openOnceRuleTaken(() {
        if (requestId == _loadRequestId) unawaited(_initializeController());
      });
      return setState(() {
        _isLoading = false;
        _loadError = const _EmbedLoadFailure();
      });
    }

    try {
      setState(() {
        _controller = null;
        _debugHasSeededController = false;
        _shouldRenderWebView = true;
        _height = _startHeight;
        _isLoading = true;
        _loadError = null;
      });
    } finally {
      _loadScheduled = false;
    }
  }

  Future<void> _handleWebViewCreated(
    InAppWebViewController controller,
    int requestId,
  ) async {
    if (requestId != _loadRequestId) {
      return;
    }

    if (mounted) {
      setState(() {
        _controller = controller;
      });
    } else {
      _controller = controller;
    }
    widget.channel?.listen(controller, Uri.parse(_address).origin);
    if (_rulesHoldTheNetwork) return;

    try {
      if (_isAnswered) {
        await controller.loadUrl(
          urlRequest: URLRequest(url: WebUri(_address)),
        );
        return;
      }
      final remoteUri = _resolvedRemoteUri;
      if (_isRemoteUrl && remoteUri == null) {
        throw StateError('Invalid embed URL');
      }
      final document = widget.offline
          ? widget.source
          : remoteUri != null
          ? _wrapRemoteDocument(
              remoteUri,
              fillAvailableHeight: widget.fillAvailableHeight,
            )
          : _wrapHtmlDocument(
              widget.source,
              argsText: widget.argsText,
              fillAvailableHeight: widget.fillAvailableHeight,
              dark: _dark,
              serverRule: widget.serverRule ?? '',
            );
      final baseUrl = WebUri(_address);
      await controller.loadData(
        data: document,
        baseUrl: baseUrl,
        historyUrl: baseUrl,
      );
    } catch (_) {
      _surfaceLoadError(requestId, const _EmbedLoadFailure());
    }
  }

  Future<NavigationActionPolicy> _handleNavigationAction(
    InAppWebViewController controller,
    NavigationAction navigationAction,
    int requestId,
  ) async {
    if (requestId != _loadRequestId) {
      return NavigationActionPolicy.CANCEL;
    }

    final targetUrl = navigationAction.request.url?.toString();
    if (targetUrl == null || targetUrl.isEmpty) {
      return NavigationActionPolicy.CANCEL;
    }

    final userActivated = _isUserActivatedNavigation(navigationAction);
    if (!userActivated) {
      if (!webEmbedShouldAllowAutomaticNavigation(
        targetUrl,
        network: widget.offline && !widget.anySite
            ? WebEmbedNetwork.blocked
            : WebEmbedNetwork.allowed,
        isForMainFrame: navigationAction.isForMainFrame,
        address: widget.address ?? kWebEmbedBaseUrl,
      )) {
        return NavigationActionPolicy.CANCEL;
      }
      _rememberRemoteFrameDocumentUrl(navigationAction, targetUrl);
      return NavigationActionPolicy.ALLOW;
    }
    if (_shouldAllowInlineFragmentNavigation(targetUrl)) {
      return NavigationActionPolicy.ALLOW;
    }
    if (parseAllowedExternalLink(targetUrl) == null) {
      return NavigationActionPolicy.CANCEL;
    }

    String? currentUrl;
    try {
      currentUrl = (await controller.getUrl())?.toString();
    } catch (_) {}
    if (!mounted || requestId != _loadRequestId) {
      return NavigationActionPolicy.CANCEL;
    }
    if (!_shouldOpenNavigationExternally(
      targetUrl: targetUrl,
      currentUrl: currentUrl,
      userActivated: userActivated,
    )) {
      _rememberRemoteFrameDocumentUrl(navigationAction, targetUrl);
      return NavigationActionPolicy.ALLOW;
    }

    await _openLink(targetUrl);
    return NavigationActionPolicy.CANCEL;
  }

  Future<void> _openLink(String url) async {
    final onLink = widget.onLink;
    if (onLink == null) {
      await _openAllowedExternalLink(url);
    } else if (parseAllowedExternalLink(url) case final link?) {
      onLink(link);
    }
  }

  void _rememberRemoteFrameDocumentUrl(
    NavigationAction navigationAction,
    String targetUrl,
  ) {
    if (_isRemoteUrl && !navigationAction.isForMainFrame) {
      _remoteFrameDocumentUrls.add(targetUrl);
    }
  }

  Future<bool> _handleCreateWindow(
    CreateWindowAction createWindowAction,
    int requestId,
  ) async {
    if (!mounted) {
      return false;
    }
    final targetUrl = createWindowAction.request.url?.toString();
    // javaScriptCanOpenWindowsAutomatically is false, so the platform has
    // already approved this popup. Do not re-gate on Android's unreliable
    // hasGesture metadata when finding out its URL.
    if (!_shouldResolvePopupUrl(
      requestIsCurrent: requestId == _loadRequestId,
      targetUrl: targetUrl,
      android: defaultTargetPlatform == TargetPlatform.android,
    )) {
      if (_shouldHandleCreateWindow(
        requestIsCurrent: requestId == _loadRequestId,
        targetUrl: targetUrl,
      )) {
        await _openLink(targetUrl!);
      }
      return false;
    }

    // Attach a non-scriptable headless WebView to the pending window so its
    // first URL can be found out, cancelled, and validated before launch.
    late final HeadlessInAppWebView popupWebView;
    var resolved = false;

    Future<void> disposePopup() async {
      if (_popupWebViews.remove(popupWebView)) {
        await popupWebView.dispose();
      }
    }

    Future<void> resolvePopupUrl(WebUri? url) async {
      final rawUrl = url?.toString();
      if (resolved || rawUrl == null || rawUrl.isEmpty) {
        return;
      }
      final uri = Uri.tryParse(rawUrl);
      if (uri?.scheme.toLowerCase() == 'about') {
        return;
      }

      resolved = true;
      try {
        if (mounted && requestId == _loadRequestId) {
          await _openLink(webEmbedWindowLink(rawUrl));
        }
      } finally {
        await disposePopup();
      }
    }

    popupWebView = HeadlessInAppWebView(
      windowId: createWindowAction.windowId,
      initialSettings: InAppWebViewSettings(
        javaScriptEnabled: false,
        blockNetworkLoads: widget.offline,
        allowContentAccess: false,
        allowFileAccess: false,
        allowFileAccessFromFileURLs: false,
        allowUniversalAccessFromFileURLs: false,
        supportMultipleWindows: false,
        useShouldOverrideUrlLoading: true,
      ),
      shouldOverrideUrlLoading: (controller, navigationAction) async {
        unawaited(resolvePopupUrl(navigationAction.request.url));
        return NavigationActionPolicy.CANCEL;
      },
    );
    _popupWebViews.add(popupWebView);

    try {
      await popupWebView.run();
    } catch (_) {
      await disposePopup();
      return false;
    }

    Future<void>.delayed(const Duration(seconds: 5), disposePopup);
    return true;
  }

  void _failUnlessLoading(int requestId) {
    _startTimer?.cancel();
    _startTimer = Timer(
      const Duration(seconds: 30),
      () => _surfaceLoadError(requestId, const _EmbedLoadFailure()),
    );
  }

  void _surfaceLoadError(int requestId, _EmbedLoadFailure failure) {
    if (!mounted || requestId != _loadRequestId) {
      return;
    }
    if (widget.onFailure case final onFailure?) return onFailure();
    setState(() {
      _controller = null;
      _shouldRenderWebView = false;
      _isLoading = false;
      _loadError = failure;
    });
  }

  void _scheduleHeightUpdates(
    InAppWebViewController controller,
    int requestId,
  ) {
    _updateHeight(controller, requestId);
    for (final delay in <int>[60, 250, 600]) {
      Future<void>.delayed(Duration(milliseconds: delay), () {
        _updateHeight(controller, requestId);
      });
    }
    Future<void>.delayed(const Duration(milliseconds: 900), () {
      if (!mounted || requestId != _loadRequestId || !_isLoading) {
        return;
      }
      setState(() {
        _isLoading = false;
      });
    });
  }

  /// Brings a part of the page [top] below its own into view, for a link that was
  /// tapped just now. The number is the page's word.
  void _showPart(Object? top, int requestId) {
    if (!mounted || requestId != _loadRequestId || !_taps.take()) return;
    final page = context.findRenderObject();
    if (top is! num || !top.isFinite || page is! RenderBox) return;
    final inPage = Offset(0, top.clamp(0, page.size.height).toDouble());
    PagePartNotification(page.localToGlobal(inPage).dy).dispatch(context);
  }

  /// Waits for the next heights of a page that settles or moves.
  Timer? _heightTimer;

  void _heightChanged(InAppWebViewController controller, int requestId) {
    if (requestId != _loadRequestId) return;
    _heightTimer ??= Timer(const Duration(milliseconds: 100), () {
      _heightTimer = null;
      unawaited(_updateHeight(controller, requestId));
    });
  }

  Future<void> _updateHeight(
    InAppWebViewController controller,
    int requestId,
  ) async {
    try {
      final measuredHeight = await measureWebViewContentHeight(controller);
      if (!mounted ||
          requestId != _loadRequestId ||
          measuredHeight == null ||
          measuredHeight <= 0) {
        return;
      }
      final shownHeight = widget.fillAvailableHeight
          ? _height
          : webEmbedShownHeight(measuredHeight);
      if (shownHeight == _height && !_isLoading) return;
      widget.onHeight?.call(context, shownHeight, shownHeight - _height);
      setState(() {
        _height = shownHeight;
        _isLoading = false;
      });
    } catch (_) {}
  }

  /// In the place of the page before there is a web view.
  Widget _starting() {
    if (!widget.showChrome) {
      const waits = Center(child: AdaptiveProgressIndicator());
      // What stands below must not move once the page is there.
      return widget.fillAvailableHeight
          ? waits
          : SizedBox(height: _height, child: waits);
    }
    return _EmbedLoadingCard(
      height: widget.initialHeight ?? _embedFallbackHeight,
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = context.conduitTheme;

    if (!_isSupported) {
      return _EmbedFallbackCard(
        source: widget.source,
        message: _unsupportedMessage,
      );
    }

    final l10n = AppLocalizations.of(context);
    if (_loadError case final failure?) {
      return _EmbedFallbackCard(
        source: widget.source,
        message: failure.message(l10n),
      );
    }

    if (!_isExpanded) {
      return _EmbedDeferredCard(
        title:
            widget.previewTitle ??
            l10n?.embedPreviewTitle ??
            'Embedded Preview',
        description:
            widget.previewDescription ??
            webEmbedRemoteAddress(widget.source) ??
            l10n?.embedPreviewDescription ??
            'Load the embedded preview when you need it.',
        onOpen: () {
          if (!mounted) {
            return;
          }
          const PageOpenedNotification().dispatch(context);
          setState(() {
            _isExpanded = true;
          });
        },
      );
    }

    if (widget.serverRule == null) {
      return WaitsForServerRule(
        asking: _starting(),
        unanswered: _EmbedFallbackCard(
          source: widget.source,
          message:
              l10n?.weCouldntReachServer ??
              const _EmbedLoadFailure().message(null),
        ),
      );
    }

    if (!_shouldRenderWebView) {
      _scheduleControllerInitialization(context);
      return _starting();
    }

    final requestId = _loadRequestId;
    Widget page([VoidCallback? loading]) => InAppWebView(
      key: ValueKey<int>(requestId),
      gestureRecognizers: _touches.recognizers,
      initialUserScripts: UnmodifiableListView([
        UserScript(
          // This script reaches remote frames too, so it must not contain
          // tool arguments. Inline srcdoc content receives its private
          // argument bootstrap from _injectSandboxBootstrap instead.
          source: _allFrameBootstrapScript,
          injectionTime: UserScriptInjectionTime.AT_DOCUMENT_START,
          forMainFrameOnly: false,
          allowedOriginRules: const {'*'},
        ),
        if (!widget.fillAvailableHeight) PageTouches.script,
        // A page held to its own files is without WebRTC anyway.
        if (!widget.offline || widget.anySite)
          ...tailscalePageScripts(
            _hasHosts ? Uri.parse(widget.hosts.first) : _resolvedRemoteUri,
          ),
        if (widget.offline && !widget.anySite) heldNetworkScript(),
        ...fieldZoomScripts(),
        UserScript(
          source: webEmbedLinksScript(
            held: widget.offline,
            tellsParts: !widget.fillAvailableHeight,
            android: defaultTargetPlatform == TargetPlatform.android,
          ),
          injectionTime: UserScriptInjectionTime.AT_DOCUMENT_START,
          forMainFrameOnly: false,
          allowedOriginRules: const {'*'},
        ),
      ]),
      initialSettings: InAppWebViewSettings(
        javaScriptEnabled: true,
        // Keep script-created popups disabled. onCreateWindow therefore
        // represents a platform-approved user popup request even when
        // Android omits its gesture/navigation metadata.
        javaScriptCanOpenWindowsAutomatically: false,
        supportMultipleWindows: true,
        transparentBackground: true,
        ignoresViewportScaleLimits: true,
        useShouldOverrideUrlLoading: true,
        blockNetworkLoads: widget.offline && !_hasHosts,
        contentBlockers: widget.offline && !widget.anySite
            ? heldContentBlockers(hosts: widget.hosts)
            : const [],
        // Android would clear the whole app's store for a private one.
        incognito:
            _hasHosts && defaultTargetPlatform != TargetPlatform.android,
        cacheEnabled: !_hasHosts,
        domStorageEnabled: !_hasHosts,
        databaseEnabled: !_hasHosts,
        thirdPartyCookiesEnabled: !_hasHosts,
        geolocationEnabled: !_hasHosts,
        javaScriptHandlersForMainFrameOnly: _hasHosts,
        javaScriptHandlersOriginAllowList: _hasHosts
            ? {Uri.parse(_address).origin}
            : null,
      ),
      // Not loaded from here as below: WebKit reads the rules first, and
      // a page given with the web view waits for them, or is not loaded
      // where they can't be set.
      initialData: _rulesHoldTheNetwork
          ? InAppWebViewInitialData(
              data: widget.source,
              baseUrl: WebUri(_address),
              historyUrl: WebUri(_address),
            )
          : null,
      onWebViewCreated: (controller) {
        if (!widget.fillAvailableHeight) {
          _touches.listen(controller);
          controller.addJavaScriptHandler(
            handlerName: kWebEmbedPartHandler,
            callback: (List<dynamic> arguments) =>
                _showPart(arguments.firstOrNull, requestId),
          );
          controller.addJavaScriptHandler(
            handlerName: kWebEmbedHeightHandler,
            callback: (_) => _heightChanged(controller, requestId),
          );
        }
        if (widget.onStopped case final onStopped?) {
          controller.addJavaScriptHandler(
            handlerName: kWebEmbedStoppedHandler,
            callback: (List<dynamic> arguments) {
              if (mounted && requestId == _loadRequestId) {
                onStopped(arguments.firstOrNull == true);
              }
            },
          );
        }
        unawaited(_handleWebViewCreated(controller, requestId));
      },
      shouldInterceptRequest: _isAnswered
          ? (_, request) async => heldPageAnswer(
              request,
              address: _address,
              document: widget.source,
            )
          : null,
      onLoadStart: (_, _) => loading?.call(),
      onLoadStop: (controller, _) async {
        if (requestId != _loadRequestId) {
          return;
        }
        _scheduleHeightUpdates(controller, requestId);
        await _tellDark();
      },
      onReceivedError: (controller, request, error) {
        if (!_shouldSurfaceLoadFailure(
          isForMainFrame: request.isForMainFrame ?? false,
          remoteEmbedUrls: _remoteFrameDocumentUrls,
          requestUrl: request.url.toString(),
        )) {
          return;
        }
        _surfaceLoadError(
          requestId,
          _EmbedLoadFailure(description: error.description),
        );
      },
      onReceivedHttpError: (controller, request, errorResponse) {
        if (!_shouldSurfaceLoadFailure(
          isForMainFrame: request.isForMainFrame ?? false,
          remoteEmbedUrls: _remoteFrameDocumentUrls,
          requestUrl: request.url.toString(),
        )) {
          return;
        }
        _surfaceLoadError(
          requestId,
          _EmbedLoadFailure(statusCode: errorResponse.statusCode),
        );
      },
      shouldOverrideUrlLoading: (controller, navigationAction) =>
          _handleNavigationAction(controller, navigationAction, requestId),
      onCreateWindow: (controller, createWindowAction) =>
          _handleCreateWindow(createWindowAction, requestId),
    );
    final webView = Stack(
      children: [
        Positioned.fill(
          child: Listener(
            behavior: HitTestBehavior.translucent,
            onPointerDown: _taps.down,
            onPointerUp: _taps.up,
            child: HorizontalGestureExclusion(
              excludePrioritizedGestures: true,
              child: widget.offline
                  ? HeldWebViewTurn(
                      key: ValueKey<int>(requestId),
                      onTurn: () => _failUnlessLoading(requestId),
                      builder: (_, loading) => page(() {
                        _startTimer?.cancel();
                        loading();
                      }),
                    )
                  : page(),
            ),
          ),
        ),
        if (_isLoading)
          const Positioned.fill(
            child: ColoredBox(
              color: Colors.transparent,
              child: Center(child: AdaptiveProgressIndicator()),
            ),
          ),
      ],
    );

    final sizedWebView = widget.fillAvailableHeight
        ? LayoutBuilder(
            builder: (context, constraints) {
              if (constraints.hasBoundedHeight) {
                return SizedBox.expand(child: webView);
              }
              return SizedBox(height: _height, child: webView);
            },
          )
        : SizedBox(height: _height, child: webView);

    if (!widget.showChrome) {
      return sizedWebView;
    }

    return DecoratedBox(
      decoration: BoxDecoration(
        color: theme.cardBackground,
        border: Border.all(color: theme.cardBorder),
        borderRadius: BorderRadius.circular(AppBorderRadius.md),
        boxShadow: theme.cardShadows,
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(AppBorderRadius.md),
        child: sizedWebView,
      ),
    );
  }

  // The documents and the policy decisions are conduit_core's
  // (features/web_embed/), tested there.
  static String _wrapHtmlDocument(
    String source, {
    String argsText = '',
    bool fillAvailableHeight = false,
    bool? dark,
    String serverRule = '',
  }) => wrapSandboxedHtmlDocument(
    source,
    argsText: argsText,
    serverRule: serverRule,
    onAppGround: true,
    dark: dark,
    network: WebEmbedNetwork.allowed,
    fillAvailableHeight: fillAvailableHeight,
  );

  static String _wrapRemoteDocument(
    Uri source, {
    bool fillAvailableHeight = false,
  }) => wrapSandboxedRemoteDocument(
    source,
    network: WebEmbedNetwork.allowed,
    fillAvailableHeight: fillAvailableHeight,
  );

  static String _frameBootstrapScript(String argsText) =>
      webEmbedFrameBootstrapScript(argsText);

  static String _inlineArgumentsScript(String argsText) =>
      webEmbedInlineArgumentsScript(argsText);

  static const String _allFrameBootstrapScript =
      webEmbedAllFrameBootstrapScript;

  static bool _isUserActivatedNavigation(NavigationAction action) =>
      _hasUserActivationEvidence(hasGesture: action.hasGesture);

  static bool _hasUserActivationEvidence({
    required bool? hasGesture,
  }) => webEmbedHasUserActivationEvidence(hasGesture: hasGesture);

  static bool _shouldAllowAutomaticNavigation(String targetUrl) =>
      webEmbedShouldAllowAutomaticNavigation(targetUrl);

  static bool _shouldAllowInlineFragmentNavigation(String targetUrl) =>
      webEmbedShouldAllowInlineFragmentNavigation(targetUrl);

  static bool _shouldSurfaceLoadFailure({
    required bool isForMainFrame,
    required Iterable<String> remoteEmbedUrls,
    required String requestUrl,
  }) => webEmbedShouldSurfaceLoadFailure(
    isForMainFrame: isForMainFrame,
    remoteEmbedUrls: remoteEmbedUrls,
    requestUrl: requestUrl,
  );

  static bool _shouldHandleCreateWindow({
    required bool requestIsCurrent,
    required String? targetUrl,
  }) => webEmbedShouldHandleCreateWindow(
    requestIsCurrent: requestIsCurrent,
    targetUrl: targetUrl,
  );

  static bool _shouldResolvePopupUrl({
    required bool requestIsCurrent,
    required String? targetUrl,
    required bool android,
  }) => webEmbedShouldResolvePopupUrl(
    requestIsCurrent: requestIsCurrent,
    targetUrl: targetUrl,
    android: android,
  );

  static bool _shouldOpenNavigationExternally({
    required String targetUrl,
    required String? currentUrl,
    required bool userActivated,
  }) => webEmbedShouldOpenNavigationExternally(
    targetUrl: targetUrl,
    currentUrl: currentUrl,
    userActivated: userActivated,
  );

  static Future<bool> _openAllowedExternalLink(
    String rawUrl, {
    Future<bool> Function(String url)? launcher,
  }) async {
    final uri = parseAllowedExternalLink(rawUrl);
    if (uri == null) {
      return false;
    }
    final normalizedUrl = uri.toString();
    if (launcher != null) {
      return launcher(normalizedUrl);
    }
    return launchExternalLink(normalizedUrl, scope: 'embeds/navigation');
  }
}
