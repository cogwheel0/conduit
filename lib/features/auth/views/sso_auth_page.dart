import 'dart:async';
import 'dart:collection';
import 'dart:io' show Platform;

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/foundation.dart' show kIsWeb, visibleForTesting;
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:go_router/go_router.dart';

import '../../../platform/tailscale_webview_proxy.dart';
import '../../../platform/webview_cookie_helper.dart';

import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/auth/webview_origin.dart';
import 'package:conduit_core/models/openwebui_registry.dart'
    show openWebUiServerIdentityUrl;
import 'package:conduit_core/models/server_config.dart';

import 'package:conduit_core/providers/app_providers.dart';

import 'package:conduit_core/utils/debug_logger.dart';

import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/widgets/conduit_components.dart';

import 'package:conduit/l10n/app_localizations.dart';

import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';

import '../../../shared/widgets/connection_components.dart';
import '../utils/sign_in_windows.dart';
import '../utils/sign_in_failure_messages.dart';
import '../utils/web_view_load_failure.dart';

/// Whether an SSO page is allowed to expose cookies or localStorage tokens.
@visibleForTesting
bool isTrustedSsoTokenCaptureUrl({
  required String pageUrl,
  required String serverUrl,
}) => webViewUrlHasTrustedServerOrigin(pageUrl, serverUrl);

@visibleForTesting
bool isExpectedSsoRefreshLoadStart({
  required String startedUrl,
  required String expectedUrl,
}) {
  final started = Uri.tryParse(startedUrl);
  final expected = Uri.tryParse(expectedUrl);
  return started != null &&
      expected != null &&
      started.path == expected.path &&
      webViewUrlHasExactServerOrigin(startedUrl, expectedUrl);
}

/// Reloads a window that is open, once its session is cleared, and holds token
/// capture off until the new page loads. One that ended starts over instead
/// ([SignInWindow.startOver]).
@visibleForTesting
Future<void> refreshSsoAuthWebView<Controller>({
  required Controller controller,
  required Future<void> Function(
    Controller controller,
    void Function() releaseSessionReset,
  )
  reload,
  required void Function(bool inProgress) setSessionResetInProgress,
}) async {
  // This callback is intentionally synchronous before the first await. Token
  // capture callbacks from the outgoing document must be fenced before cookie
  // clearing begins, and remain fenced until replacement loading has started.
  setSessionResetInProgress(true);
  var resetReleased = false;
  void releaseSessionReset() {
    if (resetReleased) return;
    resetReleased = true;
    setSessionResetInProgress(false);
  }

  try {
    await reload(controller, releaseSessionReset);
  } catch (_) {
    releaseSessionReset();
    rethrow;
  }
}

@visibleForTesting
Future<bool> prepareFreshSsoWebViewSession({
  bool Function()? wanted,
  Future<bool> Function({bool Function()? wanted}) clearCookies =
      WebViewCookieHelper.clearCookies,
  Future<bool> Function({bool Function()? wanted}) clearWebsiteData =
      WebViewCookieHelper.clearWebsiteData,
}) async {
  final cookiesCleared = await clearCookies(wanted: wanted);
  final websiteDataCleared = await clearWebsiteData(wanted: wanted);
  return cookiesCleared && websiteDataCleared;
}

/// Claims a new refresh generation unless token handling already owns the flow.
@visibleForTesting
int? nextSsoAuthRefreshGeneration({
  required bool tokenCaptureStarted,
  required bool sessionResetInProgress,
  required int currentGeneration,
}) => tokenCaptureStarted || sessionResetInProgress
    ? null
    : currentGeneration + 1;

/// SSO Authentication page that uses a WebView to handle OAuth/OIDC flows.
///
/// This page loads the Open-WebUI `/auth` page in a WebView, allowing users
/// to authenticate via configured OAuth providers (Google, Microsoft, GitHub,
/// OIDC, etc.). After successful authentication, the JWT token is captured
/// from cookies or localStorage and used to authenticate in Conduit.
class SsoAuthPage extends StatelessWidget {
  final ServerConfig? serverConfig;

  const SsoAuthPage({super.key, this.serverConfig});

  @override
  Widget build(BuildContext context) => SignInWindows(
    builder: (window) => _SsoWindow(window: window, serverConfig: serverConfig),
  );
}

class _SsoWindow extends ConsumerStatefulWidget {
  const _SsoWindow({required this.window, required this.serverConfig});

