import 'dart:async';

import 'package:conduit_core/auth/proxy_renewal.dart';
import 'package:conduit_core/auth/proxy_session.dart';
import 'package:conduit_core/auth/proxy_sign_in_needed.dart';
import 'package:conduit_core/database/daos/outbox_dao.dart' show OutboxKind;
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/direct_connections/services/direct_chat_bridge.dart'
    show kDirectTransport;
import 'package:conduit_core/features/hermes/services/hermes_run_transport.dart'
    show kHermesTransport;
import 'package:conduit_core/features/librechat/models/librechat_transport.dart'
    show kLibreChatTransport;
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/openwebui_route_resolver.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../l10n/app_localizations.dart';
import '../../../platform/native_chat_page.dart'
    show nativeChatPageChosenProvider;
import '../../../shared/services/navigation_service.dart';
import '../../../shared/widgets/conduit_components.dart';
import '../../../shared/widgets/platform_ui/platform_ui.dart';
import '../../../shared/widgets/themed_sheets.dart';
import '../views/proxy_auth_page.dart';

/// Whose answers do not come through the proxy of an Open WebUI account.
const _otherBackends = {
  kDirectTransport,
  kHermesTransport,
  kLibreChatTransport,
};

/// Whether what [proxySignInNoticeProvider] shows can be seen. The native chat
/// page lies over it and has nothing of its own yet: there the connection issue
/// page keeps the way to renew.
bool proxySignInShownByFlutter(Ref ref) =>
    !ref.watch(nativeChatPageChosenProvider);

/// The answers asked for that are in the outbox of the account in use, waiting
/// or on their way, by the newest: a message for a new chat waits there for its chat, and fails
/// nowhere, while nothing reaches the server.
final _newestQueuedAnswerProvider = StreamProvider.autoDispose<int>((ref) {
  final database = ref.watch(appDatabaseProvider);
  if (database == null) return const Stream.empty();
  return database.outboxDao.watchChatQueuesWithCompletions().map(
    (ops) =>
        ops
            .where((op) => op.kind == OutboxKind.requestCompletion.name)
            .lastOrNull
            ?.seq ??
        0,
  );
});

/// What says that the proxy asks, and its button: one put in front of the
/// server since the account was added has no sign-in to have ended.
({String message, String action}) proxySignInWords(
  AppLocalizations l10n,
  ServerConfig? server,
) => server == null || serverConfigHasProxyCookie(server)
    ? (message: l10n.proxySignInEnded, action: l10n.proxyAuthSignInAgain)
    : (message: l10n.proxyAuthRequired, action: l10n.authenticateThroughProxy);

/// That the proxy of the account in use asks, for a card in a chat.
String proxySignInMessage(WidgetRef ref, AppLocalizations l10n) =>
    proxySignInWords(l10n, ref.watch(activeServerProvider).value).message;

/// Says that the proxy in front of the account in use asks for its sign-in:
/// once each time it begins to, and again when a message is sent meanwhile
/// that only waits, or whose answer fails in the open chat. The notice goes
/// with the page it was shown over, and once the proxy lets the app through.
final proxySignInNoticeProvider = Provider<void>((ref) {
  if (ref.watch(proxySignInNeededProvider) == null) return;
  VoidCallback? shown;
  // Later: what ends it can tell while widgets build.
  void close() {
    if (shown case final close?) scheduleMicrotask(close);
    shown = null;
  }

  var due = true;
  void showWhenDue() {
    if (!due || !ref.mounted) return;
    final context = NavigationService.context;
    // The app still starts: over its first page, then.
    if (context == null ||
        !context.mounted ||
        NavigationService.topMatchedLocation == Routes.splash ||
        NavigationService.currentRoute == Routes.splash) {
      return;
    }
    // Once that page is left.
    if (ref.read(proxySignInForRouteEditingProvider)) return;
    // Under a dialog or a sheet nobody would see it: once that is closed.
    if (NavigationService.isUnderPopup) return;
    due = false;
    close();
    final words = proxySignInWords(
      AppLocalizations.of(context)!,
      ref.read(activeServerProvider).value,
    );
    shown = AdaptiveSnackBar.show(
      context,
      message: words.message,
      type: AdaptiveSnackBarType.warning,
      action: words.action,
      onActionPressed: () => signInToProxyAgain(context),
    );
  }

  void showNext() => WidgetsBinding.instance
    ..addPostFrameCallback((_) => showWhenDue())
    ..ensureVisualUpdate();

  void pageChanged() {
    close();
    if (due) showNext();
  }

  // A sheet over the chat alone changes no page.
  void sheetsChanged() {
    if (due) showNext();
  }

  NavigationService.pageChanges.addListener(pageChanged);
  ThemedSheets.activeSheetListenable.addListener(sheetsChanged);
  ref.onDispose(() {
    NavigationService.pageChanges.removeListener(pageChanged);
    ThemedSheets.activeSheetListenable.removeListener(sheetsChanged);
    close();
  });
  void showAgain() {
    due = true;
    showNext();
  }

  showNext();
  int? newest;
  ref.listen(_newestQueuedAnswerProvider, (_, queued) {
    final seq = queued.value;
    if (seq == null) return;
    final before = newest ??= seq;
    // One tried again, or done, is no news.
    if (seq <= before) return;
    newest = seq;
    showAgain();
  }, fireImmediately: true);
  ref.listen(
    chatMessagesProvider.select((messages) {
      final last = messages.lastOrNull;
      return (
        id: last?.id,
        failed:
            last?.error != null &&
            !_otherBackends.contains(last?.metadata?['transport']),
      );
    }),
    (before, now) {
      // Another chat opened at an answer that failed earlier is no news.
      if (now.failed && before?.failed == false && before?.id == now.id) {
        showAgain();
      }
    },
  );
});

