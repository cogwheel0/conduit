import 'dart:async';
import 'dart:collection';
import 'dart:io' show Platform;

import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/auth/openwebui_web_sign_in.dart';
import 'package:conduit_core/auth/webview_origin.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_route_refused.dart'
    show alwaysRefusalIn;
import 'package:conduit_core/features/tailscale/services/tailscale_router.dart'
    show TailscaleRefusalReason;
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/navigation/routes.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../platform/tailscale_webview_proxy.dart';
import '../../../platform/webview_cookie_helper.dart';
import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/widgets/conduit_components.dart';
import '../../../shared/widgets/connection_components.dart';
import '../utils/sign_in_attempts.dart';
import '../utils/web_view_load_failure.dart';
import '../../../shared/widgets/platform_ui/platform_ui.dart';
import 'proxy_auth_page.dart';

/// SSO, a trusted header or a sign-in proxy on Open WebUI 0.14.2 and later,
/// through the server's own page: the core asks the server for a sign-in
/// request, this page shows its approval page in a web view whose store is
/// wiped before and after, and hands the navigation the core's rule calls
/// the callback back to the core, which trades its code for a session the
/// app renews. Nothing here reads a token, a cookie or the page's text.
///
/// When a sign-in proxy in front of the server turns the request away, the
/// proxy's own page ([ProxyAuthPage]) opens first, in this page's store, and
/// the sign-in begins again with the cookies it left. They stay in memory
/// until the core has signed in.
class OpenWebUiWebSignInPage extends ConsumerStatefulWidget {
  const OpenWebUiWebSignInPage({
    super.key,
    required this.serverConfig,
    this.onUnsupported,
  });

  /// The account signing in: saved and in use, as the SSO page's is.
  final ServerConfig serverConfig;

  /// Called instead of failing when the core finds the server has no web
  /// sign-in for apps (before 0.14.2): a page opened for a server that had
  /// said no version gives way to the older one.
  final VoidCallback? onUnsupported;

  @override
  ConsumerState<OpenWebUiWebSignInPage> createState() =>
      _OpenWebUiWebSignInPageState();
}