  final SignInWindow window;
  final ServerConfig? serverConfig;

  @override
  ConsumerState<_SsoWindow> createState() => _SsoWindowState();
}

class _SsoWindowState extends ConsumerState<_SsoWindow>
    with SignInWindowState<_SsoWindow> {
  @override
  SignInWindow get window => widget.window;

  InAppWebViewController? _controller;
  bool _tokenCaptured = false;

  /// Whether the web view is shown: made ready until then.
  bool _showing = false;

  /// Whether the window shown is loading, or its token in use.
  bool _isLoading = true;

  /// The account this start signs in to, read once its clean-up is done: the
  /// window opens its address, and the token is checked against it.
  ServerConfig? _account;
  String? get _serverUrl => _account?.url;
  int _captureAttemptId = 0; // Used to cancel stale retry sequences
  bool _sessionResetInProgress = false;
  String? _expectedReplacementLoadUrl;
  VoidCallback? _releasePendingSessionReset;
  TailscaleWebViewGate? _gate;

  @override
  void initState() {
    super.initState();
    if (window.stopped != null) return;
    // A sign-in window still closing wipes nothing of this page's.
    WebViewCookieHelper.claimSignInStore();
    // Defer initialization to after first frame to ensure context is ready
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _initializeWebView();
    });
  }

  @override
  void dispose() {
    _gate?.dispose();
    super.dispose();
  }

  Future<void> _initializeWebView() async {
    // Check platform support first - auth WebViews are mobile-only here.
    if (!isWebViewSupported) {
      return stop((l10n) => l10n.ssoPlatformNotSupported);
    }

    final ServerConfig? account;
    try {
      // As long as every other sign-in waits for the two together.
      account = await _readAccount().timeout(const Duration(seconds: 15));
    } catch (_) {
      if (!mounted) return;
      DebugLogger.warning('sso-account-not-ready', scope: 'auth/sso');
      final auth = ref.read(authStateManagerProvider.notifier);
      // A failed read is kept: Retry reads the saved accounts again.
      ref
        ..invalidate(serverConfigsProvider)
        ..invalidate(activeServerProvider);
      return stop(
        (l10n) => auth.signOutUnfinished
            ? l10n.earlierSignInNotCleared
            : l10n.ssoAuthFailed,
      );
    }
    if (!mounted) return;

    if (account == null) {
      return stop((l10n) => l10n.serverAddressUnavailable);
    }

    _account = account;
    final gate = _gate = TailscaleWebViewGate(
      account.url,
      account.tailscaleRouting,
    );

    DebugLogger.auth(
      'Initializing SSO WebView for ${webViewOriginForLog(_serverUrl)}',
      scope: 'auth/sso',
    );

    // A logout purge asked for while an earlier try waited is waited for too.
    final webViewDataReady =
        await WebViewCookieHelper.ensurePendingLogoutDataCleared(
          wanted: () => mounted,
        );
    if (!mounted) return;
    if (!webViewDataReady) {
      return stop((l10n) => l10n.earlierSignInNotCleared);
    }

    // Clear cookies before loading to ensure a fresh identity boundary. A real
    // platform failure blocks this WebView; an already-empty store verifies as
    // success in WebViewCookieHelper.
    final cookiesCleared = await prepareFreshSsoWebViewSession(
      wanted: () => mounted,
    );
    if (!mounted) return;
    // A page the Tailscale rule must cover never loads without it.
    final ready = cookiesCleared && await gate.ready();

    if (!mounted) return;
    if (!ready) {
      String failed(AppLocalizations l10n) => l10n.ssoAuthFailed;
      return stop(cookiesCleared ? gate.why(failed) : failed);
    }

    setState(() => _showing = true);
  }

  /// The account to sign in to, as it is now. First finishes a sign-out this
  /// device couldn't, which takes the account's old proxy cookie: the token
  /// the window brings back comes too late to clear anything for. Only while
  /// the page's account is the one in use; once it isn't, the page keeps it as
  /// it was opened with, and its token is refused.
  Future<ServerConfig?> _readAccount() async {
    final auth = ref.read(authStateManagerProvider.notifier);
    final opened = widget.serverConfig;
    final before = await ref.read(activeServerProvider.future);
    final id = opened?.id ?? before?.id;
    if (before == null || before.id != id) return opened;
    if (!mounted || !auth.signOutUnfinished) return before;
    await auth.finishUnfinishedSignOut(wanted: () => mounted);
    if (!mounted) return null;
    final after = await ref.read(activeServerProvider.future);
    return after?.id == id ? after : opened;
  }

  Future<void> _loadInitialAuthPage(InAppWebViewController controller) async {
    final serverUrl = _serverUrl;
    if (serverUrl == null) {
      return;
    }

    try {
      await controller.loadUrl(
        urlRequest: URLRequest(url: WebUri('$serverUrl/auth')),
      );
    } catch (error, stackTrace) {
      DebugLogger.error(
        'sso-webview-initial-load-failed',
        scope: 'auth/sso',
        error: error,
        stackTrace: stackTrace,
      );
      stop((l10n) => l10n.ssoAuthFailed);
    }
  }

  String _buildUserAgent() {
    // Use a standard mobile browser user agent to ensure OAuth providers work correctly
    // Note: auth WebViews are only enabled on iOS and Android here.
    if (!kIsWeb && Platform.isIOS) {
      return 'Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) '
          'AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1';
    } else {
      // Android (or fallback) - use mobile Chrome
      return 'Mozilla/5.0 (Linux; Android 14) '
          'AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Mobile Safari/537.36';
    }
  }

  void _onPageStarted(String url) {
    if (!mounted) return;
    DebugLogger.auth(
      'SSO page started: ${webViewOriginForLog(url)}',
      scope: 'auth/sso',
    );
    final expectedUrl = _expectedReplacementLoadUrl;
    if (expectedUrl != null &&
        isExpectedSsoRefreshLoadStart(
          startedUrl: url,
          expectedUrl: expectedUrl,
        )) {
      _cancelPendingSessionReset();
    }
    // Increment attempt ID to cancel any in-progress retry sequences
    _captureAttemptId++;
    setState(() => _isLoading = true);
  }

  /// Called when URL changes (may catch changes that onPageFinished misses)
  Future<void> _onUrlChange(WebUri? url) async {
    final urlText = url?.toString();
    if (urlText == null || urlText.isEmpty) return;
    DebugLogger.auth(
      'SSO URL changed: ${webViewOriginForLog(urlText)}',
      scope: 'auth/sso',
    );

    // Try to capture token on URL change as well
    if (!mounted || _tokenCaptured || _sessionResetInProgress) return;

    final serverUrl = _serverUrl;
    if (serverUrl == null) return;
    if (!isTrustedSsoTokenCaptureUrl(pageUrl: urlText, serverUrl: serverUrl)) {
      return;
    }

    final uri = Uri.parse(urlText);

    // Attempt single token capture (no retry) - onPageFinished will handle retries
    // This provides fast capture when URL changes, while onPageFinished
    // provides the retry mechanism as a fallback
    await _attemptTokenCapture(uri, attemptId: _captureAttemptId);
  }

  Future<void> _onPageFinished(String url) async {
    if (!mounted) return;
    DebugLogger.auth(
      'SSO page finished: ${webViewOriginForLog(url)}',
      scope: 'auth/sso',
    );

    if (_sessionResetInProgress) return;

    setState(() => _isLoading = false);

    if (_tokenCaptured) return;

    final uri = Uri.parse(url);

    // Check for error parameter (OAuth failures redirect with ?error=...)
    final error = uri.queryParameters['error'];
    if (error != null && error.isNotEmpty) {
      DebugLogger.auth(
        'SSO callback reported an OAuth error',
        scope: 'auth/sso',
      );
      return stop((_) => serverReasonText(error));
    }

    // Check if this is a page on our server where a token might be present
    // After OAuth, Open-WebUI may redirect to:
    // - /auth (login page with token in cookie)
    // - / (root/chat page after successful auth)
    // - /api/v1/auths/callback/* (OAuth callback that sets the token)
    // We should check for tokens on any page on our server after OAuth completes
    final serverUrl = _serverUrl;
    if (serverUrl == null) return;

    if (!isTrustedSsoTokenCaptureUrl(pageUrl: url, serverUrl: serverUrl)) {
      return;
    }

    // Skip external OAuth provider pages (they won't have our token)
    // Only check pages that could have the token set
    final isAuthRelatedPath =
        uri.path == '/' ||
        uri.path.endsWith('/auth') ||
        uri.path.contains('/callback') ||
        uri.path.contains('/oauth');

    if (!isAuthRelatedPath) {
      // For other pages on our server (like /chat), still try to capture
      // the token since the user might have been redirected there after auth
      DebugLogger.auth(
        'Checking for token on configured server page',
        scope: 'auth/sso',
      );
    }

    // Wait a moment for the frontend to persist the token
    // The OAuth callback sets the cookie, then redirects to /auth or /,
    // where the frontend reads the cookie and stores it in localStorage
    final attemptId = _captureAttemptId;
    await _attemptTokenCaptureWithRetry(uri, attemptId: attemptId);
  }

  /// Attempt token capture with retries to handle timing issues.
  ///
  /// The Open-WebUI frontend needs a moment to read the token cookie
  /// and store it in localStorage after the OAuth redirect.
  ///
  /// [attemptId] is used to cancel this retry sequence if a new page load starts.
  Future<void> _attemptTokenCaptureWithRetry(
    Uri uri, {
    required int attemptId,
    int maxAttempts = 3,
  }) async {
    for (int attempt = 0; attempt < maxAttempts; attempt++) {
      // Cancel if token captured, widget disposed, or a new page load started
      if (_tokenCaptured ||
          _sessionResetInProgress ||
          !mounted ||
          attemptId != _captureAttemptId) {
        return;
      }

      // Small delay to let frontend persist token (except on first attempt)
      if (attempt > 0) {
        await Future.delayed(const Duration(milliseconds: 500));
        // Re-check after delay in case state changed
        if (_tokenCaptured ||
            _sessionResetInProgress ||
            !mounted ||
            attemptId != _captureAttemptId) {
          return;
        }
      }

      final found = await _attemptTokenCapture(uri, attemptId: attemptId);
      if (found) return;
    }

    // After all attempts, token not found - user may still be in auth flow
    // Only log if this is still the current attempt sequence
    if (!_sessionResetInProgress && attemptId == _captureAttemptId) {
      DebugLogger.auth(
        'No token found after $maxAttempts attempts, user may still be authenticating',
        scope: 'auth/sso',
      );
    }
  }

  /// Attempts to capture the authentication token from cookies or localStorage.
  ///
  /// Returns true if a token was found and handled, false otherwise.
  /// [attemptId] is checked to abort if a new page load started.
  Future<bool> _attemptTokenCapture(Uri uri, {required int attemptId}) async {
    final controller = _controller;
    final serverUrl = _serverUrl;
    if (controller == null ||
        serverUrl == null ||
        !mounted ||
        _sessionResetInProgress) {
      return false;
    }

    // Abort if a new page load started
    if (attemptId != _captureAttemptId) return false;
    if (!isTrustedSsoTokenCaptureUrl(
          pageUrl: uri.toString(),
          serverUrl: serverUrl,
        ) ||
        !await _captureAttemptOwnsTrustedOrigin(attemptId)) {
      return false;
    }

    // Strategy 1: Check token cookie via JavaScript
    // Open-WebUI sets the token cookie with httponly=False, so it's accessible
    try {
      final cookieResult = await controller.evaluateJavascript(
        source:
            '(function() {'
            '  var cookies = document.cookie.split(";");'
            '  for (var i = 0; i < cookies.length; i++) {'
            '    var cookie = cookies[i].trim();'
            '    if (cookie.startsWith("token=")) {'
            '      return cookie.substring(6);'
            '    }'
            '  }'
            '  return "";'
            '})()',
      );

      // Abort if widget disposed or new page load started
      if (!await _captureAttemptOwnsTrustedOrigin(attemptId)) {
        return false;
      }

      String tokenValue = _cleanJsString(cookieResult.toString());
      if (_isValidJwtFormat(tokenValue)) {
        DebugLogger.auth('Found valid token in cookie', scope: 'auth/sso');
        await _handleToken(tokenValue);
        return true;
      }
    } catch (e) {
      // Expected during page load - token may not be accessible yet
      DebugLogger.log(
        'Cookie read failed during auth flow',
        scope: 'auth/sso',
        data: {'errorType': e.runtimeType.toString()},
      );
    }

    // Abort if widget disposed or new page load started
    if (!await _captureAttemptOwnsTrustedOrigin(attemptId)) {
      return false;
    }

    // Strategy 2: Check localStorage (fallback - frontend sets this)
    try {
      final result = await controller.evaluateJavascript(
        source: 'localStorage.getItem("token")',
      );

      // Abort if widget disposed or new page load started
      if (!await _captureAttemptOwnsTrustedOrigin(attemptId)) {
        return false;
      }

      String tokenValue = _cleanJsString(result.toString());
      if (_isValidJwtFormat(tokenValue)) {
        DebugLogger.auth(
          'Found valid token in localStorage',
          scope: 'auth/sso',
        );
        await _handleToken(tokenValue);
        return true;
      }
    } catch (e) {
      // Expected during page load - token may not be accessible yet
      DebugLogger.log(
        'localStorage read failed during auth flow',
        scope: 'auth/sso',
        data: {'errorType': e.runtimeType.toString()},
      );
    }

    return false;
  }

  Future<bool> _captureAttemptOwnsTrustedOrigin(int attemptId) async {
    if (!mounted || _sessionResetInProgress || attemptId != _captureAttemptId) {
      return false;
    }
    final isTrusted = await _isControllerOnTrustedOrigin();
    return isTrusted &&
        mounted &&
        !_sessionResetInProgress &&
        attemptId == _captureAttemptId;
  }

  Future<bool> _isControllerOnTrustedOrigin() async {
    final controller = _controller;
    final serverUrl = _serverUrl;
    if (controller == null || serverUrl == null || !mounted) return false;

    try {
      final currentUrl = await controller.getUrl();
      return currentUrl != null &&
          isTrustedSsoTokenCaptureUrl(
            pageUrl: currentUrl.toString(),
            serverUrl: serverUrl,
          );
    } catch (error) {
      DebugLogger.log(
        'Unable to verify SSO WebView origin before token capture',
        scope: 'auth/sso',
        data: {'errorType': error.runtimeType.toString()},
      );
      return false;
    }
  }

  /// Clean JavaScript string result by removing surrounding quotes
  String _cleanJsString(String value) {
    if (value.startsWith('"') && value.endsWith('"')) {
      return value.substring(1, value.length - 1);
    }
    return value;
  }

  /// Check if a string looks like a valid JWT token.
  ///
  /// JWT tokens have 3 dot-separated segments and are typically 100+ chars.
  /// This filters out invalid values like 'null', 'undefined', empty strings,
  /// or placeholder values that might be in localStorage before OAuth completes.
  bool _isValidJwtFormat(String value) {
    if (value.isEmpty) return false;
    final trimmed = value.trim();
    // Filter out common invalid values
    if (trimmed == 'null' ||
        trimmed == 'undefined' ||
        trimmed == 'false' ||
        trimmed == 'true') {
      return false;
    }
    // JWT must have 3 segments and be reasonably long
    final segments = trimmed.split('.');
    return segments.length == 3 && trimmed.length >= 50;
  }

  /// Whether the account is reached at another address than the window's: the
  /// window's token is that address's, and goes to no other. Not known in
  /// time, the sign-in itself refuses it.
  Future<bool> _accountMoved() async {
    final now = await ref
        .read(activeServerProvider.future)
        .timeout(const Duration(seconds: 5))
        .then<ServerConfig?>((now) => now, onError: (Object _) => null);
    return now != null &&
        now.id == _account?.id &&
        openWebUiServerIdentityUrl(now.url) !=
            openWebUiServerIdentityUrl(_account!.url);
  }

  Future<void> _handleToken(String token) async {
    if (_tokenCaptured || !mounted) return;
    if (_sessionResetInProgress) return;

    final trimmedToken = token.trim();
    DebugLogger.auth('Handling captured SSO token', scope: 'auth/sso');
    _tokenCaptured = true;

    setState(() => _isLoading = true);

    try {
      final moved = await _accountMoved();
      if (!mounted) return;
      if (moved) {
        // A start finishes a sign-out: not one begun since, for a window's
        // token. Retry does.
        if (ref.read(authStateManagerProvider.notifier).signOutUnfinished) {
          return stop((l10n) => l10n.ssoAuthFailed);
        }
        return window.startOver();
      }
      final authActions = ref.read(authActionsProvider);
      final success = await authActions.loginWithApiKey(
        trimmedToken,
        rememberCredentials: true,
        authType: 'sso', // Mark as SSO-obtained token for traceability
        expectedServerConfig: _account,
        // A window stopped meanwhile signs nobody in. One left does not count:
        // the router takes the page away as the sign-in is shown.
        canCommit: () => !window.replaced,
      );

      if (!mounted) return;

      if (success) {
        DebugLogger.auth('SSO login successful', scope: 'auth/sso');
        // Navigation is handled automatically by the router when auth state
        // changes to authenticated. The router redirect will navigate to chat.
        // We don't need to call context.go() here - it can cause race conditions.
      } else {
        stop((l10n) => l10n.ssoAuthFailed);
      }
    } catch (e) {
      DebugLogger.error(
        'sso-token-handling-failed',
        scope: 'auth/sso',
        data: {'errorType': e.runtimeType.toString()},
      );
      stop((l10n) => signInFailureMessage(l10n, e) ?? l10n.ssoAuthFailed);
    }
  }

  void _onWebResourceError(WebResourceRequest request, WebResourceError error) {
    DebugLogger.error(
      'sso-webview-error',
      scope: 'auth/sso',
      data: {
        'origin': webViewOriginForLog(request.url.toString()),
        'errorType': error.type.toString(),
      },
    );

    if (!mounted) return;
    // The page a refresh is about to replace, while the store is cleared.
    if (_sessionResetInProgress && _expectedReplacementLoadUrl == null) return;
    // The page before it stays, and can be used.
    if (webViewLoadInterrupted(request, error) && !_tokenCaptured) {
      return setState(() => _isLoading = false);
    }
    if (!webViewLoadFailed(request, error)) return;
    stop(_gate!.why((l10n) => l10n.pleaseCheckConnection, at: request.url));
  }

  Future<NavigationActionPolicy?> _onNavigationRequest(
    InAppWebViewController controller,
    NavigationAction request,
  ) async {
    final url = request.request.url;
    DebugLogger.auth(
      'SSO navigation request: ${webViewOriginForLog(url?.toString())}',
      scope: 'auth/sso',
    );
    if (leadsToAnotherApp(url)) return NavigationActionPolicy.CANCEL;
    final stopped = await _gate?.stops(request, stop);
    if (stopped != false || !mounted) return NavigationActionPolicy.CANCEL;

    // Allow all other navigation - OAuth flows require redirects to external
    // identity providers and back. Credential reads are separately bound to
    // the configured Open WebUI scheme, host, and effective port.
    //
    // We log only the origin for debugging but don't restrict navigation since:
    // 1. OAuth providers may use various redirect URLs
    // 2. The user initiated this flow intentionally
    // 3. Token capture only happens on the configured server origin
    return NavigationActionPolicy.ALLOW;
  }

  Future<void> _refresh() async {
    if (!mounted) return;
    final refreshGeneration = nextSsoAuthRefreshGeneration(
      tokenCaptureStarted: _tokenCaptured,
      sessionResetInProgress: _sessionResetInProgress,
      currentGeneration: _captureAttemptId,
    );
    if (refreshGeneration == null) return;

    // Fence cookie/localStorage reads synchronously, before cookie clearing or
    // WebView initialization yields. Stale captures cannot resume into the new
    // sign-in session after either await below.
    _captureAttemptId = refreshGeneration;

    try {
      await refreshSsoAuthWebView<InAppWebViewController>(
        controller: _controller!,
        setSessionResetInProgress: (inProgress) {
          _sessionResetInProgress = inProgress;
        },
        reload: (controller, releaseSessionReset) async {
          final serverUrl = _serverUrl;
          if (serverUrl == null || !mounted) {
            releaseSessionReset();
            return;
          }

          setState(() {
            _isLoading = true;
            _tokenCaptured = false;
          });

          final cookiesCleared = await prepareFreshSsoWebViewSession(
            wanted: () => mounted,
          );
          if (!mounted) return;
          if (!cookiesCleared) {
            return stop((l10n) => l10n.ssoAuthFailed);
          }

          final replacementUrl = '$serverUrl/auth';
          _expectedReplacementLoadUrl = replacementUrl;
          _releasePendingSessionReset = releaseSessionReset;
          try {
            await controller.loadUrl(
              urlRequest: URLRequest(url: WebUri(replacementUrl)),
            );
          } catch (_) {
            _cancelPendingSessionReset();
            rethrow;
          }
        },
      );
    } catch (error, stackTrace) {
      // The helper releases its reset lease on every failure path. Clear the
      // page-owned callback as well so a failed load can neither strand the
      // refresh fence nor leave the loading overlay permanently visible.
      _cancelPendingSessionReset();
      DebugLogger.error(
        'sso-webview-refresh-load-failed',
        scope: 'auth/sso',
        error: error,
        stackTrace: stackTrace,
      );
      stop((l10n) => l10n.ssoAuthFailed);
    }
  }

  void _cancelPendingSessionReset() {
    final release = _releasePendingSessionReset;
    _releasePendingSessionReset = null;
    _expectedReplacementLoadUrl = null;
    release?.call();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;

    return ConnectionWebAuthScaffold(
      title: l10n.sso,
      backLabel: l10n.back,
      onBack: () => context.pop(),
      onRefresh: _controller == null ? null : _refresh,
      body: _buildBody(l10n),
    );
  }

  Widget _buildBody(AppLocalizations l10n) {
    if (window.stopped case final why?) {
      return _buildErrorState(l10n, why);
    }

    // Guard against rendering WebView on unsupported platforms.
    if (!_showing || !isWebViewSupported) {
      return _buildLoadingState(l10n);
    }

    return Stack(
      children: [
        InAppWebView(
          key: ValueKey<String?>(_serverUrl),
          initialSettings: InAppWebViewSettings(
            javaScriptEnabled: true,
            useShouldOverrideUrlLoading: true,
            userAgent: _buildUserAgent(),
          ),
          initialUserScripts: UnmodifiableListView(
            tailscalePageScripts(Uri.tryParse(_serverUrl ?? '')),
          ),
          onReceivedHttpAuthRequest: answerTailscaleProxyChallenge,
          onWebViewCreated: (controller) {
            if (mounted) {
              setState(() {
                _controller = controller;
              });
            } else {
              _controller = controller;
            }
            unawaited(_loadInitialAuthPage(controller));
          },
          onLoadStart: (controller, url) {
            _onPageStarted(url?.toString() ?? '');
          },
          onLoadStop: (controller, url) async {
            final urlText = url?.toString();
            if (urlText == null || urlText.isEmpty) {
              return;
            }
            await _onPageFinished(urlText);
          },
          onReceivedError: (controller, request, error) {
            _onWebResourceError(request, error);
          },
          onUpdateVisitedHistory: (controller, url, _) async {
            await _onUrlChange(url);
          },
          shouldOverrideUrlLoading: _onNavigationRequest,
        ),
        if (_isLoading) _buildLoadingOverlay(l10n),
      ],
    );
  }

  Widget _buildLoadingState(AppLocalizations l10n) {
    return Center(
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          const CircularProgressIndicator.adaptive(),
          const SizedBox(height: Spacing.lg),
          Text(
            l10n.ssoLoadingLogin,
            style: context.conduitTheme.bodyMedium?.copyWith(
              color: context.conduitTheme.textSecondary,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildLoadingOverlay(AppLocalizations l10n) {
    return Positioned.fill(
      child: Container(
        color: context.conduitTheme.surfaceBackground.withValues(alpha: 0.8),
        child: Center(
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              const CircularProgressIndicator.adaptive(),
              const SizedBox(height: Spacing.lg),
              Text(
                _tokenCaptured ? l10n.ssoAuthenticating : l10n.ssoLoadingLogin,
                style: context.conduitTheme.bodyMedium?.copyWith(
                  color: context.conduitTheme.textSecondary,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildErrorState(AppLocalizations l10n, String why) {
    return Padding(
      padding: const EdgeInsets.all(Spacing.pagePadding),
      child: Center(
        child: SingleChildScrollView(
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(
                Platform.isIOS
                    ? CupertinoIcons.exclamationmark_circle
                    : Icons.error_outline,
                size: IconSize.xxl,
                color: context.conduitTheme.error,
              ),
              const SizedBox(height: Spacing.lg),
              Text(
                l10n.ssoAuthFailed,
                style: context.conduitTheme.headingMedium,
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: Spacing.sm),
              Text(
                why,
                style: context.conduitTheme.bodyMedium?.copyWith(
                  color: context.conduitTheme.textSecondary,
                ),
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: Spacing.xl),
              ConduitButton(
                text: l10n.retry,
                icon: Platform.isIOS ? CupertinoIcons.refresh : Icons.refresh,
                onPressed: window.startOver,
              ),
              const SizedBox(height: Spacing.md),
              ConduitButton(
                text: l10n.back,
                icon: Platform.isIOS ? CupertinoIcons.back : Icons.arrow_back,
                onPressed: () => context.pop(),
                isSecondary: true,
              ),
            ],
          ),
        ),
      ),
    );
  }
}
