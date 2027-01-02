import 'dart:async';
import 'dart:collection';

import 'package:flutter_inappwebview/flutter_inappwebview.dart';

import '../../../platform/tailscale_webview_proxy.dart';
import '../../../platform/webview_cookie_helper.dart';

import 'package:material_ui/material_ui.dart';

import 'package:conduit_core/utils/debug_logger.dart';

import '../../../l10n/app_localizations.dart';
import '../../../shared/widgets/connection_components.dart';
import '../../auth/utils/sign_in_windows.dart';
import '../../auth/utils/web_view_load_failure.dart';

import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/services/hermes_dashboard_webview_rules.dart';

import '../services/hermes_dashboard_cookie_store.dart';
import '../services/hermes_dashboard_webview_policy.dart';

/// Dashboard-owned sign-in. Passwords and identity-provider credentials remain
/// inside the WebView and are never captured by Conduit.
final class HermesDashboardAuthPage extends StatelessWidget {
  const HermesDashboardAuthPage({super.key, required this.config});

  final HermesConfig config;

  /// Opens the sign-in over [context]'s navigator; answers whether it ended
  /// signed in.
  static Future<bool> open(BuildContext context, HermesConfig config) async {
    final signedIn = await Navigator.of(context).push<bool>(
      MaterialPageRoute(
        builder: (_) => HermesDashboardAuthPage(config: config),
      ),
    );
    return signedIn == true;
  }

  @override
  Widget build(BuildContext context) => SignInWindows(
    builder: (window) => _HermesWindow(window: window, config: config),
  );
}

final class _HermesWindow extends StatefulWidget {
  const _HermesWindow({required this.window, required this.config});

  final SignInWindow window;
  final HermesConfig config;

  @override
  State<_HermesWindow> createState() => _HermesWindowState();
}

