import 'package:clock/clock.dart';
import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/auth/auth_state_manager.dart' show AuthStatus;
import 'package:conduit_core/database/database_provider.dart'
    show chatDatabaseRepositoryProvider;
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart'
    show authStatusProvider;
import 'package:conduit_core/features/calendar/calendar_reminders.dart'
    show calendarAlertOf;
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/providers/hermes_sessions_on_screen.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart'
    show
        LibreChatNeedsSignIn,
        activeLibreChatAccountProvider,
        libreChatDatabaseProvider,
        libreChatSessionProvider;
import 'package:conduit_core/features/notifications/models/app_notification.dart';
import 'package:conduit_core/features/notifications/models/notification_scope.dart';
import 'package:conduit_core/features/notifications/services/cp1_notification_mapper.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/providers/openwebui_accounts_controller.dart';
import 'package:conduit_core/providers/account_change_superseded.dart';
import 'package:conduit_core/providers/primary_account_providers.dart'
    show PrimaryAccountRef, primaryAccountProvider;
import 'package:conduit_core/providers/primary_account_switcher.dart';
import 'package:conduit_core/utils/debug_logger.dart';

import 'package:conduit_core/features/navigation/providers/conversation_selection.dart';
import 'package:conduit_core/features/navigation/providers/front_requests.dart';

import '../models/notification_tap.dart';

enum NotificationSelectionAction { navigate, ignore, unavailable, error }

NotificationSelectionAction notificationSelectionAction(
  ConversationSelectionDisposition disposition, {
  required bool direct,
}) => switch (disposition) {
  ConversationSelectionDisposition.committed =>
    NotificationSelectionAction.navigate,
  // Something else was opened, or the account changed: the chat is not gone.
  ConversationSelectionDisposition.canceled =>
    NotificationSelectionAction.ignore,
  ConversationSelectionDisposition.failed =>
    direct
        ? NotificationSelectionAction.unavailable
        : NotificationSelectionAction.error,
};

enum NotificationAdmission { open, wait, signIn, stop }

NotificationAdmission notificationAdmission(
  AuthStatus status, {
  required bool accountInUse,
}) {
  if (!accountInUse) return NotificationAdmission.stop;
  return switch (status) {
    AuthStatus.authenticated => NotificationAdmission.open,
    AuthStatus.unauthenticated ||
    AuthStatus.tokenExpired ||
    AuthStatus.credentialError => NotificationAdmission.signIn,
    AuthStatus.error => NotificationAdmission.stop,
    AuthStatus.initial || AuthStatus.loading => NotificationAdmission.wait,
  };
}

enum NotificationDestination {
  chat,
  channel,
  task,
  calendarEvent,
  session,
  jobs,
  direct,
  libreChat,
}

/// Validate the kind before switching account. Only legacy taps omit scope.
({NotificationScope? scope, NotificationDestination destination})?
notificationDestination(NotificationKind kind, String? rawScope) {
  final scope = NotificationScope.tryParse(rawScope);
  if (rawScope != null && scope == null) return null;
  // A waiting prompt opens its chat, where its card is.
  final reply =
      kind == NotificationKind.chatCompletion ||
      kind == NotificationKind.replyFailed ||
      kind == NotificationKind.chatWaiting;
  final task =
      kind == NotificationKind.scheduledTask ||
      kind == NotificationKind.scheduledTaskFailed;
  final destination = switch (scope) {
    OpenWebUiNotificationScope() ||
    null when reply => NotificationDestination.chat,
    OpenWebUiNotificationScope() || null
        when kind == NotificationKind.channelMessage =>
      NotificationDestination.channel,
    OpenWebUiNotificationScope() when task => NotificationDestination.task,
    OpenWebUiNotificationScope() when kind == NotificationKind.calendarAlert =>
      NotificationDestination.calendarEvent,
    HermesNotificationScope() when reply => NotificationDestination.session,
    HermesNotificationScope() when task => NotificationDestination.jobs,
    DirectNotificationScope() when reply => NotificationDestination.direct,
    LibreChatNotificationScope() when reply =>
      NotificationDestination.libreChat,
    _ => null,
  };
  return destination == null ? null : (scope: scope, destination: destination);
}

