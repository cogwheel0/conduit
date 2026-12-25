import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:math';

import 'package:dio/dio.dart' show CancelToken;
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter/widgets.dart';

import 'package:conduit/features/chat/widgets/chat_timeline_viewport.dart';
import 'package:conduit/features/direct_connections/widgets/direct_mcp_app_view.dart'
    show
        directMcpAppBridgeMessageAllowed,
        directMcpAppNetworkRequestAllowed,
        directMcpAppWebViewSettings;
import 'package:conduit/features/hermes/services/hermes_dashboard_webview_policy.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/platform/tailscale_webview_proxy.dart';
import 'package:conduit/shared/theme/theme_extensions.dart';
import 'package:conduit/shared/utils/external_link_launcher.dart';
import 'package:conduit/shared/widgets/conduit_components.dart';
import 'package:conduit/shared/widgets/held_web_view.dart';
import 'package:conduit/shared/widgets/horizontal_gesture_ownership.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:conduit/shared/widgets/platform_ui/vocabulary.dart';
import 'package:conduit/shared/widgets/themed_dialogs.dart';
import 'package:conduit_core/features/mcp_apps/mcp_app_document.dart';
import 'package:conduit_core/features/mcp_apps/mcp_app_host.dart';
import 'package:conduit_core/features/mcp_apps/mcp_app_resource_cache.dart';
import 'package:conduit_core/features/mcp_apps/openwebui_mcp_app.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/utils/debug_logger.dart';

const double _initialHeight = 300;
const double _minHeight = 100;
const Duration _startTimeout = Duration(seconds: 30);

/// An MCP App a tool call showed in an Open WebUI chat (0.13 and later).
///
/// It loads when mounted near the chat viewport. The app's
/// page comes from the server's app RPC and runs in a sealed web view: no
/// storage, cookies, popups or navigation, and only the network origins the
/// app declared, which the server's content security policy enforces; an app
/// the server sends no policy for is not shown. It
/// talks to Conduit over the MCP Apps bridge ([McpAppHost]); every tool it
/// calls is confirmed by the user first.
class McpAppEmbed extends ConsumerStatefulWidget {
  const McpAppEmbed({super.key, required this.app, required this.cacheId});

  final OpenWebUiMcpApp app;

  /// Stable message/tool-call identity; absent outside a saved conversation.
  final String? cacheId;

  @override
  ConsumerState<McpAppEmbed> createState() => _McpAppEmbedState();
}

class _McpAppEmbedState extends ConsumerState<McpAppEmbed> {
  bool _opened = false;
  bool _started = false;
  String? _failure;
  OpenWebUiMcpAppResource? _resource;
  McpAppHost? _host;
  InAppWebViewController? _controller;

  /// The current open; a load that finishes for an earlier one is dropped.
  Object? _attempt;

  /// A load no cache keeps, which stops with this row.
  CancelToken? _uncachedLoad;
  Timer? _startTimer;
  late String? _cacheKey = _appCacheKey();
  double _height = _initialHeight;

  String? _appCacheKey() =>
      McpAppResourceCache.keyFor(widget.cacheId, widget.app);

  double get _cachedHeight {
    final height = ref.read(mcpAppResourceCacheProvider)[_cacheKey]?.height;
    return height != null && _validHeight(height) ? height : _initialHeight;
  }

  // Flutter's float32 coordinates must still distinguish adjacent pixels.
  bool _validHeight(double height) =>
      height.isFinite &&
      height > 0 &&
      height * MediaQuery.devicePixelRatioOf(context) <= (1 << 24);
  double _width = 0;
  Brightness? _brightness;

  /// The page is loaded once; it may not reload or navigate itself away.
  bool _documentLoaded = false;

