import 'dart:async';

import 'package:clock/clock.dart';
import 'package:flutter/widgets.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';

import 'package:conduit_core/database/chat_database_repository.dart'
    show ChatStorageKind, kChatStorageKindMetadataKey;
import 'package:conduit_core/features/hermes/models/hermes_session.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/features/navigation/providers/chat_opening.dart';
import 'package:conduit_core/features/navigation/providers/front_requests.dart';
import 'package:conduit_core/features/navigation/providers/listed_chat_name.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/primary_account_switcher.dart';

import '../../../core/utils/current_localizations.dart';
import '../../../platform/uncover_app.dart';
import '../../../platform/way_to_chat.dart';
import '../../../shared/services/navigation_service.dart';
import '../../../shared/utils/ui_utils.dart';
import '../../chat/widgets/chat_opening_page.dart';
import '../../hermes/widgets/hermes_chat_opening_page.dart';
import '../../hermes/widgets/hermes_session_tile.dart';
import '../../navigation/providers/conversation_selection_provider.dart';
import '../../navigation/providers/sidebar_providers.dart';
import '../../profile/widgets/account_actions.dart' as accounts;

import 'package:conduit_core/features/notifications/services/notification_tap_router.dart';
import 'package:conduit_core/providers/primary_account_providers.dart'
    show PrimaryAccountRef;

export 'package:conduit_core/features/notifications/services/notification_tap_router.dart';

part 'notification_tap_router.g.dart';

/// The app's [NotificationTapNavigator], acting on the root navigator.
///
/// What it shows, a reason that nothing opens included, shows in the app: on
/// the iPhone Settings and the in-app browser close over it. They close after
/// it is there: a wait before would let a newer tap or pick come first, and
/// this one go over that. A tap that ends with nothing to show leaves them.
class AppNotificationTapNavigator implements NotificationTapNavigator {
  AppNotificationTapNavigator(this._ref);

  final Ref _ref;