class _OpenWebUiWebSignInPageState
    extends ConsumerState<OpenWebUiWebSignInPage> {
  /// The sign-in the web view shows, once the server made its request.
  _ShownSignIn? _started;
  String? _error;
  bool _loading = true;
  bool _finishing = false;
  final _attempts = SignInAttempts();
  TailscaleWebViewGate? _gate;

  /// The connection the core began this sign-in through: at another address
  /// than the page was opened with once the app moved to it.
  late ServerConfig _server = widget.serverConfig;

  /// Whether this page's window is marked open
  /// ([WebViewCookieHelper.openSignInWindow]).
  bool _windowOpen = false;

  /// Read once: the page still ends its request while it is disposed.
  late final AuthStateManager _manager;
  late final AuthActions _actions;

  @override
  void initState() {
    super.initState();
    _manager = ref.read(authStateManagerProvider.notifier);
    _actions = ref.read(authActionsProvider);
    _tokenAtStart = ref.read(authStateManagerProvider).value?.token;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_start());
    });
  }

  @override
  void dispose() {
    // Its web view is gone: the wipes below may clear the store's mark.
    if (_windowOpen) WebViewCookieHelper.closeSignInWindow();
    _windowOpen = false;
    _leave();
    // The web view is gone now: nothing it fetches lands in the store any
    // more. What it wrote while the page animated away goes too, while this
    // page still owns the store.
    if (_ownsStore) unawaited(_wipeStore());
    _gate?.dispose();
    super.dispose();
  }

  /// The web views' store belongs to the auth page that started last
  /// ([WebViewCookieHelper.claimSignInStore]). This page wipes it when it is
  /// left and again once its web view is gone; a page whose store a newer
  /// one has taken wipes nothing, so the newer one keeps its own.
  Object? _myStore;
  bool get _ownsStore => WebViewCookieHelper.ownsSignInStore(_myStore);

  /// Whether the page was left: from the moment it is popped, while it still
  /// animates away, not only once it is disposed.
  bool get _left => _attempts.left;

  /// Whether [started] is still this page's sign-in: the page mounted, not
  /// left (popped, even while it still animates away), and [started] the
  /// request it shows. Every web view callback answers only then, so a late
  /// one from a left page or an older web view touches nothing.
  bool _isCurrent(_ShownSignIn? started) =>
      mounted && !_left && started != null && identical(_started, started);

  /// Leaving ends the attempt at once: its request, the store (wiped once,
  /// so a page opened during this one's closing animation keeps its own),
  /// and any navigation still to come.
  void _leave() {
    if (_left) return;
    _attempts.leave();
    _endWaitingSignIn();
  }

  /// Ends this page's request, even while its code is being exchanged, and
  /// wipes the web view's store: the server's browser session for it stays
  /// on the server only. Not once it signed in: the router leaving this page
  /// for the app is the sign-in done, and its request is gone already.
  void _endWaitingSignIn() {
    final started = _started;
    final signedIn = _finishing && _signedInSinceStart;
    if (started != null && !signedIn) {
      _manager.cancelOpenWebUiWebSignIn(callbackPrefix: started.callbackPrefix);
    }
    if (_ownsStore) unawaited(_wipeStore());
  }

  /// Whether the store owed an earlier sign-in's clean-up when this page came
  /// to it, and still does; null before it asked.
  bool? _earlierOwed;

  /// Marks the store on disk before a window of this sign-in, the proxy's
  /// included, puts anything in it, so an app that stops while one is open
  /// still purges it. Unmarked (false), nothing may load.
  Future<bool> _markWindow() async {
    if (_windowOpen) return true;
    final opened = await WebViewCookieHelper.openSignInWindow();
    if (opened && !mounted) WebViewCookieHelper.closeSignInWindow();
    _windowOpen = opened && mounted;
    return opened;
  }

  /// Starts the sign-in; with [atProxy], what the proxy's page just left,
  /// goes through it.
  Future<void> _start({OpenWebUiProxySignIn? atProxy}) async {
    // Left (a Retry tapped while the page animates away): nothing starts.
    if (!mounted || _left) return;
    final isCurrent = _attempts.begin();
    _myStore = WebViewCookieHelper.claimSignInStore();
    final previous = _started;
    if (previous != null) {
      _manager.cancelOpenWebUiWebSignIn(
        callbackPrefix: previous.callbackPrefix,
      );
    }
    setState(() {
      _started = null;
      _error = null;
      _loading = true;
      _finishing = false;
    });
    // A fresh store: the sign-in is always the user's own, now.
    if (!isWebViewSupported) return _fail(null);
    final earlier = _earlierOwed ??=
        await WebViewCookieHelper.owesEarlierClear();
    final cleared = await WebViewCookieHelper.ensurePendingLogoutDataCleared(
      wanted: isCurrent,
    );
    if (!mounted || !isCurrent()) return;
    if (!cleared) {
      return _fail(
        earlier || _manager.signOutUnfinished
            ? OpenWebUiWebSignInFailure.signOutUnfinished
            : null,
      );
    }
    _earlierOwed = false;
    final wiped = await _wipeStore();
    if (!mounted || !isCurrent()) return;
    if (!wiped) return _fail(null);
    // The request begun and not yet shown: ended on every way out but one,
    // the web view showing it ([_started] then ends it when left).
    String? begun;
    try {
      final started = await _manager.beginOpenWebUiWebSignIn(
        accountId: _server.id,
        atProxy: atProxy,
        wanted: isCurrent,
      );
      begun = started.callbackPrefix;
      void cancel() => _manager.cancelOpenWebUiWebSignIn(
        callbackPrefix: started.callbackPrefix,
      );
      if (!mounted || !isCurrent()) return cancel();
      final server = started.server;
      if (server.url != _server.url) {
        _gate?.dispose();
        _gate = null;
      }
      _server = server;
      final gate = _gate ??= TailscaleWebViewGate(
        server.url,
        server.tailscaleRouting,
      );
      // A page the Tailscale rule must cover never loads without it.
      final covered = await gate.ready();
      if (!mounted || !isCurrent()) return cancel();
      if (!covered || !await _markWindow()) {
        cancel();
        if (mounted && isCurrent()) {
          _fail(null, why: covered ? null : gate.why(_notFinished));
        }
        return;
      }
      if (!mounted || !isCurrent()) return cancel();
      // The sign-in proxy's session the account already holds, for the
      // server's own address only: its page is not asked for a second time.
      // Refused or expired, the proxy asks, as before.
      await WebViewCookieHelper.setSessionCookies(
        server.url,
        webSignInProxyCookies(server),
      );
      if (!mounted || !isCurrent()) return cancel();
      setState(() => _started = _ShownSignIn(started));
      begun = null;
    } on OpenWebUiWebSignInException catch (error) {
      if (begun != null) {
        _manager.cancelOpenWebUiWebSignIn(callbackPrefix: begun);
      }
      if (!mounted || !isCurrent()) return;
      final onUnsupported = widget.onUnsupported;
      if (error.failure == OpenWebUiWebSignInFailure.unsupported &&
          onUnsupported != null) {
        return onUnsupported();
      }
      // Once for each start: turned away with fresh cookies too, the page
      // says so, and Retry opens the proxy again.
      if (error.server case final server? when atProxy == null) {
        return _signInAtProxy(server, error, isCurrent);
      }
      _fail(error.failure);
    } catch (error) {
      DebugLogger.error(
        'web-sign-in-begin-failed',
        scope: 'auth/web-sign-in',
        data: {'errorType': error.runtimeType.toString()},
      );
      if (begun != null) {
        _manager.cancelOpenWebUiWebSignIn(callbackPrefix: begun);
      }
      if (!mounted || !isCurrent()) return;
      // Asked before the page is, the server is refused for the same list.
      final unread =
          alwaysRefusalIn(error)?.reason ==
          TailscaleRefusalReason.savedServersUnread;
      _fail(null, why: unread ? (l10n) => l10n.savedServersUnread : null);
    }
  }

  /// Opens the sign-in page of the proxy that turned [server]'s request away
  /// over this one, and goes on with what it leaves. Not awaited: a router
  /// refresh leaves a push's future unanswered, so the page answers through
  /// its config.
  Future<void> _signInAtProxy(
    ServerConfig server,
    OpenWebUiWebSignInException refusal,
    bool Function() isCurrent,
  ) async {
    final marked = await _markWindow();
    if (!mounted || !isCurrent()) return;
    if (!marked) return _fail(null);
    unawaited(
      context.pushNamed<ProxyAuthResult>(
        RouteNames.proxyAuth,
        extra: ProxyAuthConfig(
          serverConfig: server,
          storeIsOpeners: true,
          onFinished: (result) {
            if (!mounted || !isCurrent()) return;
            final cookies = result?.cookies ?? const <String, String>{};
            if (result == null || !result.success || cookies.isEmpty) {
              return _fail(OpenWebUiWebSignInFailure.proxySignInRequired);
            }
            unawaited(_start(atProxy: OpenWebUiProxySignIn(refusal, cookies)));
          },
        ),
      ),
    );
  }

  static String _notFinished(AppLocalizations l10n) =>
      l10n.webSignInNotFinished;

  void _fail(OpenWebUiWebSignInFailure? failure, {WhyNotShown? why}) {
    // Left: leaving wiped the store, and a page opened since may own it.
    if (!mounted || _left) return;
    // What still waits in this sign-in touches nothing any more.
    _attempts.callOff();
    final l10n = AppLocalizations.of(context)!;
    // Whatever the window held of the server goes now, not when it is left.
    unawaited(_wipeStore());
    setState(() {
      _started = null;
      _loading = false;
      _finishing = false;
      _error = switch (failure) {
        OpenWebUiWebSignInFailure.disabled => l10n.openWebUiAppSessionsDisabled,
        // Left without a session, or on a page that was no sign-in at all.
        OpenWebUiWebSignInFailure.proxySignInRequired => l10n.proxyAuthFailed,
        OpenWebUiWebSignInFailure.signOutUnfinished =>
          l10n.earlierSignInNotCleared,
        _ => (why ?? _notFinished)(l10n),
      };
    });
  }

  void _stopAt(WhyNotShown why, _ShownSignIn started) {
    if (!_isCurrent(started)) return;
    _manager.cancelOpenWebUiWebSignIn(callbackPrefix: started.callbackPrefix);
    _fail(null, why: why);
  }

  Future<NavigationActionPolicy?> _onNavigation(
    _ShownSignIn started,
    NavigationAction action,
  ) async {
    final url = action.request.url?.toString() ?? '';
    if (!_isCurrent(started)) return NavigationActionPolicy.CANCEL;
    switch (classifyWebSignInNavigation(
      url,
      callbackPrefix: started.callbackPrefix,
      serverUrls: [_server.url],
    )) {
      case WebSignInNavigation.callback:
        unawaited(_complete(url));
        return NavigationActionPolicy.CANCEL;
      case WebSignInNavigation.block:
        DebugLogger.auth(
          'web-sign-in-navigation-blocked',
          scope: 'auth/web-sign-in',
        );
        // The page itself going somewhere the rule refuses (a link, a form,
        // a script or a redirect taking the whole window) leaves the sign-in
        // nowhere to go: it ends, with Retry. A frame inside the page is
        // only stopped; images, scripts and requests are not navigations.
        // A page that shows and asks for another app stays.
        if (action.isForMainFrame &&
            (_loading || !leadsToAnotherApp(action.request.url))) {
          _manager.cancelOpenWebUiWebSignIn(
            callbackPrefix: started.callbackPrefix,
          );
          _fail(null);
        }
        return NavigationActionPolicy.CANCEL;
      case WebSignInNavigation.allow:
        // Not the callback: the web view never loads it.
        final stopped = await _gate!.stops(
          action,
          (why) => _stopAt(why, started),
        );
        return stopped || !_isCurrent(started)
            ? NavigationActionPolicy.CANCEL
            : NavigationActionPolicy.ALLOW;
    }
  }

  Future<void> _complete(String callbackUrl) async {
    if (_finishing || _left) return;
    final isCurrent = _attempts.current;
    setState(() {
      _finishing = true;
      _loading = true;
    });
    OpenWebUiWebSignInFailure? failure;
    var signedIn = false;
    try {
      // Through the app's auth actions, as every sign-in: Open WebUI becomes
      // the backend in use, so the router leaves this page.
      signedIn = await _actions.completeOpenWebUiWebSignIn(callbackUrl);
    } on OpenWebUiWebSignInException catch (error) {
      failure = error.failure;
    } catch (error) {
      DebugLogger.error(
        'web-sign-in-complete-failed',
        scope: 'auth/web-sign-in',
        data: {'errorType': error.runtimeType.toString()},
      );
    }
    // Left meanwhile: leaving wiped the store, and a page opened since owns
    // it now, its proxy cookie included.
    if (!mounted || !isCurrent()) return;
    // The web view's own session is not kept, whatever the outcome.
    await _wipeStore();
    if (!mounted || !isCurrent()) return;
    DebugLogger.auth(
      signedIn ? 'web-sign-in-page-done' : 'web-sign-in-page-not-done',
      scope: 'auth/web-sign-in',
      data: {if (failure != null) 'failure': failure.name},
    );
    // Signed in: the router leaves this page.
    if (!signedIn) _fail(failure);
  }

  static Future<bool> _wipeStore() => WebViewCookieHelper.wipeSignInStore();

  /// Whether auth now holds a session it did not hold when this page
  /// opened: this page's sign-in, done.
  String? _tokenAtStart;
  bool _signedInSinceStart = false;

  @override
  Widget build(BuildContext context) {
    ref.listen(authStateManagerProvider, (_, next) {
      final auth = next.value;
      _signedInSinceStart =
          auth != null &&
          auth.isAuthenticated &&
          auth.token != null &&
          auth.token != _tokenAtStart;
    });
    final l10n = AppLocalizations.of(context)!;
    return PopScope(
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) _leave();
      },
      child: ConnectionWebAuthScaffold(
        title: l10n.sso,
        backLabel: l10n.back,
        onBack: () => context.pop(),
        body: _buildBody(l10n),
      ),
    );
  }

  Widget _buildBody(AppLocalizations l10n) {
    final error = _error;
    if (error != null) return _buildError(l10n, error);
    final started = _started;
    if (started == null) return _buildProgress(l10n.ssoLoadingLogin);
    return Stack(
      children: [
        InAppWebView(
          key: ValueKey<String>(started.callbackPrefix),
          initialUrlRequest: URLRequest(url: WebUri.uri(started.approvalUrl)),
          initialSettings: InAppWebViewSettings(
            javaScriptEnabled: true,
            useShouldOverrideUrlLoading: true,
            javaScriptCanOpenWindowsAutomatically: false,
            supportMultipleWindows: false,
            userAgent: signInWebViewUserAgent(),
          ),
          initialUserScripts: UnmodifiableListView(
            tailscalePageScripts(started.approvalUrl),
          ),
          onReceivedHttpAuthRequest: answerTailscaleProxyChallenge,
          // Each callback answers for this web view's own request only.
          shouldOverrideUrlLoading: (_, action) =>
              _onNavigation(started, action),
          onCreateWindow: (controller, action) async {
            // The server's re-confirmation with a provider opens a pop-up,
            // which this page does not show: the server's page says so.
            DebugLogger.auth(
              'web-sign-in-popup-not-opened',
              scope: 'auth/web-sign-in',
            );
            return false;
          },
          onLoadStart: (controller, url) {
            if (_isCurrent(started) && !_loading) {
              setState(() => _loading = true);
            }
          },
          onLoadStop: (controller, url) {
            if (_isCurrent(started) && !_finishing) {
              setState(() => _loading = false);
            }
          },
          onReceivedError: (controller, request, error) {
            if (!(request.isForMainFrame ?? false)) return;
            DebugLogger.error(
              'web-sign-in-page-error',
              scope: 'auth/web-sign-in',
              data: {
                'origin': webViewOriginForLog(request.url.toString()),
                'errorType': error.type.toString(),
              },
            );
            if (!_isCurrent(started) || _finishing) return;
            // A navigation this page cancelled itself is reported too.
            if (!webViewLoadFailed(request, error)) {
              setState(() => _loading = false);
              return;
            }
            // The page itself did not load (the server or the provider is
            // unreachable): the sign-in ends here, with Retry.
            _manager.cancelOpenWebUiWebSignIn(
              callbackPrefix: started.callbackPrefix,
            );
            _fail(null, why: _gate!.why(_notFinished, at: request.url));
          },
        ),
        if (_loading)
          Positioned.fill(
            child: ColoredBox(
              color: context.conduitTheme.surfaceBackground.withValues(
                alpha: 0.8,
              ),
              child: _buildProgress(
                _finishing ? l10n.ssoAuthenticating : l10n.ssoLoadingLogin,
              ),
            ),
          ),
      ],
    );
  }

  Widget _buildProgress(String label) {
    return Center(
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          const AdaptiveProgressIndicator(),
          const SizedBox(height: Spacing.lg),
          Text(
            label,
            style: context.conduitTheme.bodyMedium?.copyWith(
              color: context.conduitTheme.textSecondary,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildError(AppLocalizations l10n, String message) {
    return Padding(
      padding: const EdgeInsets.all(Spacing.pagePadding),
      child: Center(
        child: SingleChildScrollView(
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Text(
                message,
                style: context.conduitTheme.headingMedium,
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: Spacing.xl),
              ConduitButton(text: l10n.retry, onPressed: () => _start()),
              const SizedBox(height: Spacing.md),
              ConduitButton(
                text: l10n.back,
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

/// The sign-in a web view shows. A class, not the record the core answers
/// with: its identity is what tells this page's own web view from an older
/// one, and a record has none the language promises.
final class _ShownSignIn {
  _ShownSignIn(
    ({Uri approvalUrl, String callbackPrefix, ServerConfig server}) started,
  ) : approvalUrl = started.approvalUrl,
      callbackPrefix = started.callbackPrefix;

  final Uri approvalUrl;
  final String callbackPrefix;
}

/// What a sign-in page's web view calls itself: the phone's own browser, as
/// sign-in sites turn an app's web view away.
String signInWebViewUserAgent() => Platform.isIOS
    ? 'Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) '
          'AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 '
          'Mobile/15E148 Safari/604.1'
    : 'Mozilla/5.0 (Linux; Android 14) AppleWebKit/537.36 '
          '(KHTML, like Gecko) Chrome/120.0.0.0 Mobile Safari/537.36';
