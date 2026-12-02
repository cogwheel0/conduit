import 'package:conduit_core/models/conversation.dart';

import 'account_scope.dart';

/// Shared chats opened from their links (`chats.openShared`), in memory.
///
/// One is never one of the account's chats: never stored, listed or sent
/// to. It is kept only for the account that read it: once another account
/// is in charge, it is as if it was never opened.
final class SharedLinkChats {
  final Map<String, _Kept> _kept = <String, _Kept>{};

  void keep(
    String chatId,
    Conversation conversation, {
    required String url,
    required bool canClone,
    required AccountScope account,
  }) {
    _kept[chatId] = _Kept(conversation, url, canClone, account);
  }

  /// The shared chat [chatId], while the account that read it is in charge.
  ({Conversation conversation, String url, bool canClone})? read(
    String chatId,
  ) {
    final kept = _kept[chatId];
    if (kept == null) return null;
    if (!kept.account.isCurrent) {
      _kept.remove(chatId);
      return null;
    }
    return (
      conversation: kept.conversation,
      url: kept.url,
      canClone: kept.canClone,
    );
  }
}

final class _Kept {
  _Kept(this.conversation, this.url, this.canClone, this.account);

  final Conversation conversation;
  final String url;
  final bool canClone;
  final AccountScope account;
}
