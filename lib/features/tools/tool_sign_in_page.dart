import 'dart:async';
import 'dart:collection';

import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit_core/auth/openwebui_web_sign_in.dart';
import 'package:conduit_core/auth/webview_origin.dart';
import 'package:conduit_core/error/api_error.dart';
import 'package:conduit_core/error/api_error_handler.dart';
import 'package:conduit_core/features/tailscale/models/tailscale_models.dart'
    show ServerTailscaleRouting;
import 'package:conduit_core/features/tailscale/services/tailscale_route_refused.dart'
    show whenAlwaysRefused;
import 'package:conduit_core/features/tools/providers/tool_sign_in_providers.dart';
import 'package:conduit_core/features/tools/providers/tools_providers.dart';
import 'package:conduit_core/features/tools/tool_sign_in.dart';
import 'package:conduit_core/models/tool.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/chat_picks_session.dart';
import 'package:conduit_core/services/connectivity_service.dart'
    show answeredWithWebPage;
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:dio/dio.dart' show DioException;
import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/widgets.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../platform/tailscale_webview_proxy.dart';
import '../../platform/webview_cookie_helper.dart';
import '../../shared/theme/theme_extensions.dart';
import '../../shared/utils/api_error_messages.dart';
import '../../shared/utils/platform_page_route.dart';
import '../../shared/widgets/conduit_components.dart';
import '../../shared/widgets/connection_components.dart';
import '../../shared/widgets/platform_ui/platform_ui.dart';
import '../auth/utils/web_view_load_failure.dart';
import '../auth/views/openwebui_web_sign_in_page.dart'
    show signInWebViewUserAgent;

/// When [toolId] is a tool the user has to sign in to first, opens its
/// sign-in and returns true: it is on once that is done, and off when it is
/// not, in the chat it was switched on in.
bool openToolSignInIfNeeded(BuildContext context, String toolId) {
  final container = ProviderScope.containerOf(context, listen: false);
  final tool = container
      .read(toolsListProvider)
      .value
      ?.where((tool) => tool.id == toolId)
      .firstOrNull;
  if (tool == null || !tool.needsSignIn) return false;
  unawaited(_signInThenSwitchOn(context, container, tool));
  return true;
}

Future<void> _signInThenSwitchOn(
  BuildContext context,
  ProviderContainer container,
  Tool tool,
) async {
  final chat = container.read(chatPicksSessionProvider);
  final session = container.read(openWebUiAuthSessionEpochProvider);
  FocusManager.instance.primaryFocus?.unfocus();
  final signedIn = await Navigator.of(context, rootNavigator: true).push<bool>(
    buildPlatformPageRoute<bool>(builder: (_) => ToolSignInPage(tool: tool)),
  );
  // Another chat, or another session of the account, which closed the page:
  // the picks there are not this one's.
  if (!identical(container.read(chatPicksSessionProvider), chat) ||
      !identical(container.read(openWebUiAuthSessionEpochProvider), session)) {
    return;
  }
  final others = [
    for (final id in container.read(selectedToolIdsProvider))
      if (id != tool.id) id,
  ];
  // Left without a sign-in it is off for good, a model's default too, which
  // is asked for otherwise and answered without.
  container.read(selectedToolIdsProvider.notifier).set([
    ...others,
    if (signedIn ?? false) tool.id,
  ]);
}

/// The sign-in site of a tool that wants a sign-in of the user's own. On an
/// iPhone its web view has a store of its own, gone with it. Android's web
/// views share one: it is wiped before and after, as the server's own
/// sign-in page has it. The page is given nothing of the account: the core
/// asks the server for the sign-in, and hands it the callback this page
/// catches ([ToolSignIns]). Pops with true once the user is signed in.
class ToolSignInPage extends ConsumerStatefulWidget {
  const ToolSignInPage({super.key, required this.tool});

  final Tool tool;

  @override
  ConsumerState<ToolSignInPage> createState() => _ToolSignInPageState();
}

