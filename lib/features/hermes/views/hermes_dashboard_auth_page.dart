import 'dart:collection';

import 'package:flutter_inappwebview/flutter_inappwebview.dart';

import '../../../platform/tailscale_webview_proxy.dart';
import 'package:material_ui/material_ui.dart';

import 'package:conduit_core/utils/debug_logger.dart';

import '../../../l10n/app_localizations.dart';
import '../../../shared/widgets/connection_components.dart';

import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/services/hermes_dashboard_webview_rules.dart';

import '../services/hermes_dashboard_cookie_store.dart';
import '../services/hermes_dashboard_webview_policy.dart';

/// Dashboard-owned sign-in. Passwords and identity-provider credentials remain
/// inside the WebView and are never captured by Conduit.
final class HermesDashboardAuthPage extends StatefulWidget {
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
  State<HermesDashboardAuthPage> createState() =>
      _HermesDashboardAuthPageState();
}

final class _HermesDashboardAuthPageState
    extends State<HermesDashboardAuthPage> {
  InAppWebViewController? _controller;
  bool _loading = true;
  bool _leftDashboard = false;
  bool _returnedToDashboard = false;
  bool _checking = false;
  bool _documentStartChecked = false;
  String? _error;
  Set<String>? _cookieBaseline;
  late final int _cookieGeneration;
  late final HermesDashboardWebViewPolicy _policy;
  late final TailscaleWebViewGate _gate;
  bool _gateOpen = false;

  Uri get _root => hermesDashboardRoot(widget.config.baseUrl);

  Uri get _login => hermesDashboardLoginUrl(_root);

  @override
  void initState() {
    super.initState();
    _gate = TailscaleWebViewGate(
      widget.config.baseUrl,
      widget.config.tailscaleRouting,
    );
    _openGate();
    _policy = HermesDashboardWebViewPolicy(
      root: _root,
      accessHeaders: widget.config.accessHeaders,
    );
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
    HermesDashboardCookieStore.snapshot(_root.toString()).then(
      (value) {
        if (mounted) setState(() => _cookieBaseline = value);
      },
      onError: (_, _) {
        if (mounted) setState(() => _cookieBaseline = const {});
      },
    );
  }

  /// A page the Tailscale rule must cover never loads without it: the
  /// failure shows instead, and Refresh asks again.
  void _openGate() {
    _gate.ready().then((ready) {
      if (!mounted) return;
      setState(() {
        _gateOpen = ready;
        _error = ready
            ? null
            : AppLocalizations.of(context)!.hermesDashboardSignInLoadFailed;
      });
    });
  }

  void _stopAt(String host) {
    if (!mounted) return;
    setState(() {
      _error = AppLocalizations.of(context)!.signInNeedsTailscale(host);
      _gateOpen = false;
      _controller = null;
      _leftDashboard = false;
      _returnedToDashboard = false;
    });
  }

  @override
  void dispose() {
    _gate.dispose();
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
        : !_gateOpen && _error != null
        ? () {
            setState(() => _error = null);
            _openGate();
          }
        : _controller == null
        ? null
        : () => _controller!.loadUrl(
            urlRequest: URLRequest(
              url: WebUri(_login.toString()),
              headers: _policy.sameOriginHeaders(null),
            ),
          ),
    body: !_policy.supported
        ? const Center(
            child: Padding(
              padding: EdgeInsets.all(24),
              child: Text(
                'Dashboard sign-in with custom gateway headers is not '
                'supported on this device. Use native PKCE or remove the '
                'headers.',
                textAlign: TextAlign.center,
              ),
            ),
          )
        : !_gateOpen && _error != null
        ? Center(child: Text(_error!))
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
                initialUserScripts: UnmodifiableListView(_policy.userScripts),
                shouldInterceptRequest: (_, request) =>
                    _policy.interceptSubresource(request),
                onWebViewCreated: (controller) => _controller = controller,
                onLoadStart: (_, _) {
                  if (mounted) {
                    setState(() {
                      _loading = true;
                      _error = null;
                    });
                  }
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
                      Navigator.of(this.context).pop(true);
                    }
                  } finally {
                    _checking = false;
                  }
                },
                onReceivedError: (_, request, error) {
                  if (request.isForMainFrame != true || !mounted) return;
                  // The navigation [_stopAt] cancelled.
                  if (!_gateOpen) return;
                  DebugLogger.warning(
                    'webview-load-failed',
                    scope: 'hermes/desktop/auth',
                    data: {'errorType': error.type.toString()},
                  );
                  setState(() {
                    _loading = false;
                    _error = AppLocalizations.of(context)!
                        .hermesDashboardSignInLoadFailed;
                  });
                },
                shouldOverrideUrlLoading: (controller, action) async {
                  if (await _gate.stops(action, _stopAt)) {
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
              if (_error != null)
                Positioned.fill(
                  child: ColoredBox(
                    color: Theme.of(context).colorScheme.surface,
                    child: Center(child: Text(_error!)),
                  ),
                ),
            ],
          ),
  );
}
