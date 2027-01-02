import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/auth/sign_in_failure.dart'
    show isConfirmedAuthFailure;
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/librechat/models/librechat_account.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/navigation/route_redirect.dart'
    show isAuthLocation;
import 'package:conduit_core/navigation/routes.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/providers/demo_mode.dart';
import 'package:conduit_core/database/database_manager.dart' show KeptOnlyHere;
import 'package:conduit_core/providers/kept_only_here.dart';
import 'package:conduit_core/providers/openwebui_accounts_controller.dart';
import 'package:conduit_core/providers/primary_account_switcher.dart';
import 'package:conduit_core/providers/account_change_superseded.dart';
import 'package:conduit_core/providers/primary_account_providers.dart'
    show primaryAccountProvider;
import 'package:conduit_core/services/api_service.dart'
    show PasswordNeedsHttps;
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:dio/dio.dart' show DioException;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show ProviderListenable;
import 'package:go_router/go_router.dart';
import 'package:conduit/shared/widgets/platform_ui/vocabulary.dart';
import 'package:flutter/widgets.dart';

import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/utils/ui_utils.dart';
import '../../../shared/widgets/sign_out_options_dialog.dart';
import '../../../shared/widgets/themed_dialogs.dart';
import '../../../core/services/native_sheet_hydration_service.dart'
    show nativeSheetHydrationServiceProvider;
import '../../../core/utils/account_display.dart';
import '../../../core/utils/native_sheet_utils.dart'
    show nativeAccountsDetailId;
import '../../auth/views/server_connection_page.dart'
    show ServerConnectionHandoff;
import '../../hermes/widgets/hermes_connection_switcher.dart';
import '../../navigation/providers/sidebar_providers.dart'
    show sidebarOverlayDismissRequestProvider;
import 'account_sheet.dart';

export '../../../core/utils/account_display.dart';
export 'account_sheet.dart' show AccountKind;

/// Why a password was not changed.
String passwordChangeFailureText(Object error, AppLocalizations l10n) =>
    error is PasswordNeedsHttps
    ? l10n.serverRedirectingHttps
    : l10n.errorMessage;

/// That what was [pressed] didn't work.
String _named(
  BuildContext context,
  String Function(AppLocalizations l10n) pressed,
) {
  final l10n = AppLocalizations.of(context)!;
  return l10n.namedActionFailed(pressed(l10n));
}

/// The check that marks the account or connection in use.
class ActiveCheckmark extends StatelessWidget {
  const ActiveCheckmark({super.key, required this.semanticLabel});

  final String semanticLabel;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      label: semanticLabel,
      child: Icon(
        UiUtils.platformIcon(
          ios: CupertinoIcons.checkmark_alt,
          android: Icons.check,
        ),
        color: context.conduitTheme.accentText,
        size: IconSize.medium,
      ),
    );
  }
}

/// Makes [connectionId] the Hermes connection in use, turning Hermes on
/// when it is off. It is switched to first: a switch that fails leaves
/// Hermes as it was, rather than on with the connection it was meant to
/// leave. Returns whether the connection is in use, with Hermes on.
///
/// [press] is one made already, which waited its turn, and is over by itself.
Future<bool> useHermesConnection(
  BuildContext context,
  WidgetRef ref,
  String connectionId, {
  HermesConnectionPress? press,
}) => press == null
    ? useHermesConnectionReading(context, ref.read, connectionId)
    : _useHermesConnection(context, ref.read, press);

/// [useHermesConnection] for a caller that reads providers without a widget
/// ref, such as a tapped notification.
Future<bool> useHermesConnectionReading(
  BuildContext context,
  T Function<T>(ProviderListenable<T> provider) read,
  String connectionId,
) => read(hermesConnectionPressedProvider.notifier).during(
  connectionId,
  (press) => _useHermesConnection(context, read, press),
);

