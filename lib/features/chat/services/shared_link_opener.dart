import 'dart:async';

import 'package:conduit/features/chat/widgets/chat_opening_page.dart';
import 'package:conduit/features/navigation/providers/conversation_selection_provider.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/shared/services/navigation_service.dart';
import 'package:conduit/shared/utils/external_link_launcher.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:conduit/shared/widgets/themed_dialogs.dart';
import 'package:conduit_core/features/channels/utils/channel_link_target.dart'
    show openWebUiServerInCharge;
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show ChatLink, OwnChatLink, SharedChatLink, parseChatLink;
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart'
    show activeLibreChatAccountProvider;
import 'package:conduit_core/features/navigation/providers/chat_opening.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart'
    show PrimaryAccountKind, primaryAccountKindProvider;
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// Opens [url] here when it is the link of a chat, shared or the user's own,
/// on a server of the user's ([openLinkedChat]). False when it is any other
/// link, which the caller opens as it opens links: any site may have a `/c/`
/// or `/s/` path.
Future<bool> openTappedChatLink(
  BuildContext context,
  String url, {
  required String scope,
}) async {
  final link = parseChatLink(url);
  return link != null && await openLinkedChat(context, link, scope: scope);
}

/// Opens [link]'s chat on the chat page, or says why it does not open.
/// False when no saved account is on its server: nothing was asked of it, and
/// what becomes of the link is the caller's.
///
/// Another page opened meanwhile stays: the chat neither opens nor says
/// anything over it. [onOpened] runs as soon as the chat is open.
Future<bool> openLinkedChat(
  BuildContext context,
  ChatLink link, {
  required String scope,
  VoidCallback? onOpened,
}) async {
  final container = ProviderScope.containerOf(context, listen: false);
  final opening = switch (link) {
    OwnChatLink(:final chatId) => await _openOnItsPage(
      container,
      ChatOpeningKind.openWebUi,
      chatId,
      (chats, page) => chats.selectLink(link, page: page),
    ),
    SharedChatLink() => await _open(
      container,
      (chats) => chats.selectLink(link),
    ),
  };
  if (opening == SharedLinkOpening.opened) onOpened?.call();
  if (opening == SharedLinkOpening.noAccount) return false;
  // The row the link was tapped in can be gone by now.
  final page = context.mounted ? context : NavigationService.context;
  if (page == null || !page.mounted) return true;
  final own = link is OwnChatLink;
  if (opening == SharedLinkOpening.otherAccount) {
    final l10n = AppLocalizations.of(page)!;
    final browser = await ThemedDialogs.confirm(
      page,
      title: own
          ? l10n.chatLinkOtherAccountTitle
          : l10n.sharedLinkOtherAccountTitle,
      message: l10n.sharedLinkOtherAccountMessage(link.server.host),
      confirmText: l10n.videoOpenInBrowser,
    );
    if (browser) await launchExternalLink('${link.url}', scope: scope);
    return true;
  }
  _sayWhyNot(
    page,
    opening,
    server: link.server.host,
    own: own,
    retry: (page) => openLinkedChat(page, link, scope: scope),
  );
  return true;
}

/// [openLinkedChat] for a chat's id alone (`conduit://chat/{id}`): one of the
/// account in charge, or one kept on this device.
Future<void> openChatById(BuildContext context, String chatId) async {
  final container = ProviderScope.containerOf(context, listen: false);
  final opening = await _openOnItsPage(
    container,
    container.read(primaryAccountKindProvider) == PrimaryAccountKind.libreChat
        ? ChatOpeningKind.libreChat
        : ChatOpeningKind.openWebUi,
    chatId,
    (chats, page) => chats.selectById(chatId, page: page),
  );
  final page = context.mounted ? context : NavigationService.context;
  if (page == null || !page.mounted) return;
  final server =
      container.read(primaryAccountKindProvider) == PrimaryAccountKind.libreChat
      ? container.read(activeLibreChatAccountProvider)?.server.baseUrl
      : openWebUiServerInCharge(container)?.url;
  _sayWhyNot(
    page,
    opening,
    server: Uri.tryParse(server ?? '')?.host ?? '',
    own: true,
    retry: (page) => openChatById(page, chatId),
  );
}

