import 'dart:async';

import 'package:conduit/features/navigation/providers/conversation_selection_provider.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/shared/services/navigation_service.dart';
import 'package:conduit/shared/utils/external_link_launcher.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:conduit/shared/widgets/themed_dialogs.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show ChatLink, OwnChatLink, parseChatLink;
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
/// anything over it.
Future<bool> openLinkedChat(
  BuildContext context,
  ChatLink link, {
  required String scope,
}) async {
  final container = ProviderScope.containerOf(context, listen: false);
  final selection = container.read(conversationSelectionProvider.notifier);
  final stopWatching = NavigationService.watchLeaving(selection.cancelShared);
  final SharedLinkOpening opening;
  try {
    opening = await selection.selectLink(link);
  } finally {
    stopWatching();
  }
  if (opening == SharedLinkOpening.noAccount) return false;
  if (opening == SharedLinkOpening.opened) {
    NavigationService.router.go(Routes.chat);
    return true;
  }
  if (opening == SharedLinkOpening.canceled) return true;
  // The row the link was tapped in can be gone by now.
  final page = context.mounted ? context : NavigationService.context;
  if (page == null || !page.mounted) return true;
  final l10n = AppLocalizations.of(page)!;
  final server = link.server.host;
  final own = link is OwnChatLink;
  void say(String message, {bool retry = false}) => AdaptiveSnackBar.show(
    page,
    message: message,
    type: AdaptiveSnackBarType.error,
    action: retry ? l10n.retry : null,
    onActionPressed: retry
        ? () {
            final again = NavigationService.context;
            if (again == null) return;
            unawaited(openLinkedChat(again, link, scope: scope));
          }
        : null,
  );
  switch (opening) {
    case SharedLinkOpening.otherAccount:
      final browser = await ThemedDialogs.confirm(
        page,
        title: own
            ? l10n.chatLinkOtherAccountTitle
            : l10n.sharedLinkOtherAccountTitle,
        message: l10n.sharedLinkOtherAccountMessage(server),
        confirmText: l10n.videoOpenInBrowser,
      );
      if (browser) await launchExternalLink('${link.url}', scope: scope);
    case SharedLinkOpening.unavailable:
      say(own ? l10n.chatLinkUnavailable : l10n.sharedLinkUnavailable);
    case SharedLinkOpening.signedOut:
      say(l10n.answerErrorSignedOut(server));
    case SharedLinkOpening.offline:
      say(
        own
            ? l10n.chatLinkNotOnDevice(server)
            : l10n.answerErrorUnreachable(server),
        retry: true,
      );
    case SharedLinkOpening.failed:
      say(l10n.errorMessage, retry: true);
    case SharedLinkOpening.opened ||
        SharedLinkOpening.canceled ||
        SharedLinkOpening.noAccount:
  }
  return true;
}