final class _HermesWindowState extends State<_HermesWindow>
    with SignInWindowState<_HermesWindow> {
  @override
  SignInWindow get window => widget.window;

  InAppWebViewController? _controller;
  bool _loading = true;
  bool _leftDashboard = false;
  bool _returnedToDashboard = false;
  bool _checking = false;
  bool _documentStartChecked = false;
  Set<String>? _cookieBaseline;
  late final int _cookieGeneration;
  late final HermesDashboardWebViewPolicy _policy;
  TailscaleWebViewGate? _gate;
  bool _gateOpen = false;

  Uri get _root => hermesDashboardRoot(widget.config.baseUrl);

  Uri get _login => hermesDashboardLoginUrl(_root);

  @override
  void initState() {
    super.initState();
    _policy = HermesDashboardWebViewPolicy(
      root: _root,
      accessHeaders: widget.config.accessHeaders,
    );
    if (window.stopped != null) return;
    _openGate();
    HermesDashboardWebViewPolicy.documentStartScriptsSupported().then(
      (supported) {
        _policy.documentStartScripts = supported;
        if (mounted) setState(() => _documentStartChecked = true);
      },
      // Failing closed: an unknown capability is an unsupported one.
      onError: (_, _) {
        _policy.documentStartScripts = false;
        if (mounted) setState(() => _documentStartChecked = true);
      },
    );
    _cookieGeneration = HermesDashboardCookieStore.begin(_root.toString());
    unawaited(_readBaseline());
  }

  /// What the store holds before this sign-in, once nothing of an account
  /// signed out of with all others is left there. Without it no page shows.
  Future<void> _readBaseline() async {
    final cleared = await WebViewCookieHelper.clearOwedToEverybody();
    if (!mounted) return;
    if (!cleared) return stop((l10n) => l10n.earlierSignInNotCleared);
    Set<String> baseline;
    try {
      baseline = await HermesDashboardCookieStore.snapshot(_root.toString());
    } catch (_) {
      baseline = const {};
    }
    if (mounted) setState(() => _cookieBaseline = baseline);
  }

  /// A page the Tailscale rule must cover never loads without it: the
  /// window ends instead, and Refresh starts over.
  void _openGate() {
    final gate = _gate = TailscaleWebViewGate(
      widget.config.baseUrl,
      widget.config.tailscaleRouting,
    );
    gate.ready().then((ready) {
      if (!mounted) return;
      if (ready) return setState(() => _gateOpen = true);
      stop(gate.why(_loadFailed));
    });
  }

  static String _loadFailed(AppLocalizations l10n) =>
      l10n.hermesDashboardSignInLoadFailed;

  void _signedIn() => Navigator.of(context).pop(true);

  @override
  void dispose() {
    _gate?.dispose();
    _policy.close();
    super.dispose();
  }

  Future<bool> _isAuthenticated(InAppWebViewController controller) async {
    // No access headers in the arguments: they would be readable by the
    // page. The check is a GET, which interceptSubresource sends with them.
    final result = await controller.callAsyncJavaScript(
      functionBody: kHermesDashboardSignInCheckScript,
      arguments: {'url': hermesDashboardAuthCheckUrl(_root).toString()},
    );
    return result?.error == null && result?.value == true;
  }

  @override
  Widget build(BuildContext context) => ConnectionWebAuthScaffold(
    title: AppLocalizations.of(context)!.hermesDashboardSignInTitle,
    backLabel: AppLocalizations.of(context)!.back,
    onBack: () => Navigator.of(context).pop(false),
    onRefresh: !_policy.supported
        ? null
        : window.stopped != null
        ? window.startOver
        : _controller == null
        ? null
        : () => _controller!.loadUrl(
            urlRequest: URLRequest(
              url: WebUri(_login.toString()),
              headers: _policy.sameOriginHeaders(null),
            ),
          ),
    body: !_policy.supported
        ? Center(
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Text(
                AppLocalizations.of(context)!.hermesDashboardHeadersUnsupported,
                textAlign: TextAlign.center,
              ),
            ),
          )
        : window.stopped != null
        ? Center(
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Text(window.stopped!, textAlign: TextAlign.center),
            ),
          )
        : _cookieBaseline == null || !_documentStartChecked || !_gateOpen
        ? const Center(child: CircularProgressIndicator.adaptive())
        : Stack(
            children: [
              InAppWebView(
                initialUrlRequest: URLRequest(
                  url: WebUri(_login.toString()),
                  headers: _policy.sameOriginHeaders(null),
                ),
                initialSettings: InAppWebViewSettings(
                  javaScriptEnabled: true,
                  useShouldOverrideUrlLoading: true,
                  useShouldInterceptRequest: true,
                ),
                onReceivedHttpAuthRequest: answerTailscaleProxyChallenge,
                initialUserScripts: UnmodifiableListView([
                  ...tailscalePageScripts(_policy.root),
                  ..._policy.userScripts,
                ]),
                shouldInterceptRequest: (_, request) =>
                    _policy.interceptSubresource(request),
                onWebViewCreated: (controller) => _controller = controller,
                onLoadStart: (_, _) {
                  if (mounted) setState(() => _loading = true);
                },
                onLoadStop: (controller, url) async {
                  if (!mounted) return;
                  setState(() => _loading = false);
                  if (!hermesDashboardShouldCheckSignIn(
                    loaded: Uri.tryParse(url?.toString() ?? ''),
                    root: _root,
                    checking: _checking,
                  )) {
                    return;
                  }
                  _checking = true;
                  try {
                    final authenticated = await _isAuthenticated(controller);
                    if (mounted && authenticated) {
                      await HermesDashboardCookieStore.register(
                        _root.toString(),
                        generation: _cookieGeneration,
                        baseline: _cookieBaseline!,
                        retainedNames: kHermesDashboardRetainedCookieNames,
                      );
                      if (!mounted) return;
                      _signedIn();
                    }
                  } finally {
                    _checking = false;
                  }
                },
                onReceivedError: (_, request, error) {
                  if (request.isForMainFrame != true || !mounted) return;
                  DebugLogger.warning(
                    'webview-load-failed',
                    scope: 'hermes/desktop/auth',
                    data: {'errorType': error.type.toString()},
                  );
                  // This page cancels a load itself, to send it again with its
                  // access headers or without them.
                  if (webViewLoadInterrupted(request, error)) {
                    return setState(() => _loading = false);
                  }
                  if (!webViewLoadFailed(request, error)) return;
                  stop(_gate!.why(_loadFailed, at: request.url));
                },
                shouldOverrideUrlLoading: (controller, action) async {
                  final stopped = await _gate?.stops(action, stop);
                  if (stopped != false || !mounted) {
                    return NavigationActionPolicy.CANCEL;
                  }
                  if (action.isForMainFrame != true) {
                    return NavigationActionPolicy.ALLOW;
                  }
                  final target = action.request.url?.uriValue;
                  if (target == null) return NavigationActionPolicy.CANCEL;
                  final transition = hermesDashboardNavigationTransition(
                    target: target,
                    dashboardRoot: _root,
                    leftDashboard: _leftDashboard,
                    returnedToDashboard: _returnedToDashboard,
                  );
                  _leftDashboard = transition.leftDashboard;
                  _returnedToDashboard = transition.returnedToDashboard;
                  final exact = _policy.isExact(target);
                  if (exact) {
                    final accessHeaders = _policy.accessHeaders;
                    final currentHeaders = action.request.headers ?? const {};
                    final alreadyInjected = accessHeaders.entries.every(
                      (entry) => currentHeaders[entry.key] == entry.value,
                    );
                    if (accessHeaders.isNotEmpty && !alreadyInjected) {
                      await controller.loadUrl(
                        urlRequest: URLRequest(
                          url: action.request.url,
                          method: action.request.method,
                          body: action.request.body,
                          headers: _policy.sameOriginHeaders(currentHeaders),
                        ),
                      );
                      return NavigationActionPolicy.CANCEL;
                    }
                    return NavigationActionPolicy.ALLOW;
                  }
                  if (!transition.allowed) {
                    if (!leadsToAnotherApp(target)) stop(_loadFailed);
                    return NavigationActionPolicy.CANCEL;
                  }
                  final currentHeaders = (action.request.headers ?? const {})
                      .cast<String, String>();
                  final sanitized = _policy.crossOriginHeaders(currentHeaders);
                  if (sanitized.length != currentHeaders.length) {
                    await controller.loadUrl(
                      urlRequest: URLRequest(
                        url: action.request.url,
                        method: action.request.method,
                        body: action.request.body,
                        headers: sanitized,
                      ),
                    );
                    return NavigationActionPolicy.CANCEL;
                  }
                  return NavigationActionPolicy.ALLOW;
                },
              ),
              if (_loading)
                const Positioned.fill(
                  child: ColoredBox(
                    color: Color(0xAAFFFFFF),
                    child: Center(child: CircularProgressIndicator.adaptive()),
                  ),
                ),
            ],
          ),
  );
}
