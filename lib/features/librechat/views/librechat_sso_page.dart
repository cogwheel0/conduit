import 'dart:collection';

export 'package:conduit_core/features/librechat/services/librechat_sso.dart';

import 'dart:async';
import 'dart:io' show Platform;

import 'package:conduit_core/features/librechat/models/librechat_cookies.dart';
import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/features/librechat/models/librechat_server_info.dart';
import 'package:conduit_core/features/librechat/services/librechat_sso.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:flutter/foundation.dart' show kIsWeb, visibleForTesting;
import 'package:flutter/widgets.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';

import '../../../platform/tailscale_webview_proxy.dart';

import '../../../core/auth/native_cookie_manager.dart';
import '../../../l10n/app_localizations.dart';
import '../../../platform/webview_cookie_helper.dart';
import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/widgets/conduit_components.dart';
import '../../../shared/widgets/connection_components.dart';
import '../../../shared/widgets/platform_ui/platform_ui.dart';
import '../../auth/utils/sign_in_windows.dart';
import '../../auth/utils/web_view_load_failure.dart';

/// Signs in to a LibreChat server through one of its single sign-on
/// providers in a web view. Pops with the session's cookies, or null when it
/// did not finish.
class LibreChatSsoPage extends StatelessWidget {
  const LibreChatSsoPage({
    super.key,
    required this.server,
    required this.info,
    required this.provider,
    @visibleForTesting this.prepareSession,
  });

  final LibreChatServer server;
  final LibreChatServerInfo info;
  final LibreChatSsoProvider provider;

  /// Clears the web view's cookies and website data, reporting whether both
  /// were cleared. Defaults to the platform's.
  final Future<bool> Function()? prepareSession;

  /// Opens the page and returns the harvested cookies, or null.
  static Future<LibreChatCookies?> open(
    BuildContext context, {
    required LibreChatServer server,
    required LibreChatServerInfo info,
    required LibreChatSsoProvider provider,
  }) => Navigator.of(context).push<LibreChatCookies>(
    PageRouteBuilder<LibreChatCookies>(
      pageBuilder: (_, _, _) =>
          LibreChatSsoPage(server: server, info: info, provider: provider),
    ),
  );

  @override
  Widget build(BuildContext context) =>
      SignInWindows(builder: (window) => _LibreChatSsoWindow(window, this));
}

class _LibreChatSsoWindow extends StatefulWidget {
  const _LibreChatSsoWindow(this.window, this.page);

  final SignInWindow window;
  final LibreChatSsoPage page;

  @override
  State<_LibreChatSsoWindow> createState() => _LibreChatSsoWindowState();
}