Future<bool> _useHermesConnection(
  BuildContext context,
  T Function<T>(ProviderListenable<T> provider) read,
  HermesConnectionPress press,
) async {
  final pressed = read(hermesConnectionPressedProvider.notifier);
  if (!pressed.isNewest(press)) return false;
  if (read(hermesActiveConnectionIdProvider) != press.connectionId ||
      pressed.switchesAwayFrom(press.connectionId)) {
    final switched = await switchHermesConnectionFor(context, read, press);
    if (!switched || !context.mounted) return false;
  }
  final container = ProviderScope.containerOf(context, listen: false);
  try {
    if (!read(hermesEnabledProvider)) {
      await read(hermesConfigProvider.notifier).setEnabled(true);
    }
    // Picked by hand: a sign-in it still needs is asked for in its chats.
    await endDemoForHermes(container, joins: true, picked: true);
    return true;
  } catch (error, stackTrace) {
    DebugLogger.error(
      'hermes-enable-failed',
      scope: 'profile/accounts',
      error: error,
      stackTrace: stackTrace,
    );
    if (context.mounted) {
      UiUtils.showMessage(
        context,
        _named(context, (l10n) => l10n.hermesEnableTitle),
        isError: true,
      );
    }
    return false;
  }
}

/// Signs out of every account, after asking whether to keep the servers'
/// details for signing in again.
Future<void> signOutOfAllAccounts(BuildContext context, WidgetRef ref) async {
  final keepServerDetails = await showSignOutOptionsDialog(context);
  if (!context.mounted || keepServerDetails == null) return;
  try {
    await ref
        .read(signOutCoordinatorProvider)
        .signOut(keepServerDetails: keepServerDetails);
  } catch (_) {
    if (!context.mounted) return;
    UiUtils.showMessage(
      context,
      AppLocalizations.of(context)!.toolSignOutFailed,
      isError: true,
    );
  }
}

/// Opens chat for the account that took over, from the page at [from] the
/// change began on, with no sidebar over it. A page opened since, as by a
/// tapped notification, stays.
///
/// Routing alone does not: it leaves Accounts only when it sees the account
/// loading, and a quick change is over before it looks.
void _openChatFrom(ProviderContainer container, GoRouter router, Uri from) {
  final page = router.state.matchedLocation;
  // The router goes to choosing a backend when it finds no account while the
  // one picked is restored.
  final stays = router.state.uri == from || page == Routes.backendChooser;
  // It may have found the way itself.
  if (!stays && page != Routes.chat && page != Routes.splash) return;
  container.read(sidebarOverlayDismissRequestProvider.notifier).request();
  if (stays) router.go(Routes.chat);
}

/// Makes [accountId] the active account, asking first when that would stop
/// a reply that is still being written, and opens chat, or its sign-in when
/// it needs one.
Future<OpenWebUiAccountChangeResult?> switchToSavedAccount(
  BuildContext context,
  WidgetRef ref,
  String accountId,
) async {
  final l10n = AppLocalizations.of(context)!;
  // The page this began on may not outlast the switch.
  final router = GoRouter.of(context);
  final from = router.state.uri;
  final container = ProviderScope.containerOf(context, listen: false);
  if (ref.read(primaryAccountKindProvider) == PrimaryAccountKind.libreChat) {
    // Open WebUI takes the Chats tab back from LibreChat; routing opens the
    // account's sign-in when its saved session is gone. Chat is opened
    // either way: while the account was restored, the router may have found
    // none and gone to choosing a backend. Read now: the row may be gone,
    // and [ref] with it, by the time a reply-stop question is answered.
    final switcher = ref.read(primaryAccountSwitcherProvider);
    final used = await _usePrimary(
      context,
      ({required force, stillFrom}) => switcher.useOpenWebUi(
        accountId,
        force: force,
        stillFrom: stillFrom,
      ),
    );
    if (used) _openChatFrom(container, router, from);
    // The account was not in use while LibreChat was.
    return used ? OpenWebUiAccountChangeResult.done : null;
  }
  final switcher = ref.read(primaryAccountSwitcherProvider);
  try {
    final result = await pickAccountConfirming(
      ({required force, stillFrom}) => switcher.switchOpenWebUi(
        accountId,
        force: force,
        stillFrom: stillFrom,
      ),
      blocked: OpenWebUiAccountChangeResult.blockedByActiveReply,
      inCharge: () => container.read(primaryAccountProvider),
      confirmStopReply: () async =>
          context.mounted && await confirmSwitchStopsReply(context),
    );
    if (result == OpenWebUiAccountChangeResult.needsSignIn) {
      openActiveAccountSignIn(router);
    } else if (result == OpenWebUiAccountChangeResult.done ||
        (result != null &&
            router.state.matchedLocation == Routes.backendChooser)) {
      _openChatFrom(container, router, from);
    }
    return result;
  } on AccountChangeSuperseded {
    return null;
  } catch (error, stackTrace) {
    DebugLogger.error(
      'account-switch-failed',
      scope: 'profile/accounts',
      error: error,
      stackTrace: stackTrace,
    );
    if (context.mounted) {
      UiUtils.showMessage(
        context,
        l10n.namedActionFailed(l10n.accountsSwitch),
        isError: true,
      );
    }
    return null;
  }
}