/// [signInToProxyAgain] from a card in a chat.
class ProxySignInAgainButton extends ConsumerWidget {
  const ProxySignInAgainButton({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) => ConduitButton(
    text: proxySignInWords(
      AppLocalizations.of(context)!,
      ref.watch(activeServerProvider).value,
    ).action,
    onPressed: () => signInToProxyAgain(NavigationService.context ?? context),
    isCompact: true,
  );
}

/// Renews the proxy sign-in the account in use is asked for, over the page
/// shown, which stays. [context] outlives that page: the root navigator's.
void signInToProxyAgain(BuildContext context) {
  if (!context.mounted) return;
  final container = ProviderScope.containerOf(context, listen: false);
  final server = container.read(activeServerProvider).value;
  // Answered meanwhile, or another account's by now.
  if (server == null ||
      container.read(proxySignInNeededProvider) != server.id) {
    return;
  }
  final l10n = AppLocalizations.of(context)!;
  openProxyRenewal(
    context,
    server,
    onFinished: (result, inUse) async {
      // Left without signing in: still asked for, and nothing went wrong.
      if (result == null) return;
      final failure = await renewProxySignIn(
        container,
        server,
        result,
        l10n,
        inUse: inUse,
      );
      if (failure == null || !context.mounted) return;
      AdaptiveSnackBar.show(
        context,
        message: failure,
        type: AdaptiveSnackBarType.error,
      );
    },
  );
}

/// Opens the sign-in of the proxy in front of [server], unless one is open
/// already. [onFinished] is told once, however the page is left, with whether
/// the session it was opened for is still in use.
void openProxyRenewal(
  BuildContext context,
  ServerConfig server, {
  required void Function(ProxyAuthResult? result, bool Function() inUse)
  onFinished,
}) {
  final container = ProviderScope.containerOf(context, listen: false);
  if (container.read(proxySignInForRouteEditingProvider)) return;
  final open = container.read(proxySignInForRouteEditingProvider.notifier)
    ..begin();
  final inUse = sessionStillInUse(container);
  var answered = false;
  void answer(ProxyAuthResult? result) {
    if (answered) return;
    answered = true;
    open.end();
    onFinished(result, inUse);
  }

  final config = ProxyAuthConfig(serverConfig: server, onFinished: answer);
  _whenGone(
    GoRouter.of(context),
    answered: () => answered,
    onGone: () => answer(null),
  );
  // Opened, not awaited: a router refresh leaves a push's future
  // unanswered, and the renewal with it. The page answers here instead.
  unawaited(
    context.pushNamed<ProxyAuthResult>(RouteNames.proxyAuth, extra: config),
  );
}

/// Tells [onGone] when [router] goes elsewhere than to the proxy's page about
/// to be opened, or leaves it before it is built: it has no page then to answer
/// for it. Until [answered], as a page that is built answers itself.
void _whenGone(
  GoRouter router, {
  required bool Function() answered,
  required VoidCallback onGone,
}) {
  final delegate = router.routerDelegate;
  // By its place: a refresh of the router can lose what it was opened with.
  bool there() {
    var found = false;
    delegate.currentConfiguration.visitRouteMatches((match) {
      found = match.matchedLocation == Routes.proxyAuth;
      return !found;
    });
    return found;
  }

  late final VoidCallback look;
  look = () {
    if (!answered() && there()) return;
    delegate.removeListener(look);
    // Later: the router can tell while widgets build.
    scheduleMicrotask(onGone);
  };
  delegate.addListener(look);
}

/// Stores the cookies [result] brought in place, so an expired proxy session
/// is renewed without signing out of Conduit (issues #690, #698). Returns why
/// it failed, null when it did not, or when the session it was for is no longer
/// [inUse], where that would mean nothing.
Future<String?> renewProxySignIn(
  ProviderContainer container,
  ServerConfig server,
  ProxyAuthResult? result,
  AppLocalizations l10n, {
  required bool Function() inUse,
  bool Function()? stillWanted,
}) async {
  if (!inUse()) return null;
  final cookies = result?.cookies ?? const <String, String>{};
  if (result == null ||
      !result.success ||
      (cookies.isEmpty && !result.isFullyAuthenticated)) {
    return l10n.proxyAuthFailed;
  }
  try {
    await renewProxySessionInPlace(
      container,
      activeServer: server,
      capture: ProxyAuthCapture(cookies: cookies, token: result.jwtToken),
      stillWanted: stillWanted,
      canCommit: inUse,
    );
    return null;
  } catch (error) {
    DebugLogger.error(
      'proxy-reauth-failed',
      scope: 'auth/connection',
      data: {'errorType': error.runtimeType.toString()},
    );
    return l10n.couldNotConnectGeneric;
  }
}