/// What opening a tapped notification needs from the screen: asking,
/// telling, and going places. [NotificationTapRouter] decides what to do;
/// this does it.
abstract interface class NotificationTapNavigator {
  /// Completes once nothing the user has half done, such as a dialog with
  /// words typed into it, would hide or lose to what opens. Says that
  /// something is in the way; null when nothing is.
  Future<void>? untilWayClear();

  /// Asks whether to switch accounts although that stops a reply still being
  /// written, as the Accounts page asks.
  Future<bool> confirmSwitchStopsReply();

  /// Opens sign-in for the active account, which a switch left signed out.
  void openSignIn();

  /// Clears what lies over the app, which shows a sign-in of its own.
  void showOwnSignIn();

  /// Makes [connectionId] the Hermes connection in use, with Hermes on, as
  /// the Accounts page does. Returns whether it is.
  Future<bool> useHermesConnection(String connectionId);

  /// While LibreChat owns the Chats tab: gives the tab back to Open WebUI
  /// with [accountId] in use, as the Accounts page does. [force] stops a
  /// reply still being written.
  /// [stillFrom] is asked at the switch's turn, as
  /// [PrimaryAccountSwitcher.useOpenWebUi] asks it.
  Future<PrimarySwitchResult> useOpenWebUiForChats(
    String accountId, {
    required bool force,
    bool Function()? stillFrom,
  });

  /// What the user has chosen to see: it changes when another chat or New
  /// Chat is chosen, and not when the open chat takes its server's id. A chat
  /// looked up for a while does not open over it.
  Object? chatChoice();

  /// Says the notification's account or connection is no longer here.
  void showTargetUnavailable();

  /// Says why the notification's chat can't be opened.
  void showChatGone(ChatGone why);

  /// Says the notification could not be opened.
  void showError();

  /// Opens chat [chatId] of the active Open WebUI account. [stillLatest]
  /// says whether no other notification was tapped since: one that opened a
  /// channel changes no [chatChoice].
  Future<void> openOpenWebUiChat(
    String chatId, {
    bool Function()? stillLatest,
  });

  /// Opens channel [channelId] of the active Open WebUI account, at the
  /// thread under message [threadId] when given.
  void openChannel(String channelId, {String? threadId});

  /// Opens scheduled task [taskId] of Open WebUI account [accountId], which
  /// was just made the active one; the task's page refuses it once another
  /// account is.
  void openOpenWebUiScheduledTask(String taskId, {required String accountId});

  /// Opens the occurrence of calendar event [eventId] starting at
  /// [startAtNs] in Open WebUI account [accountId], which was just made the
  /// active one; the calendar refuses it once another account is.
  void openCalendarEvent(
    String eventId, {
    required int startAtNs,
    required String accountId,
  });

  /// Opens session [sessionId] of the Hermes connection [connectionId], which
  /// was just put in use; nothing, when another connection took its place
  /// meanwhile. [title] is the notification's, for when the session list
  /// doesn't say.
  Future<void> openHermesSession(
    String sessionId, {
    required String connectionId,
    required String title,
  });

  /// Opens the Hermes scheduled tasks of the connection in use.
  void openHermesJobs();

  /// Opens the on-device conversation [conversationId], or says it is gone.
  /// A temporary chat that is open is shown.
  Future<void> openDirectConversation(
    String conversationId, {
    required String title,
  });

  /// Gives the Chats tab to LibreChat with [accountId] in use, as the
  /// Accounts page does. [force] stops a reply still being written.
  /// [stillFrom] is asked at the switch's turn, as
  /// [PrimaryAccountSwitcher.useLibreChat] asks it.
  Future<PrimarySwitchResult> useLibreChatForChats(
    String accountId, {
    required bool force,
    bool Function()? stillFrom,
  });