  // A fresh, unreachable origin for every page an app opens, a retry or
  // another app in the same place included: the page has none of the
  // server's or the app's own, and the bridge accepts only this one. The
  // host sits straight under `.invalid`, with no parent domain shared with
  // other pages, so a cookie a page sets (Android keeps one store for the
  // whole app) reaches no other. Set by [_newPage] when the app opens.
  late Uri _documentUrl;
  late String _bridgeName;
  late String _bridgeToken;
  late String _deliverName;

  void _newPage() {
    _documentUrl = mcpAppDocumentUrl(_randomHex(18));
    _bridgeName = 'conduit_mcp_app_${_randomHex(12)}';
    _bridgeToken = _randomHex(24);
    _deliverName = '__conduitMcpDeliver_${_randomHex(12)}';
  }

  List<Rect> _canvasRects = const [];
  late final Set<Factory<OneSequenceGestureRecognizer>> _gestures = {
    Factory<OneSequenceGestureRecognizer>(
      () => _McpAppDragGestureRecognizer(_ownsDrag),
    ),
  };

  // A region as tall as the chat's viewport, such as an app-wide wrapper,
  // could fill the screen and leave the reader nowhere to scroll the chat
  // past the app, so only a shorter one keeps vertical drags.
  bool _ownsDrag(Offset position) {
    final chat = Scrollable.maybeOf(context, axis: Axis.vertical)?.position;
    final limit = chat != null && chat.hasViewportDimension
        ? chat.viewportDimension
        : double.infinity;
    return _canvasRects.any(
      (rect) => rect.height < limit && rect.contains(position),
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final brightness = Theme.of(context).brightness;
    if (_brightness != null && _brightness != brightness) {
      _host?.hostContextChanged({'theme': _themeName(brightness)});
    }
    _brightness = brightness;
    if (!_opened) _height = _cachedHeight;
    _scheduleOpen();
  }

  @override
  void didUpdateWidget(covariant McpAppEmbed oldWidget) {
    super.didUpdateWidget(oldWidget);
    // Another version of the reply needs a fresh page with its own data.
    if (oldWidget.app != widget.app || oldWidget.cacheId != widget.cacheId) {
      _cacheKey = _appCacheKey();
      _close();
    }
  }

  @override
  void deactivate() {
    // The web view still exists here, so the app hears that it is going.
    _stop();
    super.deactivate();
  }

  @override
  void activate() {
    super.activate();
    // Moved elsewhere: recreate the page after telling the app it is going.
    // The element rebuilds on activation, so no setState is needed.
    if (_opened) _close(rebuild: false);
  }

  @override
  void dispose() {
    _stop();
    super.dispose();
  }

  void _stop() {
    _startTimer?.cancel();
    _attempt = null;
    _uncachedLoad?.cancel('closed');
    _uncachedLoad = null;
    final host = _host;
    _host = null;
    host?.teardown();
  }

  void _close({bool rebuild = true}) {
    _stop();
    void reset() {
      _opened = false;
      _started = false;
      _failure = null;
      _resource = null;
      _controller = null;
      _canvasRects = const [];
      _documentLoaded = false;
      _height = _cachedHeight;
    }

    rebuild ? setState(reset) : reset();
    _scheduleOpen();
  }

  void _scheduleOpen() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && !_opened) unawaited(_open());
    });
  }

  Future<void> _open() async {
    final api = ref.read(apiServiceProvider);
    final l10n = AppLocalizations.of(context)!;
    setState(() {
      _opened = true;
      _failure = null;
      // A retry opens a new web view, which loads the page afresh, under a
      // host of its own like any other page.
      _documentLoaded = false;
      _controller = null;
      _canvasRects = const [];
      _newPage();
    });
    if (api == null) {
      setState(() => _failure = l10n.mcpAppLoadFailed(l10n.errorMessage));
      return;
    }
    final attempt = _attempt = Object();
    try {
      final cache = ref.read(mcpAppResourceCacheProvider);
      final key = _cacheKey;
      final app = widget.app;
      final loaded = await cache.load(
        key,
        height: _initialHeight,
        cancelToken: key == null ? _uncachedLoad = CancelToken() : null,
        fetch: (client, token) async => OpenWebUiMcpAppResource.fromJson(
          await client.runMcpAppRequest(
            app,
            method: 'ui/resource',
            cancelToken: token,
          ),
        ),
      );
      final mayLoad = await TailscaleWebViewGate.embedReady();
      final held =
          await HermesDashboardWebViewPolicy.documentStartScriptsSupported();
      if (!mounted || attempt != _attempt) return;
      if (!held) return setState(() => _failure = l10n.webViewTooOldForPage);
      if (!mayLoad) throw StateError('The web view rule is not in force');
      final resource = loaded.resource;
      final height = _validHeight(loaded.height)
          ? loaded.height
          : _initialHeight;
      if (height != _height) {
        ChatTimelineViewport.preserveMcpAppScrollPosition(
          context,
          height - _height,
        );
        _height = height;
      }
      _resource = resource;
      _host = McpAppHost(
        app: widget.app,
        resource: resource,
        runRequest: (method, params) async {
          final current = mounted ? cache.client : null;
          if (current == null) {
            throw const McpAppRpcException('The app was closed.');
          }
          return current.runMcpAppRequest(
            widget.app,
            method: method,
            params: params,
          );
        },
        confirmToolCall: _confirmToolCall,
        openLink: _confirmOpenLink,
        send: _deliver,
        hostContext: _hostContext,
        onSizeChanged: (height) {
          if (!mounted) return;
          if (!_validHeight(height)) return;
          final nextHeight = max(_minHeight, height.ceilToDouble());
          // Ignore rounding noise from the page's layout/ResizeObserver cycle.
          if ((nextHeight - _height).abs() <= 1) return;
          ChatTimelineViewport.preserveMcpAppScrollPosition(
            context,
            nextHeight - _height,
          );
          setState(() => _height = nextHeight);
          if (key != null && cache[key]?.resource == resource) {
            cache.put(key, (resource: resource, height: nextHeight));
          }
        },
        onCanvasRects: (rects) => _canvasRects = [
          for (final rect in rects)
            Rect.fromLTWH(rect.left, rect.top, rect.width, rect.height),
        ],
        onInitialized: () {
          _startTimer?.cancel();
          if (mounted) setState(() => _started = true);
        },
      );
      _startTimer = Timer(_startTimeout, () {
        if (!mounted || _started) return;
        setState(() => _failure = l10n.mcpAppDidNotStart);
        _host?.teardown();
        _host = null;
      });
      setState(() {});
    } on McpAppRpcException catch (error) {
      if (mounted && attempt == _attempt) {
        setState(() => _failure = l10n.mcpAppLoadFailed(error.message));
      }
    } catch (error, stackTrace) {
      if (!mounted || attempt != _attempt) return;
      DebugLogger.error(
        'mcp-app-load-failed',
        scope: 'chat/mcp-app',
        error: error,
        stackTrace: stackTrace,
      );
      setState(() => _failure = l10n.mcpAppLoadFailed(l10n.errorMessage));
    }
  }

  Map<String, dynamic> _hostContext() => {
    'theme': _themeName(_brightness ?? Brightness.light),
    'platform': 'mobile',
    'displayMode': 'inline',
    'availableDisplayModes': const ['inline'],
    'locale': Localizations.maybeLocaleOf(context)?.toLanguageTag() ?? 'en',
    'deviceCapabilities': const {'touch': true, 'hover': false},
    'containerDimensions': {if (_width > 0) 'width': _width},
  };

  static String _themeName(Brightness brightness) =>
      brightness == Brightness.dark ? 'dark' : 'light';

  /// Asks before the app runs a tool. Every argument it would send is shown,
  /// as in the web client; long ones scroll rather than being cut short.
  Future<bool> _confirmToolCall(
    String name,
    Map<String, dynamic> arguments,
  ) async {
    if (!mounted) return false;
    final l10n = AppLocalizations.of(context)!;
    final details = const JsonEncoder.withIndent('  ').convert(arguments);
    final allowed = await ThemedDialogs.showCustom<bool>(
      context: context,
      builder: (dialogContext) {
        final theme = dialogContext.conduitTheme;
        return ThemedDialogs.buildBase(
          context: dialogContext,
          title: l10n.mcpAppToolCallTitle,
          scrollable: true,
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(l10n.mcpAppToolCallMessage(widget.app.serverId, name)),
              const SizedBox(height: Spacing.sm),
              Text(
                details,
                style: AppTypography.bodySmallStyle.copyWith(
                  color: theme.textSecondary,
                  fontFamily: 'monospace',
                ),
              ),
            ],
          ),
          actions: [
            ConduitTextButton(
              text: l10n.directMcpApprovalDeny,
              onPressed: () => Navigator.of(dialogContext).pop(false),
            ),
            ConduitTextButton(
              text: l10n.mcpAppToolCallAllow,
              onPressed: () => Navigator.of(dialogContext).pop(true),
              isPrimary: true,
            ),
          ],
        );
      },
    );
    return allowed ?? false;
  }

  /// A link the app asks to open opens only once the user agrees: the app
  /// can ask at any time, not only when the user tapped something.
  Future<bool> _confirmOpenLink(Uri url) async {
    if (!mounted) return false;
    final l10n = AppLocalizations.of(context)!;
    final allowed = await ThemedDialogs.confirm(
      context,
      title: l10n.mcpAppOpenLinkTitle,
      message: url.toString(),
      confirmText: l10n.mcpAppOpenLinkConfirm,
    );
    if (!allowed) return false;
    return launchExternalLink(url.toString(), scope: 'mcp-app');
  }

  void _deliver(String message) {
    final controller = _controller;
    if (controller == null) return;
    unawaited(
      controller.evaluateJavascript(
        source: '$_deliverName(${jsonEncode(message)});',
      ),
    );
  }

  // The host's tags, then the app's page: conduit_core's
  // (features/mcp_apps/mcp_app_document.dart), shared with the desktop.
  String _document(OpenWebUiMcpAppResource resource) =>
      mcpAppPageDocument(resource);

  @override
  Widget build(BuildContext context) {
    ref.listen(mcpAppResourceCacheProvider, (_, _) => _close());
    final l10n = AppLocalizations.of(context)!;
    final failure = _failure;
    if (failure != null) {
      return _McpAppCard(
        title: widget.app.toolName,
        message: failure,
        actionLabel: _opened ? l10n.retry : null,
        onAction: _opened
            ? () {
                ref.read(mcpAppResourceCacheProvider).remove(_cacheKey);
                unawaited(_open());
              }
            : null,
      );
    }
    final resource = _resource;
    if (resource == null || _host == null) {
      return _McpAppLoading(height: _height);
    }
    return LayoutBuilder(
      builder: (context, constraints) {
        if (constraints.maxWidth.isFinite && constraints.maxWidth != _width) {
          final width = constraints.maxWidth;
          final changed = _width > 0;
          _width = width;
          if (changed) {
            _host?.hostContextChanged({
              'containerDimensions': {'width': width},
            });
          }
        }
        return ClipRRect(
          borderRadius: BorderRadius.circular(AppBorderRadius.md),
          child: SizedBox(
            key: const ValueKey<String>('mcp-app-view'),
            height: _height,
            child: Stack(
              children: [
                Positioned.fill(
                  child: HorizontalGestureExclusion(
                    excludePrioritizedGestures: true,
                    child: _webView(resource),
                  ),
                ),
                if (!_started)
                  const Positioned.fill(
                    child: IgnorePointer(
                      child: Center(child: AdaptiveProgressIndicator()),
                    ),
                  ),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _webView(OpenWebUiMcpAppResource resource) {
    final origin = _documentUrl.origin;
    final connect = resource.declaredDomains('connectDomains');
    final allowedRequests = [
      ...connect,
      ...resource.declaredDomains('resourceDomains'),
      ...resource.declaredDomains('frameDomains'),
      ...resource.declaredDomains('baseUriDomains'),
    ];
    return InAppWebView(
      gestureRecognizers: _gestures,
      initialData: InAppWebViewInitialData(
        data: _document(resource),
        baseUrl: WebUri(_documentUrl.toString()),
      ),
      initialUserScripts: UnmodifiableListView([
        UserScript(
          source: mcpAppBridgeScript(
            bridgeName: _bridgeName,
            bridgeToken: _bridgeToken,
            deliverName: _deliverName,
          ),
          injectionTime: UserScriptInjectionTime.AT_DOCUMENT_START,
          forMainFrameOnly: true,
          allowedOriginRules: {origin},
        ),
        heldNetworkScript(),
      ]),
      initialSettings: directMcpAppWebViewSettings(
        origin,
        hosts: [...connect, ...resource.declaredDomains('resourceDomains')],
        frameHosts: resource.declaredDomains('frameDomains'),
      )..transparentBackground = true,
      onWebViewCreated: (controller) {
        _controller = controller;
        controller.addJavaScriptHandler(
          handlerName: _bridgeName,
          // Typed: the plugin hands a handler that takes any argument only
          // the bare arguments, without the origin the bridge checks.
          callback: (JavaScriptHandlerFunctionData data) async {
            if (!directMcpAppBridgeMessageAllowed(
              data,
              expectedOrigin: origin,
              expectedToken: _bridgeToken,
            )) {
              return false;
            }
            await _host?.receive(data.args[1] as String);
            return true;
          },
        );
      },
      // Android loads the page without asking shouldOverrideUrlLoading, so
      // its start is what marks it loaded there.
      onLoadStart: (_, url) {
        if (url?.uriValue == _documentUrl) _documentLoaded = true;
      },
      shouldOverrideUrlLoading: (_, action) async {
        final url = action.request.url?.uriValue;
        if (action.isForMainFrame == true) {
          if (url == _documentUrl && !_documentLoaded) {
            _documentLoaded = true;
            return NavigationActionPolicy.ALLOW;
          }
          // The app opens links through the bridge; a link the user taps in
          // the page opens in the browser. The page itself stays.
          final tapped =
              action.hasGesture == true ||
              action.navigationType == NavigationType.LINK_ACTIVATED;
          if (url != null &&
              tapped &&
              parseAllowedExternalLink(url.toString()) != null) {
            unawaited(launchExternalLink(url.toString(), scope: 'mcp-app'));
          }
          return NavigationActionPolicy.CANCEL;
        }
        // Frames from the domains the app declared, which its content
        // security policy also allows; iOS asks here for those too.
        final frames = resource.declaredDomains('frameDomains');
        return url != null &&
                (url.scheme == 'about' ||
                    directMcpAppNetworkRequestAllowed(url, frames))
            ? NavigationActionPolicy.ALLOW
            : NavigationActionPolicy.CANCEL;
      },
      shouldInterceptAjaxRequest: (_, request) async {
        if (!mcpAppScriptRequestAllowed(
          mcpAppParsedUrl(request.url),
          connect,
          pageScheme: _documentUrl.scheme,
        )) {
          request.action = AjaxRequestAction.ABORT;
        }
        request.withCredentials = false;
        return request;
      },
      shouldInterceptFetchRequest: (_, request) async {
        if (!mcpAppScriptRequestAllowed(
          mcpAppParsedUrl(request.url),
          connect,
          pageScheme: _documentUrl.scheme,
        )) {
          request.action = FetchRequestAction.ABORT;
        }
        request.credentials = FetchRequestCredentialDefault(value: 'omit');
        return request;
      },
      shouldInterceptRequest: (_, request) async {
        final url = request.url.uriValue;
        if (url == _documentUrl ||
            url.scheme == 'data' ||
            url.scheme == 'blob' ||
            directMcpAppNetworkRequestAllowed(url, allowedRequests)) {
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
      onCreateWindow: (_, _) async => false,
      onPermissionRequest: (_, _) async =>
          PermissionResponse(action: PermissionResponseAction.DENY),
      // Without an answer here Android opens its file picker and hands the
      // chosen files to the page.
      onShowFileChooser: (_, _) async =>
          ShowFileChooserResponse(handledByClient: true, filePaths: null),
      onDownloadStarting: (_, _) async => DownloadStartResponse(
        action: DownloadStartResponseAction.CANCEL,
        handled: true,
      ),
    );
  }
}

/// The address an app's page is loaded under: `https://mcp-app-{token}.invalid`,
/// a host of its own that no other app shares a parent domain with.
@visibleForTesting
Uri mcpAppDocumentUrl(String token) =>
    Uri.parse('https://mcp-app-$token.invalid/index.html');

/// [url] as a [Uri], or null when it does not parse. The web view would
/// still clean such an address up and go there, a tab inside its port for
/// one, but its [WebUri.uriValue] is empty, which would read as a path.
@visibleForTesting
Uri? mcpAppParsedUrl(WebUri? url) =>
    url != null && url.isValidUri ? url.uriValue : null;

/// Whether an app's page may make a fetch or XHR request to [url], which
/// the web view's hooks report as the page wrote it.
///
/// An absolute address must be one the app declared in [connect]; one
/// starting `//` takes the page's scheme ([pageScheme]) first. A path is
/// left to the page: the browser resolves it against the page's base
/// address, and the app's content security policy, which a page must have
/// to be shown, holds both that base (`base-uri`) and where the request
/// then goes (`connect-src`), neither of which the hooks can see.
@visibleForTesting
bool mcpAppScriptRequestAllowed(
  Uri? url,
  List<String> connect, {
  required String pageScheme,
}) {
  if (url == null) return false;
  if (!url.hasScheme) {
    if (!url.hasAuthority) return true;
    url = url.replace(scheme: pageScheme);
  }
  return directMcpAppNetworkRequestAllowed(url, connect);
}

/// The script an MCP App page starts with. The page is its web view's top
/// document, so the script gives it a stand-in `window.parent`: what the app
/// posts there reaches Conduit through [bridgeName], with [bridgeToken], and
/// Conduit's messages arrive as `message` events from that parent, through
/// [deliverName]. Navigation, popups and device access are refused, as in a
/// sandboxed frame. A form's submit still reaches the app's own handlers, but
/// it loads no page.
@visibleForTesting
String mcpAppBridgeScript({
  required String bridgeName,
  required String bridgeToken,
  required String deliverName,
}) =>
    '''
(() => {
  'use strict';
  const bridgeName = ${jsonEncode(bridgeName)};
  const bridgeToken = ${jsonEncode(bridgeToken)};
  const queue = [];
  const nativePostMessage = window.postMessage.bind(window);
  // Explicit touch policies reserve vertical gestures for maps and DOM controls.
  // Ordinary charts/content retain browser vertical panning and scroll the chat.
  // A policy on <html> or <body> covers the whole page rather than marking a
  // canvas, and touch-action is not inherited, so the elements in it are read
  // on their own.
  let canvases = [];
  const findCanvases = () => {
    canvases = Array.from(document.querySelectorAll('body *')).filter(element => {
      const action = getComputedStyle(element).touchAction;
      return action !== 'auto' && action !== 'manipulation' &&
        !action.split(' ').some(value => ['pan-y', 'pan-up', 'pan-down'].includes(value));
    });
  };
  const canvasRects = () => canvases
    .map(element => {
      const r = element.getBoundingClientRect();
      return [r.x, r.y, r.width, r.height];
    }).filter(rect => rect[2] > 0 && rect[3] > 0)
    .slice(0, $kMcpAppMaxCanvasRects);
  let lastRects = '[]';
  const deliverToHost = (message) => {
    let payload;
    let rects;
    try {
      if (message.method === 'ui/notifications/size-changed') {
        // Offscreen pages can briefly lay out at zero width; keep the cached
        // height until their existing observer measures a real viewport.
        if (document.documentElement.clientWidth === 0) return;
        // Reuse the app's layout notifications; no extra resize observer/RPC.
        findCanvases();
        rects = canvasRects();
        message = {...message, params: {...message.params,
          _conduitCanvasRects: rects,
        }};
      }
      payload = JSON.stringify(message);
    } catch (_) { return; }
    if (rects) lastRects = JSON.stringify(rects);
    const bridge = window.flutter_inappwebview;
    if (bridge && typeof bridge.callHandler === 'function') {
      bridge.callHandler(bridgeName, bridgeToken, payload);
    } else {
      queue.push(message);
    }
  };
  let rectReportPending = false;
  let canvasesChanged = false;
  // At most once a frame, and only when a region moved.
  const reportRects = (changed) => {
    canvasesChanged = canvasesChanged || changed;
    if (rectReportPending) return;
    rectReportPending = true;
    requestAnimationFrame(() => {
      rectReportPending = false;
      if (canvasesChanged) findCanvases();
      canvasesChanged = false;
      const rects = canvasRects();
      const encoded = JSON.stringify(rects);
      if (encoded === lastRects) return;
      lastRects = encoded;
      deliverToHost({jsonrpc: '2.0', method: 'conduit/canvas-rects',
        params: {_conduitCanvasRects: rects}});
    });
  };
  new MutationObserver(records => {
    if (records.some(record => record.type === 'childList'
      ? [...record.addedNodes, ...record.removedNodes].some(node => node.nodeType === 1)
      : record.attributeName === 'class' ||
        (record.oldValue || '').includes('touch-action') ||
        record.target.style.touchAction)) {
      reportRects(true);
    }
  }).observe(document, {childList: true, subtree: true, attributes: true,
    attributeOldValue: true, attributeFilter: ['class', 'style']});
  // A pane scrolling inside the page moves the regions in it without a resize.
  addEventListener('scroll', () => reportRects(false), {capture: true, passive: true});
  // A transform, an animation or a style sheet moves regions with no event to
  // follow, so they are measured again while there are any.
  setInterval(() => {
    if (canvases.length && !document.hidden) reportRects(false);
  }, 250);
  const isProtocol = (message) =>
    message && typeof message === 'object' && message.jsonrpc === '2.0';
  // Apps take a page that is its own parent to have no host. The property
  // stays replaceable, as a browser's is, so an app may use the name itself.
  const host = Object.freeze({
    postMessage: (message) => { if (isProtocol(message)) deliverToHost(message); },
  });
  Object.defineProperty(window, 'parent',
    {value: host, writable: true, enumerable: true, configurable: true});
  // `window.top` cannot be replaced and is still the page, so MCP Apps
  // messages posted there go to Conduit too. Anything else, such as a
  // library's own scheduling, stays the page's.
  window.postMessage = (message, ...rest) => {
    if (isProtocol(message)) {
      deliverToHost(message);
    } else {
      nativePostMessage(message, ...rest);
    }
  };
  window.addEventListener('flutterInAppWebViewPlatformReady', () => {
    while (queue.length) deliverToHost(queue.shift());
  }, {once: true});
  Object.defineProperty(window, ${jsonEncode(deliverName)}, {
    value: (payload) => {
      let data;
      try { data = JSON.parse(payload); } catch (_) { return; }
      const event = new MessageEvent('message', {data, origin: location.origin});
      // The constructor takes only a real window as the source.
      Object.defineProperty(event, 'source', {value: host});
      window.dispatchEvent(event);
    },
    writable: false,
    configurable: false,
  });
  window.open = () => null;
  // Cancelled first, before any of the app's handlers, which cannot undo it.
  addEventListener('submit', (event) => {
    event.preventDefault();
  }, true);
  const denied = () => Promise.reject(new DOMException('Denied', 'NotAllowedError'));
  const replace = (object, name, value) => {
    try { Object.defineProperty(object, name, {value, configurable: false}); } catch (_) {}
  };
  if (navigator.serviceWorker) replace(navigator.serviceWorker, 'register', denied);
  if (navigator.clipboard) {
    replace(navigator.clipboard, 'read', denied);
    replace(navigator.clipboard, 'readText', denied);
  }
  if (navigator.mediaDevices) replace(navigator.mediaDevices, 'getUserMedia', denied);
  if (navigator.geolocation) {
    replace(navigator.geolocation, 'getCurrentPosition', (_, error) => error && error({code: 1}));
    replace(navigator.geolocation, 'watchPosition', (_, error) => { error && error({code: 1}); return 0; });
  }
})();
''';

// Maps and other interactive canvases need vertical/diagonal drags and pinch.
// Everywhere else, retain horizontal controls while the chat owns vertical drags.
class _McpAppDragGestureRecognizer extends HorizontalDragGestureRecognizer {
  _McpAppDragGestureRecognizer(this.isCanvas);

  final bool Function(Offset position) isCanvas;

  @override
  void addAllowedPointer(PointerDownEvent event) {
    super.addAllowedPointer(event);
    if (isCanvas(event.localPosition)) resolve(GestureDisposition.accepted);
  }
}

String _randomHex(int bytes) {
  final random = Random.secure();
  return [
    for (var i = 0; i < bytes; i++)
      random.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ].join();
}

class _McpAppCard extends StatelessWidget {
  const _McpAppCard({
    required this.title,
    required this.message,
    this.actionLabel,
    this.onAction,
  });

  final String title;
  final String message;
  final String? actionLabel;
  final VoidCallback? onAction;

  @override
  Widget build(BuildContext context) {
    final theme = context.conduitTheme;
    return DecoratedBox(
      key: const ValueKey<String>('mcp-app-card'),
      decoration: BoxDecoration(
        color: theme.cardBackground,
        border: Border.all(color: theme.cardBorder),
        borderRadius: BorderRadius.circular(AppBorderRadius.md),
      ),
      child: Padding(
        padding: const EdgeInsets.all(Spacing.sm),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(
                  Icons.widgets_outlined,
                  size: 16,
                  color: theme.iconSecondary,
                ),
                const SizedBox(width: Spacing.xs),
                Expanded(
                  child: Text(
                    title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: AppTypography.bodyMediumStyle.copyWith(
                      color: theme.textPrimary,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: Spacing.xs),
            Text(
              message,
              style: AppTypography.bodySmallStyle.copyWith(
                color: theme.textSecondary,
              ),
            ),
            if (actionLabel != null && onAction != null) ...[
              const SizedBox(height: Spacing.sm),
              Align(
                alignment: Alignment.centerLeft,
                child: AdaptiveButton(
                  onPressed: onAction,
                  label: actionLabel!,
                  style: AdaptiveButtonStyle.plain,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _McpAppLoading extends StatelessWidget {
  const _McpAppLoading({required this.height});

  final double height;

  @override
  Widget build(BuildContext context) {
    final theme = context.conduitTheme;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: theme.cardBackground,
        border: Border.all(color: theme.cardBorder),
        borderRadius: BorderRadius.circular(AppBorderRadius.md),
      ),
      child: SizedBox(
        height: height,
        child: const Center(child: AdaptiveProgressIndicator()),
      ),
    );
  }
}