/// The sign-in a web view shows. A class, not the core's record: its identity
/// tells this page's web view from an older one's.
final class _Shown {
  _Shown(({String attempt, Uri signInUrl, String callback}) started)
    : attempt = started.attempt,
      signInUrl = started.signInUrl,
      callback = started.callback;

  final String attempt;
  final Uri signInUrl;
  final String callback;
}

class _ToolSignInPageState extends ConsumerState<ToolSignInPage> {
  late final ToolSignIns _signIns = ref.read(toolSignInProvider.notifier);

  /// Holds the site back until the web views' Tailscale rule is applied: the
  /// saved servers' rule, one of which may share its host.
  TailscaleWebViewGate? _gate;

  /// Whether the web view has the store the app's others have: the steps
  /// that own, mark and wipe it are for that one only.
  final bool _sharedStore = defaultTargetPlatform != TargetPlatform.iOS;

  /// The sign-in the web view shows; every callback of a web view answers
  /// for its own only, and for none once the page is left.
  _Shown? _shown;
  String? _error;
  bool _loading = true;
  bool _finishing = false;
  bool _left = false;
  bool _windowOpen = false;
  int _attempt = 0;
  Object? _store;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_start());
    });
  }

  @override
  void dispose() {
    // Its web view is gone: this wipe takes what the page wrote as it
    // closed, and may clear the store's mark.
    if (_windowOpen) WebViewCookieHelper.closeSignInWindow();
    _windowOpen = false;
    _leave();
    _wipeOwnStore();
    _gate?.dispose();
    super.dispose();
  }

  void _leave() {
    if (_left) return;
    _left = true;
    _attempt++;
    _cancelShown();
    _wipeOwnStore();
  }

  /// Wipes the store while it is this page's ([_store] stays null with a
  /// store of the web view's own).
  void _wipeOwnStore() {
    if (WebViewCookieHelper.ownsSignInStore(_store)) {
      unawaited(WebViewCookieHelper.wipeSignInStore());
    }
  }

  /// Makes the shared store this page's, empty, and marked on disk, so that
  /// an app that stops while the page is open still purges it.
  Future<bool> _takeStore() async {
    if (!_sharedStore) return true;
    if (!await WebViewCookieHelper.ensurePendingLogoutDataCleared() ||
        !await WebViewCookieHelper.wipeSignInStore()) {
      return false;
    }
    if (_windowOpen || !mounted) return true;
    final opened = await WebViewCookieHelper.openSignInWindow();
    if (opened && !mounted) WebViewCookieHelper.closeSignInWindow();
    return _windowOpen = opened && mounted;
  }

  void _cancelShown() {
    final shown = _shown;
    _shown = null;
    // Later, as a page can be left while the tree is being built.
    if (shown != null) scheduleMicrotask(() => _signIns.cancel(shown.attempt));
  }

  Future<void> _start() async {
    if (!mounted || _left) return;
    final attempt = ++_attempt;
    bool stale() => !mounted || attempt != _attempt;
    if (_sharedStore) _store = WebViewCookieHelper.claimSignInStore();
    _cancelShown();
    setState(() {
      _error = null;
      _loading = true;
      _finishing = false;
    });
    try {
      final ready = isWebViewSupported && await _takeStore();
      if (stale()) return;
      if (!ready) return _fail(null);
      final shown = await _signIns.begin(widget.tool.id);
      if (stale()) {
        _signIns.cancel(shown.attempt);
        return;
      }
      _gate?.dispose();
      final gate = _gate = TailscaleWebViewGate(
        shown.signInUrl.toString(),
        ServerTailscaleRouting.auto,
      );
      final covered = await gate.ready();
      if (stale() || !covered) {
        _signIns.cancel(shown.attempt);
        if (!stale()) _fail(null, why: gate.why(_network));
        return;
      }
      setState(() => _shown = _Shown(shown));
    } catch (error) {
      if (!stale()) _fail(error);
    }
  }

  static String _network(AppLocalizations l10n) =>
      l10n.browserSignInErrorNetwork;

  void _fail(Object? error, {bool reached = true, WhyNotShown? why}) {
    if (!mounted || _left) return;
    final l10n = AppLocalizations.of(context)!;
    if (error is ToolSignInException &&
        error.failure == ToolSignInFailure.superseded) {
      return _close();
    }
    // What still waits in this sign-in touches nothing any more.
    _attempt++;
    _cancelShown();
    _wipeOwnStore();
    setState(() {
      _loading = false;
      _finishing = false;
      _error = switch (error) {
        _ when why != null => why(l10n),
        ToolSignInException(failure: ToolSignInFailure.declined) =>
          l10n.browserSignInErrorAccessDenied,
        ToolSignInException(failure: ToolSignInFailure.notSetUp) =>
          l10n.toolSignInNotSetUp,
        _ when !reached => _network(l10n),
        null || ToolSignInException() => l10n.webSignInNotFinished,
        // A proxy's own page: nothing the server said.
        DioException(:final response?)
            when answeredWithWebPage(response.headers) =>
          l10n.browserSignInErrorNetwork,
        _ =>
          whenAlwaysRefused(
                error,
                notConnected: l10n.tailscaleAlwaysNotConnected,
                notInBuild: l10n.tailscaleAlwaysNotInBuild,
                noRoute: l10n.tailscaleAlwaysNoRoute,
                notAllowed: l10n.tailscaleNotAllowed,
                listUnread: l10n.savedServersUnread,
              ) ??
              switch (error) {
                // As a request fails, and as the reading of the tools does.
                DioException() || ApiError() => describeApiError(
                  ApiErrorHandler().transformError(
                    error,
                    logErrorDetails: false,
                  ),
                  l10n,
                ),
                _ => l10n.genericSignInFailed,
              },
      };
    });
  }

  /// Closes without a sign-in: the account it was for is no longer in use.
  void _close() {
    if (!mounted || _left) return;
    final route = ModalRoute.of(context);
    _leave();
    if (route != null && route.isActive) {
      Navigator.of(context).removeRoute(route);
    }
  }

  WebSignInNavigation _classify(_Shown shown, String url) =>
      classifyToolSignInNavigation(
        url,
        callback: shown.callback,
        signInUrl: shown.signInUrl.toString(),
      );

  Future<void> _complete(_Shown shown, String url) async {
    if (_finishing || !identical(_shown, shown)) return;
    final attempt = _attempt;
    setState(() {
      _finishing = true;
      _loading = true;
    });
    try {
      await _signIns.complete(url);
    } catch (error) {
      DebugLogger.warning(
        'tool-sign-in-not-done',
        scope: 'tools/sign-in',
        data: {
          'errorType': error.runtimeType.toString(),
          if (error is ToolSignInException) 'failure': error.failure.name,
        },
      );
      if (attempt == _attempt) _fail(error);
      return;
    }
    if (!mounted || attempt != _attempt) return;
    final route = ModalRoute.of(context);
    if (route == null || !route.isActive) return;
    final navigator = Navigator.of(context);
    // A dialog can have opened over the page meanwhile: it is not answered.
    if (route.isCurrent) return navigator.pop(true);
    _leave();
    navigator.removeRoute(route, true);
  }

  @override
  Widget build(BuildContext context) {
    // Another account, or another session of it: nothing here is theirs.
    ref
      ..listen(openWebUiAuthSessionEpochProvider, (_, _) => _close())
      ..listen(
        activeServerProvider.select((server) => server.value?.id),
        (_, _) => _close(),
      );
    final l10n = AppLocalizations.of(context)!;
    return PopScope(
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) _leave();
      },
      child: ConnectionWebAuthScaffold(
        title: widget.tool.name,
        backLabel: l10n.back,
        onBack: () => Navigator.of(context).pop(),
        body: _body(l10n),
      ),
    );
  }

  Widget _body(AppLocalizations l10n) {
    if (_error case final error?) return _failed(l10n, error);
    final shown = _shown;
    return Stack(
      children: [
        if (shown != null) _webView(shown),
        if (_loading)
          Positioned.fill(
            child: ColoredBox(
              color: context.conduitTheme.surfaceBackground.withValues(
                alpha: shown == null ? 1 : 0.8,
              ),
              child: _progress(
                _finishing ? l10n.ssoAuthenticating : l10n.ssoLoadingLogin,
              ),
            ),
          ),
      ],
    );
  }

  Widget _webView(_Shown shown) {
    bool current() => mounted && !_left && identical(_shown, shown);
    return InAppWebView(
      key: ObjectKey(shown),
      initialUrlRequest: URLRequest(url: WebUri.uri(shown.signInUrl)),
      initialSettings: InAppWebViewSettings(
        javaScriptEnabled: true,
        useShouldOverrideUrlLoading: true,
        javaScriptCanOpenWindowsAutomatically: false,
        supportMultipleWindows: false,
        incognito: !_sharedStore,
        userAgent: signInWebViewUserAgent(),
      ),
      initialUserScripts: UnmodifiableListView(
        tailscalePageScripts(shown.signInUrl),
      ),
      onReceivedHttpAuthRequest: answerTailscaleProxyChallenge,
      shouldOverrideUrlLoading: (_, action) async {
        final url = action.request.url?.toString() ?? '';
        if (!current()) return NavigationActionPolicy.CANCEL;
        switch (_classify(shown, url)) {
          case WebSignInNavigation.allow:
            // Not the callback: the core answers it, and goes its own way.
            final stopped = await _gate!.stops(action, (why) {
              if (current()) _fail(null, why: why);
            });
            return stopped || !current()
                ? NavigationActionPolicy.CANCEL
                : NavigationActionPolicy.ALLOW;
          case WebSignInNavigation.callback when action.isForMainFrame:
            unawaited(_complete(shown, url));
          case WebSignInNavigation.block
              when action.isForMainFrame &&
                  !_finishing &&
                  !leadsToAnotherApp(action.request.url):
            DebugLogger.warning(
              'tool-sign-in-navigation-blocked',
              scope: 'tools/sign-in',
            );
            _fail(null, why: _network);
          case WebSignInNavigation.callback || WebSignInNavigation.block:
            break;
        }
        return NavigationActionPolicy.CANCEL;
      },
      onLoadStart: (_, _) {
        if (current() && !_loading) setState(() => _loading = true);
      },
      onLoadStop: (_, _) {
        if (current() && !_finishing) setState(() => _loading = false);
      },
      onReceivedError: (_, request, error) {
        if (request.isForMainFrame != true || !current() || _finishing) return;
        // A navigation this page cancelled itself is reported too.
        if (!webViewLoadFailed(request, error)) {
          setState(() => _loading = false);
          return;
        }
        DebugLogger.warning(
          'tool-sign-in-page-error',
          scope: 'tools/sign-in',
          data: {
            'origin': webViewOriginForLog(request.url.toString()),
            'errorType': error.type.toString(),
          },
        );
        _fail(null, why: _gate!.why(_network, at: request.url));
      },
      // A site's 4xx can be its own form or its check for a person.
      onReceivedHttpError: (_, request, response) {
        if (request.isForMainFrame != true ||
            (response.statusCode ?? 0) < 500 ||
            !current() ||
            _finishing) {
          return;
        }
        DebugLogger.warning(
          'tool-sign-in-page-error',
          scope: 'tools/sign-in',
          data: {
            'origin': webViewOriginForLog(request.url.toString()),
            'status': response.statusCode,
          },
        );
        _fail(null, reached: false);
      },
    );
  }

  Widget _progress(String label) => Center(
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

  Widget _failed(AppLocalizations l10n, String message) => Padding(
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
            ConduitButton(text: l10n.retry, onPressed: _start),
            const SizedBox(height: Spacing.md),
            ConduitButton(
              text: l10n.back,
              onPressed: () => Navigator.of(context).pop(),
              isSecondary: true,
            ),
          ],
        ),
      ),
    ),
  );
}
