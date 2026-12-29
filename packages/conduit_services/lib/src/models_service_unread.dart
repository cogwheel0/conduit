part of 'models_service.dart';

/// What a chat that couldn't be read shows and runs on: nothing, for now.
final _unreadChatsModel = (
  model: null,
  runs: null,
  refusal: backendRefusal(ChatBackendNotReady.modelsUnread, model: ''),
);

const _readAgain = <Duration>[
  Duration(milliseconds: 250),
  Duration(milliseconds: 500),
  Duration(seconds: 1),
  Duration(seconds: 2),
  Duration(seconds: 4),
  Duration(seconds: 8),
  Duration(seconds: 15),
  Duration(seconds: 30),
];

extension _UnreadChats on ModelsService {
  /// Has the windows list the models of [chatId], which couldn't be read, anew
  /// once it can: nothing else tells them.
  Future<void> _tellOnceRead(String chatId, AccountScope account) async {
    if (!_unread.add(chatId)) return;
    try {
      for (final wait in _readAgain) {
        await _pause(wait);
        if (_disposed || !account.isCurrent) return;
        if (await _conversation(chatId, account) != null) return _announce();
      }
    } on RpcError {
      // Another account is in charge.
    } finally {
      _unread.remove(chatId);
    }
  }
}
