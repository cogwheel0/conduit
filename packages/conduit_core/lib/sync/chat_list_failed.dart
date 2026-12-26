import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/providers/backend_mode_providers.dart'
    show PrimaryAccountKind;
import 'package:conduit_core/providers/primary_account_providers.dart'
    show primaryAccountProvider;
import 'package:conduit_core/sync/pull_sync.dart' show PullResult;

/// Whether the last pull of the account that has the chats could not read
/// their list, whoever asked for that pull. Not so where only single chats
/// were missed: their server answers.
final chatListFailedProvider = NotifierProvider<ChatListFailed, bool>(
  ChatListFailed.new,
);

/// Told by each account's sync as its pulls end.
class ChatListFailed extends Notifier<bool> {
  /// Of one account, it is no word on the next.
  @override
  bool build() {
    ref.watch(primaryAccountProvider);
    return false;
  }

  void openWebUiPulled(PullResult? result) =>
      _pulled(PrimaryAccountKind.openWebUi, result);

  void libreChatPulled(PullResult result) =>
      _pulled(PrimaryAccountKind.libreChat, result);

  /// None: the pull says nothing of the list, and what is known stays.
  void _pulled(PrimaryAccountKind of, PullResult? result) {
    if (result == null || ref.read(primaryAccountProvider).kind != of) return;
    state = result.listFailed;
  }
}