/// For signing in to the account in use while the app still takes it for
/// signed in, as when a push check found its session refused: switching to
/// it only answers that it is already active.
///
/// Asks its server about the session, whatever the token says of its own
/// time. One the server refuses is renewed or signed in to again with what is
/// saved, and the open chat stays; where neither works it ends
/// ([AuthStateManager.answerRefusedSession]). Answers whether the account has a
/// session that works; a server that cannot be reached says nothing against
/// it, and neither does a refusal that comes after the account or its session
/// changed.
Future<bool> recheckActiveAccountSession(ProviderContainer container) async {
  final api = container.read(apiServiceProvider);
  final token = api?.authToken;
  if (api != null && token != null && token.isNotEmpty) {
    // Listened to while the server answers, so that signing out and in again
    // with the same token (an API key) still counts as another session.
    final session = container.listen(
      openWebUiAuthSessionEpochProvider,
      (_, _) {},
    );
    final epoch = session.read();
    try {
      await api.getCurrentUser(
        suppressAuthFailureNotification: true,
        authSnapshot: api.captureAuthSnapshot(),
      );
      return true;
    } on DioException catch (error) {
      // Nor does a refusal by a proxy in front of the server.
      if (error.response?.statusCode != 401 || !isConfirmedAuthFailure(error)) {
        return true;
      }
      // A switch or a sign-in while the server answered made another session
      // current, which this refusal says nothing about.
      final current = container.read(apiServiceProvider);
      if (current?.serverConfig.id != api.serverConfig.id ||
          current?.authToken != token ||
          !identical(session.read(), epoch)) {
        return true;
      }
      return await container
          .read(authStateManagerProvider.notifier)
          .answerRefusedSession(token);
    } finally {
      session.close();
    }
  }
  await container.read(authStateManagerProvider.notifier).onTokenInvalidated();
  return false;
}

/// Whether the active account may be left for one being signed in to: at
/// once when no reply is being written, else once the user agrees to stop
/// it, which this then does.
///
/// Signing in to an added account makes it the active one before the
/// accounts controller is involved, so this asks what [switchToSavedAccount]
/// asks when the controller reports a reply in the way.
///
/// What waits behind a reply is put into its chat's message box here: not every
/// sign-in goes through the switcher, which does that for a switch.
Future<bool> confirmLeavingActiveAccount(
  BuildContext context,
  WidgetRef ref,
) async {
  final container = ProviderScope.containerOf(context, listen: false);
  final asks = container.read(accountSwitchAsksProvider)();
  if (asks && (!await confirmSwitchStopsReply(context) || !context.mounted)) {
    return false;
  }
  try {
    // Before a reply is stopped: failing, it leaves everything as it is, but
    // for a call, which is over by then and whose words wait.
    await container.read(keepWaitingMessagesProvider)();
  } catch (error, stackTrace) {
    DebugLogger.error(
      'waiting-messages-not-kept',
      scope: 'profile/accounts',
      error: error,
      stackTrace: stackTrace,
    );
    if (context.mounted) {
      UiUtils.showMessage(
        context,
        AppLocalizations.of(context)!.errorMessage,
        isError: true,
      );
    }
    return false;
  }
  if (asks) {
    await _stopReplies(container.read, accountChangeStopRepliesProvider);
  }
  return true;
}