class _LibreChatSsoWindowState extends State<_LibreChatSsoWindow>
    with SignInWindowState<_LibreChatSsoWindow> {
  @override
  SignInWindow get window => widget.window;

  bool _ready = false;
  bool _finishing = false;
  bool _loading = true;

  /// LibreChat's OAuth callback has loaded: the next page of LibreChat's is
  /// where the sign-in finished.
  bool _providerReturned = false;

  late final Uri _base = libreChatSsoBase(
    widget.page.server.baseUrl,
    widget.page.info.serverDomain,
  );

  late final Uri _start = Uri.parse('$_base${widget.page.provider.path}');

  late final List<Uri> _origins = [_base];

  TailscaleWebViewGate? _gate;

  @override
  void initState() {
    super.initState();
    if (window.stopped == null) unawaited(_prepare());
  }

  @override
  void dispose() {
    _gate?.dispose();
    super.dispose();
  }

  /// A fresh web session, so no earlier sign-in's cookies are taken. When it
  /// cannot be had, the page stays closed: an earlier user's session could
  /// otherwise sign this one in.
  Future<void> _prepare() async {
    final gate = _gate = TailscaleWebViewGate(
      widget.page.server.baseUrl,
      widget.page.server.tailscaleRouting,
    );
    final cleared = await (widget.page.prepareSession ?? _clearWebSession)();
    if (!cleared) {
      DebugLogger.warning(
        'librechat-sso-cleanup-failed',
        scope: 'librechat/sso',
      );
    }
    // A page the Tailscale rule must cover never loads without it.
    final ready = cleared && await gate.ready();
    if (!mounted) return;
    if (!ready) {
      String failed(AppLocalizations l10n) => l10n.ssoAuthFailed;
      return stop(cleared ? gate.why(failed) : failed);
    }
    setState(() => _ready = true);
  }

  /// What an account signed out of left there is settled with it.
  static Future<bool> _clearWebSession() =>
      WebViewCookieHelper.wipeSignInStore();

  Future<NavigationActionPolicy?> _onNavigation(
    InAppWebViewController controller,
    NavigationAction action,
  ) async {
    final url = action.request.url;
    if (leadsToAnotherApp(url)) return NavigationActionPolicy.CANCEL;
    final stopped = await _gate?.stops(action, (why) {
      if (!_finishing) stop(why);
    });
    if (stopped != false || !mounted) return NavigationActionPolicy.CANCEL;
    if (url == null || _finishing) return NavigationActionPolicy.ALLOW;
    switch (libreChatSsoNavigation(url, serverOrigins: _origins)) {
      case LibreChatSsoNavigation.allow:
        return NavigationActionPolicy.ALLOW;
      case LibreChatSsoNavigation.providerReturned:
        _providerReturned = true;
        return NavigationActionPolicy.ALLOW;
      case LibreChatSsoNavigation.appPage:
        return await _finishIfSignedIn() || !mounted
            ? NavigationActionPolicy.CANCEL
            : NavigationActionPolicy.ALLOW;
      case LibreChatSsoNavigation.fail:
        _close(null);
        return NavigationActionPolicy.CANCEL;
    }
  }

  /// A redirect a platform did not offer for interception still lands here
  /// as it starts loading.
  void _onLoadStart(InAppWebViewController controller, WebUri? url) {
    if (url == null || _finishing || !mounted) return;
    switch (libreChatSsoNavigation(url, serverOrigins: _origins)) {
      case LibreChatSsoNavigation.allow:
        return;
      case LibreChatSsoNavigation.providerReturned:
        _providerReturned = true;
      case LibreChatSsoNavigation.appPage:
        unawaited(() async {
          if (await _finishIfSignedIn()) await controller.stopLoading();
        }());
      case LibreChatSsoNavigation.fail:
        unawaited(controller.stopLoading());
        _close(null);
    }
  }

  /// At a page of LibreChat's: finishes when the sign-in did, which is once
  /// the provider returned through LibreChat's callback, or once a session
  /// is there (a platform may not show the callback). Returns whether it
  /// finished.
  Future<bool> _finishIfSignedIn() async {
    final providerReturned = _providerReturned;
    final cookies = await _sessionCookies();
    if (_finishing) return true;
    // Over while the cookies were read (stopped, or left): the web view's
    // cookies may be a later sign-in's by now, and are not this window's to
    // clear.
    if (!_open) return false;
    if (!providerReturned && !cookies.hasRefreshToken) return false;
    _finishing = true;
    DebugLogger.auth('librechat-sso-finished', scope: 'librechat/sso');
    // The app keeps the session from here on; the web view forgets it. A
    // failed clear leaves it for the next sign-in's fresh start, which does
    // not open over it.
    if (!await WebViewCookieHelper.clearCookies()) {
      DebugLogger.warning('librechat-sso-clear-failed', scope: 'librechat/sso');
    }
    _close(cookies.hasRefreshToken ? cookies : null);
    return true;
  }

  Future<LibreChatCookies> _sessionCookies() async => libreChatCookiesFrom(
    await NativeCookieManager.getCookiesForUrl(
      libreChatSsoCookieUrl(_base).toString(),
    ),
  );

  bool _closed = false;

  /// Whether this window may still act, and its page is the one on screen.
  bool get _open =>
      mounted && !_closed && (ModalRoute.of(context)?.isCurrent ?? false);

  /// Leaves the page, once: a sign-in finishing after Cancel (its cookies
  /// were still being read) must not pop the page underneath as well.
  void _close(LibreChatCookies? cookies) {
    // System Back may have popped the page already, bypassing this.
    if (!_open) return;
    _closed = true;
    Navigator.of(context).pop(cookies);
  }

  String get _userAgent {
    if (!kIsWeb && Platform.isIOS) {
      return 'Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) '
          'AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 '
          'Mobile/15E148 Safari/604.1';
    }
    return 'Mozilla/5.0 (Linux; Android 14) AppleWebKit/537.36 '
        '(KHTML, like Gecko) Chrome/130.0.0.0 Mobile Safari/537.36';
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final label = widget.page.provider.label;
    return ConnectionWebAuthScaffold(
      title: label ?? l10n.libreChatTitle,
      onBack: () => _close(null),
      backLabel: l10n.cancel,
      body: window.stopped != null
          ? _stoppedState(l10n, window.stopped!)
          : !_ready || !isWebViewSupported
          ? _loadingState(l10n)
          : Stack(
              children: [
                InAppWebView(
                  initialUrlRequest: URLRequest(url: WebUri.uri(_start)),
                  initialSettings: InAppWebViewSettings(
                    javaScriptEnabled: true,
                    useShouldOverrideUrlLoading: true,
                    userAgent: _userAgent,
                  ),
                  initialUserScripts: UnmodifiableListView(
                    tailscalePageScripts(_start),
                  ),
                  onReceivedHttpAuthRequest: answerTailscaleProxyChallenge,
                  shouldOverrideUrlLoading: _onNavigation,
                  onLoadStart: _onLoadStart,
                  onLoadStop: (_, _) {
                    if (mounted) setState(() => _loading = false);
                  },
                  onReceivedError: (_, request, error) {
                    if (webViewLoadInterrupted(request, error) && mounted) {
                      return setState(() => _loading = false);
                    }
                    if (!webViewLoadFailed(request, error)) return;
                    if (!_gate!.serversUnread(at: request.url)) {
                      return _close(null);
                    }
                    stop((l10n) => l10n.webPageServersUnread);
                  },
                ),
                if (_loading) _loadingState(l10n),
              ],
            ),
    );
  }

  Widget _stoppedState(AppLocalizations l10n, String why) {
    final theme = context.conduitTheme;
    return ColoredBox(
      key: const Key('librechat-sso-cleanup-failed'),
      color: theme.surfaceBackground,
      child: Padding(
        padding: const EdgeInsets.all(Spacing.pagePadding),
        child: Center(
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  why,
                  textAlign: TextAlign.center,
                  style: AppTypography.bodyMediumStyle.copyWith(
                    color: theme.textPrimary,
                  ),
                ),
                const SizedBox(height: Spacing.lg),
                ConduitButton(
                  key: const Key('librechat-sso-retry'),
                  text: l10n.retry,
                  isFullWidth: true,
                  onPressed: window.startOver,
                ),
                const SizedBox(height: Spacing.sm),
                ConduitButton(
                  text: l10n.cancel,
                  isSecondary: true,
                  isFullWidth: true,
                  onPressed: () => _close(null),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _loadingState(AppLocalizations l10n) {
    final theme = context.conduitTheme;
    return ColoredBox(
      color: theme.surfaceBackground,
      child: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const AdaptiveProgressIndicator(),
            const SizedBox(height: Spacing.md),
            Text(
              l10n.ssoLoadingLogin,
              style: AppTypography.bodyMediumStyle.copyWith(
                color: theme.textSecondary,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