  /// The root navigator's context, once it is mounted. A cold-launch tap can
  /// arrive before it is.
  Future<BuildContext?> _context() async {
    for (var attempt = 0; attempt < 100; attempt++) {
      final context = NavigationService.context;
      if (context != null && context.mounted) return context;
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    return null;
  }

  @override
  Future<void>? untilWayClear() =>
      untilFrontIsFree(_ref.read(frontRequestsProvider));

  void _showMessage(String message) {
    final context = NavigationService.context;
    if (context == null || !context.mounted) return;
    UiUtils.showMessage(context, message, isError: true);
    unawaited(uncoverApp());
  }

  @override
  Future<bool> confirmSwitchStopsReply() async {
    // iOS asks nothing over a sheet.
    await uncoverApp();
    final context = await _context();
    if (context == null || !context.mounted) return false;
    return accounts.confirmSwitchStopsReply(context);
  }

  @override
  void openSignIn() {
    accounts.openActiveAccountSignIn(NavigationService.router);
    unawaited(uncoverApp());
  }

  @override
  void showOwnSignIn() => unawaited(uncoverApp());

  @override
  Future<bool> useHermesConnection(String connectionId) async {
    final context = await _context();
    if (context == null || !context.mounted) return false;
    final used = await accounts.useHermesConnectionReading(
      context,
      _ref.read,
      connectionId,
    );
    // It says why not.
    if (!used) unawaited(uncoverApp());
    return used;
  }

  @override
  Future<PrimarySwitchResult> useOpenWebUiForChats(
    String accountId, {
    required bool force,
    bool Function()? stillFrom,
  }) => _ref
      .read(primaryAccountSwitcherProvider)
      .useOpenWebUi(accountId, force: force, stillFrom: stillFrom);

  @override
  Object? chatChoice() => chosenChat(_ref.read);

  @override
  void showTargetUnavailable() =>
      _showMessage(currentAppLocalizations().notificationTargetUnavailable);

  @override
  void showChatGone(ChatGone why) {
    final l10n = currentAppLocalizations();
    _showMessage(switch (why) {
      ChatGone.temporary => l10n.notificationTemporaryChatGone,
      ChatGone.deleted => l10n.notificationDeviceChatGone,
      ChatGone.notLoaded => l10n.appIntentUnableOpenChat,
    });
  }

  @override
  void showError() {
    final l10n = currentAppLocalizations();
    _showMessage(l10n.namedActionFailed(l10n.accountsSwitch));
  }

  @override
  Future<void> openServerChat(
    ChatOpening chat, {
    required Future<String?> Function(ChatOpenAttempt page) ready,
    required bool Function() wanted,
    PrimaryAccountRef? account,
  }) async {
    var shown = false;
    final opened = await openChatOnItsPage(
      _ref.container,
      ChatOpening(
        kind: chat.kind,
        id: chat.id,
        title: openingTitle(
          listed: listedChatName(_ref.read, chat.id, account: account),
          told: chat.title,
        ),
      ),
      onShown: () {
        shown = true;
        _dismissSidebar();
        unawaited(uncoverApp());
      },
      attempt: (page) async {
        final id = await ready(page);
        return id == null
            ? ChatOpenTry.overtaken
            : _select(chat.kind, id, chat.title, page);
      },
      wanted: wanted,
      account: account,
    );
    // What another tap opened while the chat loaded stays in front.
    if (shown || !_ref.mounted || !wanted()) return;
    switch (opened) {
      case ChatOpenTry.opened:
        await _showChat();
      case ChatOpenTry.overtaken:
        break;
      case ChatOpenTry.failed:
        showChatGone(ChatGone.notLoaded);
    }
  }

  /// The chat list's selection flow: it waits for the account's storage,
  /// which a switch may still be settling, loads the chat (from the server
  /// when there is no copy here) and makes it the active conversation,
  /// clearing what belonged to the one it replaces.
  Future<ChatOpenTry> _select(
    ChatOpeningKind kind,
    String chatId,
    String title,
    ChatOpenAttempt page,
  ) async {
    final active = _ref.read(activeConversationProvider);
    if (active?.id == chatId &&
        isTemporaryChat(chatId) &&
        chatStorageKindOf(active) == null) {
      // A temporary chat only lives while it is open: nothing to load, and
      // another chat still loading must not take over from it.
      _ref.read(conversationSelectionProvider.notifier).cancel();
      return ChatOpenTry.opened;
    }
    final storage = kind == ChatOpeningKind.libreChat
        ? ChatStorageKind.libreChat
        : ChatStorageKind.openWebUi;
    Future<ChatOpenTry> select(String id) => selectForItsPage(
      _ref.container,
      _summary(id, title: title, storage: storage),
      page,
    );

    var result = await select(chatId);
    if (!_ref.mounted) return ChatOpenTry.overtaken;
    if (result == ChatOpenTry.failed && isTemporaryChat(chatId)) {
      // The server may have given the chat its own id since it was looked up.
      final (id: now, :gone) = await openableChatId(_ref, chatId);
      if (!_ref.mounted || !page.stillWanted) return ChatOpenTry.overtaken;
      if (gone != null) {
        showChatGone(gone);
        return ChatOpenTry.overtaken;
      }
      if (now != null && now != chatId) result = await select(now);
    }
    return result;
  }

  Conversation _summary(
    String id, {
    required String title,
    required ChatStorageKind storage,
  }) {
    final now = DateTime.now();
    return Conversation(
      id: id,
      title: title,
      createdAt: now,
      updatedAt: now,
      metadata: {kChatStorageKindMetadataKey: storage.name},
    );
  }

  Future<void> _showChat() async {
    final shown = NavigationService.navigateToChat();
    unawaited(uncoverApp());
    await shown;
    if (_ref.mounted) _dismissSidebar();
  }

  /// A phone's sidebar is no route: left open, it would cover what opened.
  void _dismissSidebar() =>
      _ref.read(sidebarOverlayDismissRequestProvider.notifier).request();

  Future<void> _finishSelection(NotificationSelectionAction action) async {
    switch (action) {
      case NotificationSelectionAction.navigate:
        await _showChat();
      case NotificationSelectionAction.ignore:
        break;
      case NotificationSelectionAction.unavailable:
        // Only a chat kept on this device answers so.
        _showMessage(currentAppLocalizations().notificationDeviceChatGone);
      case NotificationSelectionAction.error:
        showChatGone(ChatGone.notLoaded);
    }
  }

  /// A chat still loading opens nothing any more.
  void _dropOpening() {
    _ref.read(chatOpeningProvider.notifier).leave();
    _ref.read(conversationSelectionProvider.notifier).cancel();
  }

  @override
  void openChannel(String channelId, {String? threadId}) {
    // A chat still loading is not opened, and marked read, behind it.
    _dropOpening();
    NavigationService.navigateToChannel(channelId, threadId: threadId);
    _dismissSidebar();
    unawaited(uncoverApp());
  }

  @override
  Future<void> openHermesSession(
    String sessionId, {
    required String connectionId,
    required String title,
  }) async {
    final context = await _context();
    if (context == null || !context.mounted) return;
    _dismissSidebar();
    final opened = openHermesChatOnItsPage(
      _ref.container,
      sessionId: sessionId,
      title: openingTitle(
        listed: listedHermesName(_ref, sessionId, connectionId: connectionId),
        told: title,
      ),
      open: ({stillWanted, onFailed}) => _openHermesSession(
        context,
        sessionId,
        connectionId: connectionId,
        title: title,
        stillWanted: stillWanted,
        onFailed: onFailed,
      ),
    );
    unawaited(uncoverApp());
    await opened;
  }

  Future<HermesSessionOpenOutcome> _openHermesSession(
    BuildContext context,
    String sessionId, {
    required String connectionId,
    required String title,
    bool Function()? stillWanted,
    void Function(Object error)? onFailed,
  }) async {
    const overtaken = HermesSessionOpenOutcome.overtaken;
    // Claimed before anything is waited for: a chat picked meanwhile wins.
    final navigation = _ref.read(hermesSessionNavigationEpochProvider.notifier);
    final opening = _ref.read(hermesOpeningSessionIdProvider.notifier);
    final open = beginHermesClaimedOpen(navigation, opening);
    HermesSessionOpenOutcome unread(HermesSessionOpenOutcome outcome) {
      endHermesOpenUnread(navigation, opening, open.cancelToken);
      return outcome;
    }

    // A switch rebuilds the service; a cold start may still be loading it.
    final deadline = clock.now().add(const Duration(seconds: 5));
    while (_ref.read(hermesApiServiceProvider) == null) {
      if (open.cancelToken.isCancelled) return unread(overtaken);
      if (clock.now().isAfter(deadline)) {
        return unread(HermesSessionOpenOutcome.failed);
      }
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    if (!_hermesConnectionInUse(connectionId)) return unread(overtaken);
    var sessionTitle = title;
    try {
      final sessions = await _ref
          .read(hermesSessionsProvider.future)
          .timeout(const Duration(seconds: 3));
      for (final session in sessions) {
        if (session.id == sessionId) {
          sessionTitle = session.title;
          break;
        }
      }
    } catch (_) {
      // The list only names the session; it opens without it.
    }
    // Opening reads whichever connection is in use. Another tap, or the
    // user, may have switched while the list loaded, and the session id
    // means nothing there.
    if (!context.mounted || !_hermesConnectionInUse(connectionId)) {
      return unread(overtaken);
    }
    return openHermesSessionReading(
      context,
      _ref.read,
      HermesSessionSummary(id: sessionId, title: sessionTitle),
      invalidate: _ref.invalidate,
      begun: open,
      stillWanted: stillWanted,
      onFailed: onFailed,
    );
  }

  /// Whether [connectionId] is the Hermes connection in use, its service
  /// built for it.
  bool _hermesConnectionInUse(String connectionId) =>
      _ref.read(hermesActiveConnectionIdProvider) == connectionId &&
      _ref.read(hermesApiServiceProvider)?.config.connectionId == connectionId;

  @override
  void openOpenWebUiScheduledTask(String taskId, {required String accountId}) =>
      _push(
        RouteNames.scheduledTaskDetail,
        path: {'id': taskId},
        query: {'account': accountId},
      );

  void _push(
    String name, {
    Map<String, String> path = const {},
    Map<String, String> query = const {},
  }) {
    // A chat still loading would open over it.
    _dropOpening();
    unawaited(
      NavigationService.router.pushNamed<void>(
        name,
        pathParameters: path,
        queryParameters: query,
      ),
    );
    unawaited(uncoverApp());
  }

  @override
  void openCalendarEvent(
    String eventId, {
    required int startAtNs,
    required String accountId,
  }) => _push(
    RouteNames.calendar,
    query: {'event': eventId, 'start': '$startAtNs', 'account': accountId},
  );

  @override
  void openHermesJobs() => _push(RouteNames.hermesJobs);

  @override
  Future<void> openDirectConversation(
    String conversationId, {
    required String title,
  }) async {
    final active = _ref.read(activeConversationProvider);
    if (active?.id == conversationId) {
      // Still open, or a temporary chat that only lives while it is.
      await _showChat();
      return;
    }
    final result = await _ref
        .read(conversationSelectionProvider.notifier)
        .select(
          _summary(
            conversationId,
            title: title,
            storage: ChatStorageKind.directLocal,
          ),
        );
    if (!_ref.mounted) return;
    await _finishSelection(
      notificationSelectionAction(result.disposition, direct: true),
    );
  }

  @override
  Future<PrimarySwitchResult> useLibreChatForChats(
    String accountId, {
    required bool force,
    bool Function()? stillFrom,
  }) => _ref
      .read(primaryAccountSwitcherProvider)
      .useLibreChat(accountId, force: force, stillFrom: stillFrom);
}

/// The app's notification tap router. keepAlive: taps arrive any time.
@Riverpod(keepAlive: true)
NotificationTapRouter notificationTapRouter(Ref ref) =>
    NotificationTapRouter(ref, AppNotificationTapNavigator(ref));