/// Whether the address the active account uses may be changed or removed:
/// at once when no reply is being written, else once the user agrees to
/// stop it, which this then does. The clients move off the address with the
/// change, and a reply arriving through them would end without a word.
Future<bool> confirmChangingAddressInUse(
  BuildContext context,
  ProviderContainer container,
) => _mayStopReply(
  context,
  container.read,
  // Only the replies arriving through the address: a Direct or Hermes one
  // runs on.
  guard: addressChangeReplyGuardProvider,
  stop: addressChangeStopRepliesProvider,
  confirm: () {
    final l10n = AppLocalizations.of(context)!;
    return ThemedDialogs.confirm(
      context,
      title: l10n.accountsReplyInProgressTitle,
      message: l10n.accountsAddressChangeStopsReply,
      confirmText: l10n.accountsAddressChangeAnyway,
      isDestructive: true,
    );
  },
);

Future<bool> _mayStopReply(
  BuildContext context,
  T Function<T>(ProviderListenable<T> provider) read, {
  required ProviderListenable<bool Function()> guard,
  required ProviderListenable<void Function()> stop,
  required Future<bool> Function() confirm,
}) async {
  if (!read(guard)()) return true;
  if (!await confirm() || !context.mounted) return false;
  await _stopReplies(read, stop);
  return true;
}

Future<void> _stopReplies(
  T Function<T>(ProviderListenable<T> provider) read,
  ProviderListenable<void Function()> stop,
) async {
  try {
    read(stop)();
    // Its connection closes with the change, and a stop on its way with that.
    await read(replyStopsProvider).answered();
  } catch (error, stackTrace) {
    DebugLogger.error(
      'account-change-stop-replies-failed',
      scope: 'auth/accounts',
      error: error,
      stackTrace: stackTrace,
    );
  }
}

/// Opens sign-in for the active account, which a switch or a sign-out left
/// signed out. An Open WebUI-first install gets there by redirect, but next
/// to a usable Hermes or Direct backend the router lets the user stay where
/// they were, with the account they chose unusable. Sign-in becomes the
/// router's location, so the router moves on to chat once it succeeds.
void openActiveAccountSignIn(GoRouter router) =>
    router.go(Routes.authentication);

/// Asks whether to switch accounts although that stops the reply still
/// being written.
Future<bool> confirmSwitchStopsReply(BuildContext context) {
  final l10n = AppLocalizations.of(context)!;
  final container = ProviderScope.containerOf(context, listen: false);
  final waiting = container.read(waitingMessagesProvider)();
  // A reply that ended meanwhile is no reason to say that nothing is lost.
  final onlyWaiting =
      waiting.lost && !container.read(accountChangeReplyGuardProvider)();
  return ThemedDialogs.confirm(
    context,
    title: onlyWaiting
        ? l10n.accountsQueuedLostTitle
        : l10n.accountsReplyInProgressTitle,
    message: [
      if (!onlyWaiting) l10n.accountsSwitchStopsReply,
      if (waiting.kept) l10n.accountsSwitchKeepsQueued,
      if (waiting.lost) l10n.accountsSwitchLosesQueued,
    ].join('\n\n'),
    confirmText: l10n.accountsSwitchAnyway,
    isDestructive: true,
  );
}

/// What signing out takes along: first what of the account is [onlyHere], and
/// the messages that wait in the chats of an account [inCharge].
String _signOutMessage(
  BuildContext context, {
  required bool inCharge,
  KeptOnlyHere onlyHere = (chats: false, notes: false),
}) {
  final l10n = AppLocalizations.of(context)!;
  final container = ProviderScope.containerOf(context, listen: false);
  final waiting = container.read(waitingMessagesProvider)();
  return [
    ?signOutDeletesMessage(l10n, onlyHere),
    l10n.accountsSignOutConfirmMessage,
    if (inCharge && (waiting.kept || waiting.lost))
      l10n.accountsSignOutLosesQueued,
  ].join('\n\n');
}