/// [_open] for a chat of the user's own, on its page once it has to be waited
/// for: a reason said there is not said again.
Future<SharedLinkOpening> _openOnItsPage(
  ProviderContainer container,
  ChatOpeningKind kind,
  String chatId,
  Future<SharedLinkOpening> Function(
    ConversationSelectionController chats,
    ChatOpenAttempt page,
  )
  select,
) async {
  var opening = SharedLinkOpening.canceled;
  final opened = await openChatOnItsPage(
    container,
    ChatOpening(
      kind: kind,
      id: chatId,
      title: listedChatTitle(container, chatId),
    ),
    attempt: (page) async {
      opening = await _open(container, (chats) => select(chats, page));
      switch (opening) {
        case SharedLinkOpening.opened:
          return ChatOpenTry.opened;
        case SharedLinkOpening.canceled:
          return page.overtaken();
        case SharedLinkOpening.noAccount || SharedLinkOpening.otherAccount:
          return ChatOpenTry.overtaken;
        case SharedLinkOpening.unavailable ||
            SharedLinkOpening.signedOut ||
            SharedLinkOpening.offline ||
            SharedLinkOpening.failed:
          page.failed(opening, again: opening != SharedLinkOpening.unavailable);
          return ChatOpenTry.failed;
      }
    },
  );
  return switch (opening) {
    SharedLinkOpening.noAccount || SharedLinkOpening.otherAccount => opening,
    _ => switch (opened) {
      ChatOpenTry.opened => SharedLinkOpening.opened,
      ChatOpenTry.overtaken => SharedLinkOpening.canceled,
      ChatOpenTry.failed => opening,
    },
  };
}

/// What came of [select], with the chat page shown once it opened a chat.
Future<SharedLinkOpening> _open(
  ProviderContainer container,
  Future<SharedLinkOpening> Function(ConversationSelectionController) select,
) async {
  final selection = container.read(conversationSelectionProvider.notifier);
  final stopWatching = NavigationService.watchLeaving(selection.cancelShared);
  final SharedLinkOpening opening;
  try {
    opening = await select(selection);
  } finally {
    stopWatching();
  }
  if (opening == SharedLinkOpening.opened) {
    NavigationService.router.go(Routes.chat);
  }
  return opening;
}

/// Says why a chat of [server]'s did not open, [own] or a shared one. Nothing
/// for one that opened, or that gave way to another page.
void _sayWhyNot(
  BuildContext page,
  SharedLinkOpening opening, {
  required String server,
  required bool own,
  required Future<void> Function(BuildContext page) retry,
}) {
  late final l10n = AppLocalizations.of(page)!;
  void say(String message, {bool again = false}) => AdaptiveSnackBar.show(
    page,
    message: message,
    type: AdaptiveSnackBarType.error,
    action: again ? l10n.retry : null,
    onActionPressed: again
        ? () {
            final page = NavigationService.context;
            if (page != null) unawaited(retry(page));
          }
        : null,
  );
  switch (opening) {
    case SharedLinkOpening.unavailable:
      say(own ? l10n.chatLinkUnavailable : l10n.sharedLinkUnavailable);
    case SharedLinkOpening.signedOut:
      say(l10n.answerErrorSignedOut(server));
    case SharedLinkOpening.offline:
      say(
        own
            ? l10n.chatLinkNotOnDevice(server)
            : l10n.answerErrorUnreachable(server),
        again: true,
      );
    case SharedLinkOpening.failed:
      say(l10n.openWebUiElicitationOpenLinkFailed, again: true);
    case SharedLinkOpening.opened ||
        SharedLinkOpening.canceled ||
        SharedLinkOpening.noAccount ||
        SharedLinkOpening.otherAccount:
  }
}
