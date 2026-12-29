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
  void _tellOnceRead(String chatId, AccountScope account) {
    if (_events == null || _disposed || _unread.containsKey(chatId)) return;
    _readAgainAfter(_readAgain, chatId, account);
  }

  void _readAgainAfter(
    Iterable<Duration> waits,
    String chatId,
    AccountScope account,
  ) => _unread[chatId] = _timer(waits.first, () async {
    var isRead = false;
    try {
      if (account.isCurrent) {
        isRead = await _conversation(chatId, account) != null;
        if (_disposed) return;
        if (!isRead && waits.length > 1) {
          return _readAgainAfter(waits.skip(1), chatId, account);
        }
      }
    } on Object {
      // Another account is in charge, or the core has ended.
    }
    _unread.remove(chatId);
    if (isRead) _announce();
  });

  void _stopReadingAgain() {
    for (final timer in _unread.values) {
      timer.cancel();
    }
    _unread.clear();
  }
}