/// Signs out of [entry] after confirming, and again when that would stop a
/// reply that is still being written. When another account takes over, opens
/// chat, or its sign-in when it needs one. The questions appear over
/// [anchorContext], the row or button the sign-out came from, when there is
/// one.
Future<void> signOutOfSavedAccount(
  BuildContext context,
  WidgetRef ref,
  OpenWebUiAccountEntry entry, {
  BuildContext? anchorContext,
}) async {
  final l10n = AppLocalizations.of(context)!;
  final name = accountDisplayName(entry, l10n);
  final onlyHere = await ref
      .read(keptOnlyHereProvider.notifier)
      .ofAccount(entry.id);
  if (!context.mounted) return;
  final confirmed = await ThemedDialogs.confirm(
    context,
    title: l10n.accountsSignOutConfirmTitle(name),
    message: _signOutMessage(
      context,
      inCharge: entry.isActive,
      onlyHere: onlyHere,
    ),
    confirmText: l10n.signOut,
    isDestructive: true,
    anchorContext: anchorContext,
  );
  if (!confirmed || !context.mounted) return;
  // The row this began on goes with the account it showed.
  final router = GoRouter.of(context);
  final container = ProviderScope.containerOf(context, listen: false);
  final switcher = ref.read(primaryAccountSwitcherProvider);
  final from = router.state.uri;
  final wasActive = container.read(activeServerProvider).value?.id == entry.id;
  try {
    var result = await switcher.signOutOfOpenWebUi(entry.id);
    if (result == OpenWebUiAccountChangeResult.blockedByActiveReply) {
      if (!context.mounted) return;
      if (!await confirmSignOutStopsReply(
        context,
        anchorContext: anchorContext,
      )) {
        return;
      }
      result = await switcher.signOutOfOpenWebUi(entry.id, force: true);
    }
    // With no account left there is nothing to sign in to: the app carries
    // on with Hermes or Direct, or the router goes back to choosing one.
    if (result == OpenWebUiAccountChangeResult.needsSignIn &&
        await container.read(activeServerProvider.future) != null) {
      openActiveAccountSignIn(router);
    } else if (result == OpenWebUiAccountChangeResult.done && wasActive) {
      _openChatFrom(container, router, from);
    }
  } catch (error, stackTrace) {
    DebugLogger.error(
      'account-sign-out-failed',
      scope: 'profile/accounts',
      error: error,
      stackTrace: stackTrace,
    );
    if (context.mounted) {
      UiUtils.showMessage(
        context,
        l10n.toolSignOutFailed,
        isError: true,
      );
    }
  }
}

/// Puts LibreChat account [accountId] in charge of the Chats tab, asking
/// first when that would stop a reply that is still being written, and goes
/// to chat -- or, when its session has ended, routing goes to its sign-in.
///
/// [beforeLeaving] runs once the switch happened, before chat opens: a sheet
/// the switch began in closes there.
Future<void> switchToLibreChatAccount(
  BuildContext context,
  WidgetRef ref,
  String accountId, {
  VoidCallback? beforeLeaving,
}) async {
  final router = GoRouter.of(context);
  final from = router.state.uri;
  final container = ProviderScope.containerOf(context, listen: false);
  // Read now: the row or page this began on may be gone, and [ref] with it,
  // by the time a reply-stop question is answered.
  final switcher = ref.read(primaryAccountSwitcherProvider);
  final used = await _usePrimary(
    context,
    ({required force, stillFrom}) => switcher.useLibreChat(
      accountId,
      force: force,
      stillFrom: stillFrom,
    ),
  );
  if (!used) return;
  // The sheet the switch began in may have closed while it ran: there is
  // nothing left to close then, but chat still opens.
  if (context.mounted) beforeLeaving?.call();
  _openChatFrom(container, router, from);
}