  /// Opens chat [conversationId] of the LibreChat account in use.
  Future<void> openLibreChatConversation(
    String conversationId, {
    required String title,
  });
}

/// Opens what a tapped notification points at, in the account or connection
/// that posted it.
///
/// A notification of an Open WebUI account that isn't active switches to it
/// first, asking and signing in exactly as switching from the Accounts page
/// does. A Hermes one switches connection first. A Direct one opens the
/// on-device conversation. One whose account or connection was removed says
/// so and stays where the app is.
class NotificationTapRouter {
  NotificationTapRouter(
    this._ref,
    this._navigator, {
    Duration settleTimeout = const Duration(seconds: 5),
  }) : _settleTimeout = settleTimeout;

  final Ref _ref;
  final NotificationTapNavigator _navigator;
  final Duration _settleTimeout;

  /// Opens a tapped system notification.
  Future<void> openTap(NotificationTap tap) => _open(
    kind: tap.kind,
    scope: tap.scope,
    sourceId: tap.sourceId,
    threadId: tap.thread,
    title: '',
  );

  /// Opens [notification], as the "View" action of its in-app banner does.
  Future<void> openNotification(AppNotification notification) => _open(
    kind: notification.kind,
    scope: notification.scope,
    sourceId: notification.sourceId,
    threadId: notification.threadId,
    title: notification.title,
  );

  /// Opens a tapped push: the decrypted `cp/1` [payload] of the subscription
  /// for [scope]. Returns false, opening nothing, when it isn't a valid
  /// payload.
  Future<bool> openCp1(Object? payload, {required String scope}) async {
    final notification = appNotificationFromCp1(payload, scope: scope);
    if (notification == null) return false;
    await openNotification(notification);
    return true;
  }

