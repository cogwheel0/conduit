import 'dart:async';

import 'package:conduit_core/features/navigation/providers/chat_opening.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../shared/services/navigation_service.dart';
import '../../../shared/services/user_friendly_error_handler.dart';
import '../../../shared/widgets/sidebar_layout_contract.dart';
import '../../chat/widgets/chat_opening_page.dart';
import '../providers/conversation_selection_provider.dart';

/// Opens [conversation] as tapping it in the sidebar's Chats list does. One
/// that is not on this device has its page at once ([openChatOnItsPage]); for
/// the others the chat takes the list's place once it is open, unless the page
/// moved on meanwhile. An overlaid sidebar closes. Completes with how it went.
///
/// Without [page] nothing is shown before the chat is open, for a caller that
/// has a view of its own over the app; a failure is offered again.
Future<ConversationSelectionDisposition> openSidebarConversation(
  BuildContext context,
  WidgetRef ref,
  Conversation conversation, {
  bool page = true,
}) async {
  final container = ProviderScope.containerOf(context, listen: false);
  final originRoute = NavigationService.currentRoute;
  final originRouteRevision = NavigationService.currentRouteRevision;
  final opening = page ? chatOpeningOf(conversation) : null;
  final ConversationSelectionDisposition disposition;
  Object? error;
  var shown = false;
  if (opening == null) {
    final result = await container
        .read(conversationSelectionProvider.notifier)
        .select(conversation);
    disposition = result.disposition;
    error = result.error;
  } else {
    final opened = await openChatOnItsPage(
      container,
      opening,
      onShown: () {
        shown = true;
        if (context.mounted) closeSidebarDrawerIfOverlay(context);
      },
      attempt: (attempt) => selectForItsPage(
        container,
        conversation,
        attempt,
        onFailed: (why) => error = why,
      ),
    );
    disposition = switch (opened) {
      ChatOpenTry.opened => ConversationSelectionDisposition.committed,
      ChatOpenTry.overtaken => ConversationSelectionDisposition.canceled,
      ChatOpenTry.failed => ConversationSelectionDisposition.failed,
    };
  }
  if (shown ||
      !context.mounted ||
      NavigationService.currentRoute != originRoute ||
      NavigationService.currentRouteRevision != originRouteRevision) {
    return disposition;
  }
  switch (disposition) {
    case ConversationSelectionDisposition.committed:
      NavigationService.router.go(Routes.chat);
      closeSidebarDrawerIfOverlay(context);
    case ConversationSelectionDisposition.canceled:
      break;
    case ConversationSelectionDisposition.failed:
      if (error == null) break;
      UserFriendlyErrorHandler().showErrorSnackbar(
        context,
        error,
        onRetry: () {
          if (context.mounted) {
            unawaited(
              openSidebarConversation(context, ref, conversation, page: page),
            );
          }
        },
      );
  }
  return disposition;
}