/// Runs a primary-account [change], asking once when a reply in progress
/// blocks it. Returns whether it happened.
Future<bool> _usePrimary(
  BuildContext context,
  Future<PrimarySwitchResult> Function({
    required bool force,
    bool Function()? stillFrom,
  })
  change,
) async {
  final l10n = AppLocalizations.of(context)!;
  final container = ProviderScope.containerOf(context, listen: false);
  try {
    final result = await pickAccountConfirming(
      change,
      blocked: PrimarySwitchResult.blockedByActiveReply,
      inCharge: () => container.read(primaryAccountProvider),
      confirmStopReply: () async =>
          context.mounted && await confirmSwitchStopsReply(context),
    );
    // An account gone by the time the switch ran (signed out of meanwhile)
    // says so; a reply the user chose not to stop is answer enough.
    if (result == PrimarySwitchResult.unknownAccount && context.mounted) {
      UiUtils.showMessage(
        context,
        l10n.namedActionFailed(l10n.accountsSwitch),
        isError: true,
      );
    }
    return result == PrimarySwitchResult.done;
  } on AccountChangeSuperseded {
    return false;
  } catch (error, stackTrace) {
    DebugLogger.error(
      'primary-switch-failed',
      scope: 'profile/accounts',
      error: error,
      stackTrace: stackTrace,
    );
    if (context.mounted) {
      UiUtils.showMessage(
        context,
        l10n.namedActionFailed(l10n.accountsSwitch),
        isError: true,
      );
    }
    return false;
  }
}

/// Whether LibreChat account [accountId] is in charge of the Chats tab.
bool _libreChatInCharge(ProviderContainer container, String accountId) =>
    container.read(primaryAccountKindProvider) ==
        PrimaryAccountKind.libreChat &&
    container.read(activeLibreChatAccountProvider)?.id == accountId;

/// Signs out of LibreChat [account] after confirming; see
/// [PrimaryAccountSwitcher.signOutOfLibreChat]. The questions appear over
/// [anchorContext], the row the sign-out came from, when there is one.
Future<void> signOutOfLibreChatAccount(
  BuildContext context,
  LibreChatAccount account, {
  BuildContext? anchorContext,
}) async {
  final l10n = AppLocalizations.of(context)!;
  final confirmed = await ThemedDialogs.confirm(
    context,
    title: l10n.accountsSignOutConfirmTitle(account.displayName),
    message: _signOutMessage(
      context,
      inCharge: _libreChatInCharge(
        ProviderScope.containerOf(context, listen: false),
        account.id,
      ),
    ),
    confirmText: l10n.signOut,
    isDestructive: true,
    anchorContext: anchorContext,
  );
  if (!confirmed || !context.mounted) return;
  final router = GoRouter.of(context);
  final from = router.state.uri;
  // The row this started from goes with the account, and its ref with it,
  // so the rest runs on the app's container.
  final container = ProviderScope.containerOf(context, listen: false);
  // Signing out of the account in charge hands the Chats tab over, which
  // stops a reply still being written: ask first, as for Open WebUI.
  if (_libreChatInCharge(container, account.id) &&
      !await _mayStopReply(
        context,
        container.read,
        guard: accountChangeReplyGuardProvider,
        stop: accountChangeStopRepliesProvider,
        confirm: () =>
            confirmSignOutStopsReply(context, anchorContext: anchorContext),
      )) {
    return;
  }
  try {
    final handedOver = await container
        .read(primaryAccountSwitcherProvider)
        .signOutOfLibreChat(account.id);
    if (handedOver) _openChatFrom(container, router, from);
  } catch (error, stackTrace) {
    DebugLogger.error(
      'librechat-sign-out-failed',
      scope: 'profile/accounts',
      error: error,
      stackTrace: stackTrace,
    );
    if (context.mounted) {
      UiUtils.showMessage(
        context,
        l10n.toolSignOutFailed,
        isError: true,
      );
    }
  }
}

/// [signOutOfLibreChatAccount] for the saved account [accountId], if it is
/// still there.
Future<void> signOutOfLibreChatAccountOf(
  BuildContext context,
  String accountId,
) async {
  final container = ProviderScope.containerOf(context, listen: false);
  final registry = await container.read(libreChatRegistryProvider.future);
  final account = registry.byId(accountId);
  if (account == null || !context.mounted) return;
  await signOutOfLibreChatAccount(context, account);
}