  Future<void> _open({
    required NotificationKind kind,
    required String? scope,
    required String sourceId,
    required String title,
    String? threadId,
  }) async {
    // Fire-and-forget from tap streams / cold launch — never let a navigation
    // failure surface as an uncaught async error.
    try {
      final target = notificationDestination(kind, scope);
      if (target == null || sourceId.isEmpty) return;
      final request = _ref
          .read(frontRequestsProvider)
          .ask(_navigator.chatChoice);
      // Before an account is switched: what is half done belongs to this one.
      // Nothing in the way, nothing waits: a pick made next comes after it.
      if (_navigator.untilWayClear() case final wait?) {
        await wait;
        if (!_ref.mounted || !request.stands) return;
      }
      switch (target.scope) {
        case OpenWebUiNotificationScope(:final accountId):
          if (!await _enterOpenWebUiAccount(accountId) ||
              !_accountInUse(accountId)) {
            return;
          }
        case HermesNotificationScope(:final connectionId):
          if (!await _enterHermesConnection(connectionId)) return;
        case LibreChatNotificationScope(:final accountId):
          if (!await _enterLibreChatAccount(accountId)) return;
        case DirectNotificationScope() || null:
          break;
      }
      // Another notification may have been tapped while the account settled.
      if (!_ref.mounted || !request.isNewest) return;
      switch (target.destination) {
        case NotificationDestination.channel:
          _navigator.openChannel(sourceId, threadId: threadId);
        case NotificationDestination.task:
          if (target.scope case OpenWebUiNotificationScope(:final accountId)) {
            _navigator.openOpenWebUiScheduledTask(
              sourceId,
              accountId: accountId,
            );
          }
        case NotificationDestination.calendarEvent:
          final alert = calendarAlertOf(sourceId);
          final accountId = switch (target.scope) {
            OpenWebUiNotificationScope(:final accountId) => accountId,
            _ => null,
          };
          if (alert == null || accountId == null) return;
          _navigator.openCalendarEvent(
            alert.eventId,
            startAtNs: alert.startAtNs,
            accountId: accountId,
          );
        case NotificationDestination.chat:
          final choice = _navigator.chatChoice();
          final chat = await _openableChat(sourceId);
          // Another chat was chosen, or another notification tapped, since.
          if (!_ref.mounted ||
              !request.isNewest ||
              _navigator.chatChoice() != choice) {
            return;
          }
          if (target.scope case OpenWebUiNotificationScope(
            :final accountId,
          ) when !_accountInUse(accountId)) {
            return;
          }
          if (chat.gone case final why?) {
            _navigator.showChatGone(why);
            return;
          }
          await _navigator.openOpenWebUiChat(
            chat.id!,
            stillLatest: () => request.isNewest,
          );
        case NotificationDestination.jobs:
          // The jobs page reads whichever connection is in use: another may
          // have taken over while this one was being switched to.
          final connectionId =
              (target.scope as HermesNotificationScope).connectionId;
          if (_ref.read(hermesActiveConnectionIdProvider) != connectionId ||
              !_ref.read(hermesEnabledProvider)) {
            return;
          }
          _navigator.openHermesJobs();
        case NotificationDestination.session:
          // Asked in the open temporary chat, it is read there.
          final asking = _ref.read(openTemporaryChatHermesSessionProvider);
          if (asking?.sessionId == sourceId) {
            await _navigator.openDirectConversation(
              asking!.chatId,
              title: title,
            );
            return;
          }
          await _navigator.openHermesSession(
            sourceId,
            connectionId:
                (target.scope as HermesNotificationScope).connectionId,
            title: title,
          );
        case NotificationDestination.direct:
          // A chat kept on the device never has a `local:` id.
          if (isTemporaryChat(sourceId) &&
              _ref.read(activeConversationProvider)?.id != sourceId) {
            _navigator.showChatGone(ChatGone.temporary);
            return;
          }
          await _navigator.openDirectConversation(sourceId, title: title);
        case NotificationDestination.libreChat:
          await _navigator.openLibreChatConversation(sourceId, title: title);
      }
    } catch (e, st) {
      DebugLogger.error(
        'notification deep-link failed',
        error: e,
        stackTrace: st,
        scope: 'notifications/center',
      );
    }
  }

  /// [chatId] as it opens now ([openableChatId]). One with a `local:` id is
  /// looked up in the account's store, which a switch or a cold launch may
  /// still be opening: waited for as long as a chat with its server's id does.
  Future<({String? id, ChatGone? gone})> _openableChat(String chatId) async {
    if (!isTemporaryChat(chatId)) return (id: chatId, gone: null);
    final deadline = clock.now().add(
      _ref.read(conversationSelectionTimeoutProvider),
    );
    while (_ref.read(activeConversationProvider)?.id != chatId &&
        _ref.read(chatDatabaseRepositoryProvider).openWebUiLocation == null &&
        clock.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
      if (!_ref.mounted) return (id: null, gone: ChatGone.notLoaded);
    }
    return openableChatId(_ref, chatId);
  }

  PrimaryAccountRef _inCharge() => _ref.read(primaryAccountProvider);

  bool _accountInUse(String accountId) =>
      _ref.mounted &&
      _ref.read(primaryAccountKindProvider) == PrimaryAccountKind.openWebUi &&
      _ref.read(settledActiveAccountIdProvider) == accountId;

