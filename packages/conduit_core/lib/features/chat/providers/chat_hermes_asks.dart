part of 'chat_providers.dart';

typedef _StoredHermesAnswer = ({String chatId, ChatMessage answer});

/// One turn that is asked after.
final class _HermesAsk {
  _HermesAsk._(this._service, this._database, this._turn);

  final HermesBackendService _service;
  final AppDatabase? _database;
  _OpenHermesTurn? _turn;
  final cancelToken = CancelToken();

  /// Whether a new ask follows, or did: another client or account is in use, or
  /// another turn is asked after in its place.
  bool isReplaced = false;

  List<HermesRunEvent>? _waiting;
  void Function(List<HermesRunEvent> waiting)? _tell;

  /// Has [tell] hear what an API server's run waits on, now and as that changes.
  void tellPrompts(void Function(List<HermesRunEvent> waiting) tell) {
    _tell = tell;
    if (_waiting case final waiting?) tell(waiting);
  }

  void _waitsOn(List<HermesRunEvent> waiting) {
    _waiting = waiting;
    _tell?.call(waiting);
  }

  /// The answer as it is stored by now; null where the ask was cancelled, the chat is
  /// gone, or the answer there is another turn's by now. Fails where Hermes can't say.
  late final Future<_StoredHermesAnswer?> whole;

  /// Whether the turn is stored in a chat. Then it is asked after whether or not
  /// that is on show; one of a Hermes chat only while it is.
  bool get isStored => _database != null;
}

/// Who is asked after, by chat and answer: the start of the app and the chat on show wait
/// for the same ask. So there is one to stop, and one that writes.
final class _HermesAsks {
  _HermesAsks(this._ref);

  final Ref _ref;
  final _out = <({String chat, String answer}), _HermesAsk>{};

  /// The answers that nobody is left to ask after: what was kept of their turns was
  /// dropped, their ends unknown.
  Stream<({String chat, String answer})> get dropped => _dropped.stream;
  final _dropped = StreamController<({String chat, String answer})>.broadcast();

  /// Asks after answer [answerId] of chat [chatId], or joins the ask that is out.
  /// [turn] is what the device kept of it; without, that is looked up, and else what
  /// the [shown] answer says is asked.
  _HermesAsk ask(
    HermesBackendService service, {
    required AppDatabase? database,
    required String chatId,
    required String answerId,
    _OpenHermesTurn? turn,
    ChatMessage? shown,
  }) {
    final key = (chat: chatId, answer: answerId);
    final out = _out[key];
    if (out != null &&
        identical(out._service, service) &&
        identical(out._database, database) &&
        !out.cancelToken.isCancelled &&
        (turn == null || out._turn == null || out._turn == turn)) {
      return out;
    }
    out
      ?..isReplaced = true
      ..cancelToken.cancel();
    final ask = _out[key] = _HermesAsk._(service, database, turn);
    // Not before the caller has it, who may have to give it up at once.
    ask.whole = Future.microtask(
      () => ask.cancelToken.isCancelled
          ? null
          : _run(ask, chatId, answerId, shown),
    ).whenComplete(() {
      if (identical(_out[key], ask)) _out.remove(key);
    });
    ask.whole.ignore();
    return ask;
  }

  /// The ask after answer [answerId] of chat [chatId] that is out.
  _HermesAsk? out(String chatId, String answerId) =>
      _out[(chat: chatId, answer: answerId)];

  /// A new turn writes answer [answerId] of chat [chatId].
  void overtaken(String chatId, String answerId) =>
      _out[(chat: chatId, answer: answerId)]?.cancelToken.cancel();

  void drop(String chatId, String answerId) =>
      _dropped.add((chat: chatId, answer: answerId));

  /// Another connection or account is in use.
  void keepOnly(HermesBackendService? service, AppDatabase? database) {
    for (final ask in _out.values.toList()) {
      if (!identical(ask._service, service) ||
          ask.isStored && !identical(ask._database, database)) {
        ask
          ..isReplaced = true
          ..cancelToken.cancel();
      }
    }
  }

