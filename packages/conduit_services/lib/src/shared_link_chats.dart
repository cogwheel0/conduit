import 'package:conduit_core/models/conversation.dart';

import 'account_scope.dart';

/// Shared chats opened from their links (`chats.openShared`), in memory.
///
/// One is never one of the account's chats: never stored, listed or sent
/// to. It is kept only for the account that read it, and only the most
/// recently used [limit] are kept. A window still showing one that was
/// let go finds it gone (`chats.get` answers null); its link reads it again.
final class SharedLinkChats {
  /// How many shared chats are kept at once.
  static const int limit = 8;

  /// Least recently used first.
  final Map<String, _Kept> _kept = <String, _Kept>{};

  void keep(
    String chatId,
    Conversation conversation, {
    required String url,
    required bool canClone,
    required AccountScope account,
    Map<String, String?> storedWords = const <String, String?>{},
  }) {
    _kept
      ..removeWhere((_, kept) => !kept.account.isCurrent)
      ..remove(chatId);
    _kept[chatId] = _Kept(conversation, url, canClone, account, storedWords);
    while (_kept.length > limit) {
      _kept.remove(_kept.keys.first);
    }
  }

  /// The shared chat [chatId], while the account that read it is in charge.
  ({
    Conversation conversation,
    String url,
    bool canClone,
    Map<String, String?> storedWords,
  })?
  read(String chatId) {
    final kept = _kept.remove(chatId);
    if (kept == null) return null;
    if (!kept.account.isCurrent) {
      _kept.removeWhere((_, other) => !other.account.isCurrent);
      return null;
    }
    _kept[chatId] = kept;
    return (
      conversation: kept.conversation,
      url: kept.url,
      canClone: kept.canClone,
      storedWords: kept.storedWords,
    );
  }
}

final class _Kept {
  _Kept(
    this.conversation,
    this.url,
    this.canClone,
    this.account,
    this.storedWords,
  );

  final Conversation conversation;
  final String url;
  final bool canClone;
  final AccountScope account;

  /// Each message's words as the share stores them, by id.
  final Map<String, String?> storedWords;
}