  /// Makes [accountId] active and signed in. Returns whether it is, having
  /// said why not when it was removed or the switch failed.
  Future<bool> _enterOpenWebUiAccount(String accountId) async {
    // The switch is asked for before anything is waited for: a pick made
    // after the tap comes after it.
    if (_ref.read(primaryAccountKindProvider) == PrimaryAccountKind.libreChat) {
      return _takeTabFromLibreChat(accountId);
    }
    final OpenWebUiAccountChangeResult? result;
    try {
      final switcher = _ref.read(primaryAccountSwitcherProvider);
      result = await pickAccountConfirming(
        ({required force, stillFrom}) => switcher.switchOpenWebUi(
          accountId,
          force: force,
          stillFrom: stillFrom,
        ),
        blocked: OpenWebUiAccountChangeResult.blockedByActiveReply,
        inCharge: _inCharge,
        confirmStopReply: _navigator.confirmSwitchStopsReply,
      );
    } on AccountNotSaved {
      _navigator.showTargetUnavailable();
      return false;
    } on AccountChangeSuperseded {
      return false;
    } catch (error, stackTrace) {
      DebugLogger.error(
        'account-switch-failed',
        scope: 'notifications/center',
        error: error,
        stackTrace: stackTrace,
      );
      _navigator.showError();
      return false;
    }
    switch (result) {
      case null || OpenWebUiAccountChangeResult.blockedByActiveReply:
        return false;
      case OpenWebUiAccountChangeResult.needsSignIn:
        await _openSignInFor(accountId);
        return false;
      case OpenWebUiAccountChangeResult.done ||
          OpenWebUiAccountChangeResult.alreadyActive:
        return _awaitSettledAccount(accountId);
    }
  }

  /// While LibreChat owns the Chats tab, Open WebUI is parked and none of its
  /// accounts is in use: [accountId] takes the tab back the way the accounts
  /// page does, so the tab and the account in use agree.
  Future<bool> _takeTabFromLibreChat(String accountId) async {
    final PrimarySwitchResult? result;
    try {
      result = await pickAccountConfirming(
        ({required force, stillFrom}) => _navigator.useOpenWebUiForChats(
          accountId,
          force: force,
          stillFrom: stillFrom,
        ),
        blocked: PrimarySwitchResult.blockedByActiveReply,
        inCharge: _inCharge,
        confirmStopReply: _navigator.confirmSwitchStopsReply,
      );
    } on AccountChangeSuperseded {
      return false;
    } catch (error, stackTrace) {
      DebugLogger.error(
        'primary-switch-failed',
        scope: 'notifications/center',
        error: error,
        stackTrace: stackTrace,
      );
      _navigator.showError();
      return false;
    }
    switch (result) {
      case PrimarySwitchResult.unknownAccount:
        _navigator.showTargetUnavailable();
        return false;
      case null || PrimarySwitchResult.blockedByActiveReply:
        return false;
      case PrimarySwitchResult.done:
        final entries = await _ref.read(openWebUiAccountsProvider.future);
        if (!_ref.mounted) return false;
        if (!entries.any((entry) => entry.id == accountId && entry.hasSession)) {
          await _openSignInFor(accountId);
          return false;
        }
        if (!await _awaitSettledAccount(accountId)) return false;
        // A saved session can still be refused once the account is in use:
        // the switch from LibreChat doesn't say so.
        switch (await _awaitSignedIn(accountId)) {
          case true:
            return true;
          case false:
            if (_accountInUse(accountId)) _navigator.openSignIn();
            return false;
          case null:
            return false;
        }
    }
  }

  /// Opens sign-in for [accountId] only once it is the account in use and its
  /// auth says it needs one. A switch that another auth attempt overtook
  /// reports the same as a signed-out account, and opens nothing.
  Future<void> _openSignInFor(String accountId) async {
    if (await _awaitSettledAccount(accountId) &&
        await _awaitSignedIn(accountId) == false) {
      _navigator.openSignIn();
    }
  }

