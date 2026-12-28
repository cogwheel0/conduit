import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/providers/app_providers.dart'
    show conversationsProvider;
import 'package:conduit_core/providers/backend_mode_providers.dart'
    show PrimaryAccountKind;
import 'package:conduit_core/providers/primary_account_providers.dart'
    show primaryAccountProvider;
import 'package:conduit_core/sync/chat_list_known.dart'
    show accountChatListReadProvider;
import 'package:conduit_core/sync/pull_sync.dart' show PullResult;

/// How the last pull of a chat list ended.
enum ChatListPullEnd {
  /// None has ended yet, or all of it was read.
  well,

  /// The list was read, but not every chat in it, or the pull broke off.
  incomplete,

  /// The list could not be read.
  listFailed,
}

/// Whether the last pull of the account that has the chats could not read
/// their list, whoever asked for that pull. Not so where only single chats
/// were missed, as their server answers; but so where no chat was ever had,
/// which nobody could tell from an account without any.
final chatListFailedProvider = Provider<bool>(
  (ref) => switch (ref.watch(chatListPullEndProvider)) {
    ChatListPullEnd.well => false,
    ChatListPullEnd.listFailed => true,
    ChatListPullEnd.incomplete =>
      !ref.watch(accountChatListReadProvider) &&
          ref.watch(
            conversationsProvider.select(
              (list) => !list.isLoading && (list.value?.isEmpty ?? false),
            ),
          ),
  },
);

final chatListPullEndProvider =
    NotifierProvider<ChatListPullEnds, ChatListPullEnd>(ChatListPullEnds.new);

/// Told by each account's sync as its pulls end.
class ChatListPullEnds extends Notifier<ChatListPullEnd> {
  /// Of one account, it is no word on the next.
  @override
  ChatListPullEnd build() {
    ref.watch(primaryAccountProvider);
    return ChatListPullEnd.well;
  }

  void openWebUiPulled(PullResult? result) =>
      _pulled(PrimaryAccountKind.openWebUi, result);

  void libreChatPulled(PullResult result) =>
      _pulled(PrimaryAccountKind.libreChat, result);

  /// A pull of [of]'s list ended in an error of its own.
  void broke(PrimaryAccountKind of) {
    if (ref.read(primaryAccountProvider).kind != of) return;
    if (state == ChatListPullEnd.well) state = ChatListPullEnd.incomplete;
  }

  /// None: the pull says nothing of the list, and what is known stays.
  void _pulled(PrimaryAccountKind of, PullResult? result) {
    if (result == null || ref.read(primaryAccountProvider).kind != of) return;
    state = result.listFailed
        ? ChatListPullEnd.listFailed
        : result.success
        ? ChatListPullEnd.well
        : ChatListPullEnd.incomplete;
  }
}