  void _close() {
    for (final ask in _out.values.toList()) {
      ask.cancelToken.cancel();
    }
    unawaited(_dropped.close());
  }

  Future<_StoredHermesAnswer?> _run(
    _HermesAsk ask,
    String chatId,
    String answerId,
    ChatMessage? shown,
  ) async {
    final database = ask._database;
    final service = ask._service;
    bool stands() =>
        _ref.mounted &&
        !ask.cancelToken.isCancelled &&
        identical(_ref.read(hermesApiServiceProvider), service) &&
        (database == null ||
            identical(_ref.read(appDatabaseProvider), database));

    final named = shown?.metadata ?? const <String, dynamic>{};
    final turn = ask._turn ??=
        _openHermesTurnFrom(
          await database?.syncMetaDao.openHermesTurn(chatId, answerId),
        ) ??
        (
          connection: '',
          session: named['hermesSessionId'] as String? ?? '',
          run: named['hermesRunId'] as String?,
          response: named['hermesResponseId'] as String?,
          mode: named['hermesTransportMode'] as String?,
          after: null,
        );
    Future<void> drop() async {
      if (database == null) return;
      await database.transaction(() async {
        final kept = await database.syncMetaDao.openHermesTurn(chatId, answerId);
        if (_openHermesTurnFrom(kept) != turn) return;
        await database.syncMetaDao.dropOpenHermesTurn(chatId, answerId);
      });
    }

    Future<_HermesEnd?> hear(ChatMessage? question) => _askHermesForEnd(
      service,
      turn,
      question: question,
      cancelToken: ask.cancelToken,
      onPrompts: ask._waitsOn,
      reach: HermesReachWait(lifecycle: _ref.read(appLifecycleProvider)),
    );

    final current = database == null
        ? chatId
        : await _resolveDurableChatOwner(database, chatId);
    final row = current == null || database == null
        ? null
        : await database.messagesDao.getMessage(current, answerId);
    if (!stands()) return null;
    if (current != null && row == null && shown != null) {
      // Stored nowhere, or not yet: only shown.
      final end = await hear(null);
      if (!stands()) return null;
      if (end == null) throw StateError('Hermes has no answer to this message.');
      return (
        chatId: current,
        answer: _withHermesEnd(shown, end, _hermesSource(_ref)),
      );
    }
    final half = row == null ? null : _storedAnswerOf(current!, row, turn);
    if (half == null || !_hermesEndOpen(half.answer)) {
      await drop();
      return half == null ? null : (chatId: half.chatId, answer: half.answer);
    }
    final _HermesEnd? end;
    try {
      end = await hear(await _questionOf(database!, half.chatId, half.row));
    } catch (error) {
      if (stands() && _hermesForgot(error)) await drop();
      rethrow;
    }
    if (!stands()) return null;
    if (end == null) {
      await drop();
      throw StateError('Hermes has no answer to this message.');
    }
    final stored = await _storeHermesEnd(
      _ref,
      database: database,
      chatId: half.chatId,
      answerId: answerId,
      turn: turn,
      end: end,
      stands: stands,
    );
    // Cancelled as it stored: another ask, or the next start, needs it still.
    if (stored != null || stands()) await drop();
    return stored;
  }

  static Future<ChatMessage?> _questionOf(
    AppDatabase database,
    String chatId,
    MessageRow answer,
  ) async {
    final row = answer.parentId == null
        ? null
        : await database.messagesDao.getMessage(chatId, answer.parentId!);
    if (row == null) return null;
    return ChatMessage(
      id: row.id,
      role: row.role,
      content: row.content,
      timestamp: DateTime.fromMillisecondsSinceEpoch(row.createdAt * 1000),
      files: switch (jsonDecode(row.payload)) {
        {'files': final List files} =>
          files.whereType<Map<String, dynamic>>().toList(),
        _ => null,
      },
    );
  }
}