  /// Whether [accountId] is signed in, once its auth has settled: false
  /// when it needs a sign-in. Null when there is nothing to open or ask: the
  /// server couldn't be reached (the app shows that itself, with a retry),
  /// another account or LibreChat took over meanwhile, or nothing settled in
  /// time. The auth status is the active account's, so it only counts while
  /// [accountId] still is.
  Future<bool?> _awaitSignedIn(String accountId) async {
    final deadline = clock.now().add(_settleTimeout);
    while (true) {
      if (!_ref.mounted) return null;
      switch (notificationAdmission(
        _ref.read(authStatusProvider),
        accountInUse: _accountInUse(accountId),
      )) {
        case NotificationAdmission.open:
          return true;
        case NotificationAdmission.signIn:
          return false;
        case NotificationAdmission.stop:
          return null;
        case NotificationAdmission.wait:
          break;
      }
      if (clock.now().isAfter(deadline)) return null;
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
  }

  /// Waits for the switch to [accountId] to settle, so the chat opens from
  /// that account's storage. False when it doesn't in time.
  Future<bool> _awaitSettledAccount(String accountId) async {
    final deadline = clock.now().add(_settleTimeout);
    while (!_accountInUse(accountId)) {
      if (!_ref.mounted || clock.now().isAfter(deadline)) return false;
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    return true;
  }

  bool _libreChatInUse(String accountId) =>
      _ref.mounted &&
      _ref.read(primaryAccountKindProvider) == PrimaryAccountKind.libreChat &&
      _ref.read(activeLibreChatAccountProvider)?.id == accountId;

  /// Gives the Chats tab to LibreChat with [accountId] in use, asking first
  /// when that stops a reply, as the Accounts page does. Returns whether
  /// that account is in use with its chats ready to open.
  Future<bool> _enterLibreChatAccount(String accountId) async {
    if (_libreChatInUse(accountId)) return _awaitLibreChatChats(accountId);
    final PrimarySwitchResult? result;
    try {
      result = await pickAccountConfirming(
        ({required force, stillFrom}) => _navigator.useLibreChatForChats(
          accountId,
          force: force,
          stillFrom: stillFrom,
        ),
        blocked: PrimarySwitchResult.blockedByActiveReply,
        inCharge: _inCharge,
        confirmStopReply: _navigator.confirmSwitchStopsReply,
      );
    } on AccountChangeSuperseded {
      return false;
    } catch (error, stackTrace) {
      DebugLogger.error(
        'primary-switch-failed',
        scope: 'notifications/center',
        error: error,
        stackTrace: stackTrace,
      );
      _navigator.showError();
      return false;
    }
    switch (result) {
      case PrimarySwitchResult.unknownAccount:
        _navigator.showTargetUnavailable();
        return false;
      case null || PrimarySwitchResult.blockedByActiveReply:
        return false;
      case PrimarySwitchResult.done:
        return _awaitLibreChatChats(accountId);
    }
  }

  /// Waits for [accountId]'s session to load and its chats' database to
  /// open, which a switch or a cold launch leaves under way. False when it
  /// needs a sign-in (the app asks for one itself), another account takes
  /// over, or nothing settles in time.
  Future<bool> _awaitLibreChatChats(String accountId) async {
    final deadline = clock.now().add(_settleTimeout);
    while (true) {
      if (!_libreChatInUse(accountId)) return false;
      if (_ref.read(libreChatDatabaseProvider) != null) return true;
      // Not while it is read again, as after a sign-in.
      if (_ref.read(libreChatSessionProvider) case AsyncData(
        value: LibreChatNeedsSignIn(),
        isLoading: false,
      )) {
        _navigator.showOwnSignIn();
        return false;
      }
      if (clock.now().isAfter(deadline)) return false;
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
  }

  /// Makes [connectionId] the Hermes connection in use, with Hermes on.
  Future<bool> _enterHermesConnection(String connectionId) async {
    final connections = _ref.read(hermesConnectionsProvider);
    if (!connections.any((connection) => connection.id == connectionId)) {
      _navigator.showTargetUnavailable();
      return false;
    }
    if (_ref.read(hermesActiveConnectionIdProvider) == connectionId &&
        _ref.read(hermesEnabledProvider)) {
      return true;
    }
    return _navigator.useHermesConnection(connectionId);
  }
}
