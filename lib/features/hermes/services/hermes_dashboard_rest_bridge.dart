import 'dart:async';
import 'dart:collection';

import 'package:flutter_inappwebview/flutter_inappwebview.dart';

import 'package:conduit/platform/tailscale_webview_proxy.dart';
import 'package:conduit/platform/webview_cookie_helper.dart';
import 'package:conduit_core/features/hermes/services/hermes_dashboard_bridge.dart';
import 'package:conduit_core/features/hermes/services/hermes_dashboard_rest_session.dart';
import 'package:conduit_core/features/hermes/services/hermes_dashboard_webview_rules.dart';

import 'hermes_dashboard_cookie_store.dart';
import 'hermes_dashboard_webview_policy.dart';

/// The dashboard REST bridge over a headless `flutter_inappwebview` page.
/// When the page opens, how requests queue and what counts as an answer is
/// conduit_core's [HermesDashboardRestSession].
final class HermesDashboardRestBridge implements HermesDashboardBridge {
  factory HermesDashboardRestBridge({
    required Uri root,
    required Map<String, String> accessHeaders,
  }) {
    final origin = root.toString();
    final generation = HermesDashboardCookieStore.begin(origin);
    // One that failed is not kept: the next request clears and reads again.
    Future<Set<String>>? kept;
    Future<Set<String>> baseline() => kept ??= _baselineOf(origin)
      ..then<void>((_) {}, onError: (Object _) => kept = null);
    baseline().ignore();
    return HermesDashboardRestBridge._(
      accessHeaders,
      HermesDashboardRestSession(
        root: root,
        accessHeaders: accessHeaders,
        openPage: _HeadlessDashboardPage.new,
        beforeOpen: baseline,
        afterResponse: () async => HermesDashboardCookieStore.register(
          origin,
          generation: generation,
          baseline: await baseline(),
        ),
      ),
    );
  }

  HermesDashboardRestBridge._(this._accessHeaders, this._session);

  static Future<Set<String>> _baselineOf(String origin) async {
    if (!await WebViewCookieHelper.clearOwedToEverybody()) {
      throw HermesDashboardUnavailable(
        'An earlier sign-in could not be cleared, so the Hermes dashboard is '
        'unavailable.',
      );
    }
    return HermesDashboardCookieStore.snapshot(origin);
  }

  /// Signs [root]'s dashboard session out ([HermesDashboardSignOut]) from a
  /// hidden page of its own, closed again after.
  static Future<bool> signOutOf({
    required Uri root,
    required Map<String, String> accessHeaders,
  }) async {
    final bridge = HermesDashboardRestBridge(
      root: root,
      accessHeaders: accessHeaders,
    );
    try {
      return await bridge.signOut();
    } finally {
      await bridge.close();
    }
  }

  final Map<String, String> _accessHeaders;
  final HermesDashboardRestSession _session;

  @override
  Future<({int status, String body})> request(
    String method,
    Uri uri, {
    String? body,
    bool urgent = false,
    bool Function()? beforeSend,
  }) async {
    await _requireHeaderSupport();
    return _session.request(
      method,
      uri,
      body: body,
      urgent: urgent,
      beforeSend: beforeSend,
    );
  }

  /// Signs the dashboard's session out on the server
  /// ([HermesDashboardRestSession.signOut]).
  Future<bool> signOut() async {
    await _requireHeaderSupport();
    return _session.signOut();
  }

  /// The headers reach the page through a script that must run before the
  /// page's own, so a device that cannot guarantee that (an Android WebView
  /// without document-start scripts, or iOS, which has no header support at
  /// all) never sends them.
  Future<void> _requireHeaderSupport() async {
    if (_accessHeaders.isNotEmpty &&
        !await HermesDashboardWebViewPolicy.headersSupported(_accessHeaders)) {
      throw HermesDashboardUnavailable(
        'This WebView cannot add the gateway headers safely, so the Hermes '
        'dashboard is unavailable.',
      );
    }
  }

  @override
  Future<void> reload() => _session.reload();

  @override
  Future<void> close() => _session.close();
}