/// Forgets the saved LibreChat entry [unreadId] that could not be read, and
/// draws Accounts without it; the row it is removed from has asked.
Future<void> removeUnreadLibreChatAccount(
  BuildContext context,
  String unreadId,
) async {
  final container = ProviderScope.containerOf(context, listen: false);
  try {
    await container.read(libreChatAccountsProvider).removeUnread(unreadId);
  } catch (error, stackTrace) {
    DebugLogger.error(
      'librechat-unread-remove-failed',
      scope: 'profile/accounts',
      error: error,
      stackTrace: stackTrace,
    );
    if (context.mounted) {
      UiUtils.showMessage(
        context,
        _named(context, (l10n) => l10n.browserSignInRemove),
        isError: true,
      );
    }
  }
  await container
      .read(nativeSheetHydrationServiceProvider)
      .hydrateDetail(nativeAccountsDetailId);
}

/// Opens the connection page to add an account on the saved server
/// [serverId], or on a new one -- carrying on from [handoff] when the
/// account sheet checked the server first.
///
/// The router keeps a signed-in user away from sign-in pages unless an
/// account is being added, and it decides that as the page opens, so the
/// addition begins here; the page ends it when it goes. The page becomes
/// the router's location rather than being pushed: the router redirects
/// from its location, so over chat a finished sign-in would stay on screen,
/// and the new account's first, signed-out attempt would replace the stack.
void openAddAccount(
  BuildContext context,
  WidgetRef ref, {
  String? serverId,
  ServerConnectionHandoff? handoff,
}) {
  ref
      .read(accountAdditionOriginProvider.notifier)
      .begin(ref.read(primaryAccountProvider));
  context.goNamed(RouteNames.addServer, extra: handoff ?? serverId);
}

/// Opens the connection page for a first Open WebUI account, next to a
/// Hermes or Direct backend in use -- carrying on from [handoff] when the
/// account sheet checked the server first. With no account to come back to
/// there is no addition to begin.
void connectFirstOpenWebUiAccount(
  BuildContext context, {
  ServerConnectionHandoff? handoff,
}) => context.goNamed(RouteNames.serverConnection, extra: handoff);

/// Drops the added account whose sign-in never finished, which makes the
/// account it was added from active again, and returns to chat.
///
/// When it could not be dropped and is still there, signed out, the flow
/// stays open, with its Cancel: in chat, the router would only open that
/// account's sign-in again, without one. Returns false then, for the page to
/// say so.
Future<bool> abandonAddedAccount(BuildContext context, WidgetRef ref) async {
  final router = GoRouter.of(context);
  final container = ProviderScope.containerOf(context, listen: false);
  var left = false;
  try {
    left = addedFromDemo(container) != null
        ? await giveUpForDemo(container)
        : await ref.read(primaryAccountSwitcherProvider).abandonPendingSignIn();
  } catch (error, stackTrace) {
    DebugLogger.error(
      'abandon-added-account-failed',
      scope: 'auth/accounts',
      error: error,
      stackTrace: stackTrace,
    );
  }
  if (left) {
    // The page Cancel was on can be gone: the account in use again gets one of
    // its own when it has to sign in.
    if (isAuthLocation(router.state.matchedLocation)) router.go(Routes.chat);
    return true;
  }
  if (!context.mounted) return true;
  if (addedFromDemo(container) != null) return false;
  // Not dropped because a sign-in reached it is not still pending; read
  // again, not as last shown. Unreadable, it may be: stay.
  final stillPending = await ref
      .read(pendingSignInAbandonableProvider.future)
      .then((pending) => pending, onError: (Object _) => true);
  if (!context.mounted) return true;
  if (stillPending) return false;
  context.go(Routes.chat);
  return true;
}

/// Opens the account sheet to add an account or connection, on the tab for
/// [kind].
Future<void> showAddAccountSheet(
  BuildContext context,
  WidgetRef ref, {
  AccountKind kind = AccountKind.openWebUi,
}) => showAccountSheet(context, AddAccountRequest(kind));