/// Whether [error] is Hermes saying that it doesn't know the run or the session.
bool _hermesForgot(Object error) => switch (error) {
  DioException(:final response) => response?.statusCode == 404,
  HermesDesktopHttpException(:final status) => status == 404,
  _ => isHermesDesktopSessionNotFound(error),
};

/// Shows [stored] where its chat is open and has its half still.
void _showStoredHermesAnswer(Ref ref, _StoredHermesAnswer stored) {
  final chat = ref.read(activeConversationProvider);
  if (chat == null ||
      chat.id != stored.chatId ||
      !conversationUsesOpenWebUiStorage(chat)) {
    return;
  }
  final half = ref
      .read(chatMessagesProvider)
      .where((message) => message.id == stored.answer.id)
      .firstOrNull;
  final notifier = ref.read(chatMessagesProvider.notifier);
  if (half == null ||
      !_hermesEndOpen(half) ||
      notifier._hasLiveHermesProjection(chat, half)) {
    return;
  }
  notifier._settleColdHermesCheckpoint(
    _HermesConversationOwner.capture(ref, chat),
    half,
    whole: stored.answer,
  );
}

final _hermesAsksProvider = Provider<_HermesAsks>((ref) {
  final asks = _HermesAsks(ref);
  ref.onDispose(asks._close);
  return asks;
});

/// Looks again at the open chat's last answer, where Hermes had stayed out of reach
/// for so long that nobody knows how it ended.
///
/// Once an API server says anything of the run again, the note under its answer goes,
/// and the run is asked after to its end. A gateway's chat is read again instead.
Future<void> _lookAtUnheardRun(Ref ref) async {
  // What tells of a change can be heard while the chat is being built.
  await null;
  if (!ref.mounted || !ref.read(chatMessagesProvider.exists)) return;
  final chat = ref.read(chatMessagesProvider.notifier);
  final conversation = ref.read(activeConversationProvider);
  final service = ref.read(hermesApiServiceProvider);
  ChatMessage? last() => ref.read(chatMessagesProvider).lastOrNull;
  final answer = last();
  if (conversation == null || service is! HermesApiService || answer == null) {
    return;
  }
  // An Open WebUI chat read again has it as what the server says: it counts where
  // this device noted the same.
  final named = <String, dynamic>{
    ...?answer.metadata,
    ...?hermesSessionCandidate(answer.metadata ?? const {}),
  };
  final byResponse = named['hermesTransportMode'] == kHermesResponsesMode;
  final id = validateHermesOpaqueIdentifier(
    named[byResponse ? 'hermesResponseId' : 'hermesRunId'],
    sensitiveValues: hermesSentSecrets(service),
  );
  if (answer.role != 'assistant' ||
      answer.isStreaming ||
      !(answer.error?.turnMayHaveRun ?? false) ||
      id == null ||
      ref.read(_hermesRunProjectionStoreProvider).writes(answer.id) ||
      !chat._canRecoverHermesCheckpointFromProvider(conversation, answer)) {
    return;
  }
  try {
    await (byResponse ? service.getResponse(id) : service.getRun(id));
  } catch (_) {
    return;
  }
  if (!ref.mounted ||
      !identical(ref.read(hermesApiServiceProvider), service) ||
      !identical(ref.read(activeConversationProvider), conversation) ||
      !identical(last(), answer)) {
    return;
  }
  chat.updateMessageById(
    answer.id,
    (half) => half.copyWith(
      error: null,
      isStreaming: true,
      metadata: {
        ...?half.metadata,
        ...named,
        'transport': kHermesTransport,
      },
    ),
  );
  await chat._recoverColdHermesCheckpointIfNeeded(
    conversation,
    settleUnrecoverable: true,
    expectedMessageId: answer.id,
    // What was kept of the turn as it broke off is over.
    besideKept: true,
  );
}