/// The hidden page adds the access headers to its dashboard requests as the
/// sign-in page does ([HermesDashboardWebViewPolicy]: GETs natively, other
/// methods through the fetch/XHR script); requests never pass them as
/// script arguments.
final class _HeadlessDashboardPage implements HermesDashboardPage {
  _HeadlessDashboardPage(Uri root, Map<String, String> headers)
    : _policy = HermesDashboardWebViewPolicy(
        root: root,
        accessHeaders: headers,
      ) {
    _webView = HeadlessInAppWebView(
      initialUrlRequest: URLRequest(
        url: WebUri(root.toString()),
        headers: headers,
      ),
      initialSettings: InAppWebViewSettings(
        javaScriptEnabled: true,
        useShouldInterceptRequest: headers.isNotEmpty,
        useShouldOverrideUrlLoading: true,
      ),
      // Android routes every web view through inbuilt Tailscale's proxy,
      // this hidden one included.
      onReceivedHttpAuthRequest: answerTailscaleProxyChallenge,
      // The main frame never leaves the dashboard's exact origin, and a
      // redirect within it keeps the access headers, which a plain redirect
      // would drop and the gateway would then refuse.
      shouldOverrideUrlLoading: (controller, action) async {
        if (!hermesDashboardRestPageAllowsNavigation(
          target: action.request.url?.uriValue,
          isMainFrame: action.isForMainFrame != false,
          root: root,
        )) {
          return NavigationActionPolicy.CANCEL;
        }
        if (action.isForMainFrame == false || headers.isEmpty) {
          return NavigationActionPolicy.ALLOW;
        }
        final current = action.request.headers ?? const {};
        final alreadyInjected = headers.entries.every(
          (entry) => current[entry.key] == entry.value,
        );
        if (alreadyInjected) return NavigationActionPolicy.ALLOW;
        await controller.loadUrl(
          urlRequest: URLRequest(
            url: action.request.url,
            method: action.request.method,
            body: action.request.body,
            headers: _policy.sameOriginHeaders(current),
          ),
        );
        return NavigationActionPolicy.CANCEL;
      },
      initialUserScripts: UnmodifiableListView([
        ...tailscalePageScripts(root),
        ..._policy.userScripts,
      ]),
      shouldInterceptRequest: (_, request) =>
          _policy.interceptSubresource(request),
      onWebViewCreated: (controller) => _controller = controller,
      onLoadStop: (controller, url) {
        final loaded = Uri.tryParse(url?.toString() ?? '');
        if (loaded != null &&
            hermesDashboardIsExactOrigin(loaded, root) &&
            !_loaded.isCompleted) {
          _loaded.complete();
        }
      },
      onReceivedError: (_, request, _) {
        if (request.isForMainFrame == true && !_loaded.isCompleted) {
          _loaded.completeError(StateError('Hermes dashboard could not load.'));
        }
      },
    );
    _webView.run().catchError((Object error, StackTrace stackTrace) {
      if (!_loaded.isCompleted) _loaded.completeError(error, stackTrace);
    });
  }

  final HermesDashboardWebViewPolicy _policy;
  late final HeadlessInAppWebView _webView;
  InAppWebViewController? _controller;
  final Completer<void> _loaded = Completer<void>();

  @override
  Future<void> get loaded => _loaded.future;

  InAppWebViewController get _live =>
      _controller ?? (throw StateError('Hermes dashboard is not loaded.'));

  @override
  Future<Object?> callAsyncJavaScript(
    String functionBody,
    Map<String, Object?> arguments,
  ) async {
    final result = await _live.callAsyncJavaScript(
      functionBody: functionBody,
      arguments: arguments,
    );
    if (result?.error != null) {
      throw StateError('Hermes dashboard request failed.');
    }
    return result?.value;
  }

  @override
  Future<Object?> evaluateJavaScript(String source) =>
      _live.evaluateJavascript(source: source);

  @override
  Future<Uri?> currentUrl() async => (await _live.getUrl())?.uriValue;

  @override
  Future<void> reload() => _live.reload();

  @override
  Future<void> dispose() async {
    // The policy's client closes even when the WebView fails to dispose.
    try {
      await _webView.dispose();
    } finally {
      _policy.close();
    }
  }
}
