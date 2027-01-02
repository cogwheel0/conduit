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
    if (_events == null || _disposed) return;
    if (_unread[chatId] case final wait?) {
      if (wait.account.isCurrent) return;
      wait.timer.cancel();
    }
    _readAgainAfter(_readAgain, chatId, account);
  }

  void _readAgainAfter(
    Iterable<Duration> waits,
    String chatId,
    AccountScope account,
  ) {
    // Another account may have taken its place, to which it is nothing.
    bool isMine() => identical(_unread[chatId]?.account, account);
    Future<void> read() async {
      var isRead = false;
      try {
        if (account.isCurrent) {
          isRead = await _conversation(chatId, account) != null;
          if (!isMine()) return;
          if (!isRead && waits.length > 1) {
            return _readAgainAfter(waits.skip(1), chatId, account);
          }
        }
      } on Object {
        // Another account is in charge, or the core has ended.
      }
      if (!isMine()) return;
      _unread.remove(chatId);
      if (isRead) _announce();
    }

    _unread[chatId] = (account: account, timer: _timer(waits.first, read));
  }

  void _stopReadingAgain() {
    for (final wait in _unread.values) {
      wait.timer.cancel();
    }
    _unread.clear();
  }
}

extension _ListReadAgain on ModelsService {
  Future<void> _readListAgain(bool asked) =>
      _container.read(modelsProvider.notifier).readAgain(asked: asked);

  /// Another default counts also where New Chat is on a model picked by hand: for a
  /// new chat in the account's folder ([folderChatsModel]).
  Future<void> _askDefaultAgain() async {
    if (await askServersDefaultAgain(_container.read)) _announce();
  }

  /// Reads the lists for a message without a model, and works out the default:
  /// over once that is there, or can't be, within the time a turn waits for one.
  Future<void> _readForNewChat() async {
    final read = _container.read;
    final left = beginDefaultModelWait();
    try {
      if (accountModelsUnread(read)) {
        await readAccountModelsAnew(read, limit: left());
      } else {
        await _readListAgain(true).timeout(left());
      }
      await read(defaultModelProvider.future).timeout(left());
    } on Object catch (error) {
      DebugLogger.warning(
        'models-not-there-in-time',
        scope: 'daemon/models',
        data: <String, Object?>{'error': error.runtimeType.toString()},
      );
    }
  }
}
