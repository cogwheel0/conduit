part of 'chat_providers.dart';

@immutable
class _ChatMessageListStructure {
  const _ChatMessageListStructure({required this.ids, required this.signature});

  // ChatMessage is immutable and unchanged messages keep their identity
  // across chatMessagesProvider emissions, so per-message signature fragments
  // are cached by identity. This factory runs on every message-list emission;
  // without the cache it re-derived O(messages × versions) string work each
  // time even when nothing changed.
  static final Expando<String> _messageSignatureCache = Expando<String>();

  factory _ChatMessageListStructure.fromMessages(List<ChatMessage> messages) {
    final ids = List<String>.unmodifiable(
      messages.map((message) => message.id).toList(growable: false),
    );
    final buffer = StringBuffer();
    for (final message in messages) {
      buffer.write(
        _messageSignatureCache[message] ??= _buildMessageSignature(message),
      );
    }
    return _ChatMessageListStructure(ids: ids, signature: buffer.toString());
  }

  static String _buildMessageSignature(ChatMessage message) {
    final buffer = StringBuffer();
    buffer
      ..write(message.id)
      ..write('\u0000')
      ..write(message.role)
      ..write('\u0000')
      ..write(message.model ?? '')
      ..write('\u0000')
      ..write(message.attachmentIds?.length ?? 0)
      ..write('\u0000')
      ..write(message.files?.length ?? 0)
      ..write('\u0000')
      ..write(message.embeds?.length ?? 0)
      ..write('\u0000')
      ..write(message.output?.length ?? 0)
      ..write('\u0000')
      ..write(message.statusHistory.length)
      ..write('\u0000')
      ..write(message.followUps.length)
      ..write('\u0000')
      ..write(message.sources.length)
      ..write('\u0000')
      ..write(message.codeExecutions.length)
      ..write('\u0000')
      ..write(message.error == null ? 0 : 1)
      ..write('\u0000')
      ..write(message.metadata?['archivedVariant'] == true ? 1 : 0)
      ..write('\u0000')
      // responseDone flips the rendered turn phase (running footer host /
      // pin-to-top) while isStreaming is still set, so the list shell must
      // rebuild on this transition to recompute the timeline.
      ..write(message.metadata?['responseDone'] == true ? 1 : 0)
      ..write('\u0000')
      // Include the displayed model-name fallback so the structure signature
      // changes whenever the label changes, keeping the list-shell rebuild
      // trigger in agreement with chat_page's layout signature. Use the
      // normalized extractor so trim/empty handling matches the displayed name.
      ..write(messageModelName(message) ?? '')
      ..write('\u0000')
      // What the lines with a time are drawn from. None of it changes while an
      // answer's words come in.
      ..write(
        message.timeUnknown ? '' : message.timestamp.microsecondsSinceEpoch,
      )
      ..write('\u0000')
      ..write(message.answerEndedAt?.microsecondsSinceEpoch ?? '')
      ..write('\u0000')
      ..write(message.versions.length);
    for (final version in message.versions) {
      buffer
        ..write('\u0000')
        ..write(version.model ?? '');
    }
    buffer.writeln();
    return buffer.toString();
  }

  final List<String> ids;
  final String signature;

  bool get hasMessages => ids.isNotEmpty;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is _ChatMessageListStructure && other.signature == signature;

  @override
  int get hashCode => signature.hashCode;
}

final _chatMessageListStructureProvider = Provider<_ChatMessageListStructure>((
  ref,
) {
  return ref.watch(
    shownChatMessagesProvider.select(_ChatMessageListStructure.fromMessages),
  );
});

final _chatMessageMapProvider = Provider<Map<String, ChatMessage>>((ref) {
  return ref.watch(
    shownChatMessagesProvider.select((messages) {
      final byId = <String, ChatMessage>{};
      for (final message in messages) {
        byId[message.id] = message;
      }
      return Map<String, ChatMessage>.unmodifiable(byId);
    }),
  );
});

final chatMessageStructureSignatureProvider = Provider<String>((ref) {
  return ref.watch(
    _chatMessageListStructureProvider.select(
      (structure) => structure.signature,
    ),
  );
});

final chatMessageIdsProvider = Provider<List<String>>((ref) {
  return ref.watch(
    _chatMessageListStructureProvider.select((structure) => structure.ids),
  );
});

final hasChatMessagesProvider = Provider<bool>((ref) {
  return ref.watch(
    _chatMessageListStructureProvider.select(
      (structure) => structure.hasMessages,
    ),
  );
});

final chatMessageByIdProvider = Provider.autoDispose
    .family<ChatMessage?, String>((ref, messageId) {
      return ref.watch(
        _chatMessageMapProvider.select(
          (messagesById) => messagesById[messageId],
        ),
      );
    });

/// The open chat's [ConversationCitations]: built again only when a
/// message's sources or parent change, not as an answer's words stream in.
final chatConversationCitationsProvider = Provider<ConversationCitations>((
  ref,
) {
  final inputs = ref.watch(chatMessagesProvider.select(_CitationInputs.new));
  return ConversationCitations(inputs.messages);
});

/// [messages] compared by what [ConversationCitations] reads of them.
@immutable
class _CitationInputs {
  const _CitationInputs(this.messages);

  final List<ChatMessage> messages;

  @override
  bool operator ==(Object other) {
    if (other is! _CitationInputs) return false;
    final theirs = other.messages;
    if (identical(theirs, messages)) return true;
    if (theirs.length != messages.length) return false;
    for (var i = 0; i < messages.length; i++) {
      final a = messages[i];
      final b = theirs[i];
      if (identical(a, b)) continue;
      if (a.id != b.id ||
          a.metadata?['parentId'] != b.metadata?['parentId'] ||
          !const ListEquality<ChatSourceReference>().equals(
            a.sources,
            b.sources,
          )) {
        return false;
      }
    }
    return true;
  }

  @override
  int get hashCode => messages.length.hashCode;
}

/// The outbox of every chat with an answer still to be asked for. All are
/// followed, so that what waits is known as a chat opens, and as a new one gets
/// its ids.
final _chatQueuesProvider = StreamProvider<List<OutboxOp>>((ref) {
  final db = ref.watch(appDatabaseProvider);
  return db == null
      ? Stream.value(const [])
      : db.outboxDao.watchChatQueuesWithCompletions();
});

/// The open chat's answers with a request in the outbox ([answerStates]), or
/// null until the outbox was read. Only an Open WebUI chat has any.
Map<String, AnswerState>? _readAnswerStates(Ref ref) {
  final queues = ref.watch(_chatQueuesProvider);
  final chatId = ref.watch(
    activeConversationProvider.select(
      (chat) => conversationUsesOpenWebUiStorage(chat) ? chat?.id : null,
    ),
  );
  if (chatId == null || ref.watch(appDatabaseProvider) == null) return const {};
  if (queues.hasError) return const {};
  if (queues.isLoading) return null;
  final ops = queues.value ?? const [];
  if (ops.isEmpty) return const {};
  final isOnline = ref.watch(isOnlineProvider);
  return answerStates(ops, isOnline: isOnline)[chatId] ?? const {};
}

/// [_readAnswerStates] as they are now, or null while the outbox is unread. A
/// read starts no watch of its own: one nobody listens to is paused, and keeps
/// its database from closing.
Map<String, AnswerState>? _outboxAnswersIfRead(dynamic ref) {
  // A temporary chat sends nothing from there.
  if (!isKeptInOpenWebUi(
    ref.read(activeConversationProvider) as Conversation?,
  )) {
    return const {};
  }
  return ref.exists(openChatAnswersProvider) as bool
      ? ref.read(openChatAnswersProvider) as Map<String, AnswerState>?
      : null;
}

/// [_outboxAnswersIfRead], none while the outbox is unread.
Map<String, AnswerState> _outboxAnswers(dynamic ref) =>
    _outboxAnswersIfRead(ref) ?? const {};

/// Whether chat [chatId] is the one [ref]'s container has open, and its answer
/// [answerId] has a request out. A stopped answer has none any more, and a fork
/// keeps the answer's id under a chat id of its own.
bool openChatAwaitsAnswer(dynamic ref, String chatId, Object? answerId) =>
    (ref.read(activeConversationProvider) as Conversation?)?.id == chatId &&
    _outboxAnswers(ref)[answerId] == AnswerState.written;

/// [answerStates] of the open chat; null while the outbox is unread.
final openChatAnswersProvider = Provider<Map<String, AnswerState>?>(
  _readAnswerStates,
);

/// [openChatAnswersProvider] while an Open WebUI chat is open; with none, the
/// outbox is not read for it.
final _shownChatAnswersProvider = Provider<Map<String, AnswerState>?>(
  _shownChatAnswers,
);

Map<String, AnswerState>? _shownChatAnswers(Ref ref) =>
    ref.watch(
      activeConversationProvider.select(conversationUsesOpenWebUiStorage),
    )
    ? ref.watch(openChatAnswersProvider)
    : const {};

/// The answers of the open chat's [messages] being written, newest first. Of
/// the answers that end the list, those still streaming, less the ones
/// [states] says wait to be sent; an earlier one, which a message sent behind
/// it follows, only while its request in the outbox is out. A question the server
/// holds until they have ended comes behind them, and they still end the list.
Iterable<ChatMessage> answersBeingWritten(
  List<ChatMessage> messages,
  Map<String, AnswerState> states,
) sync* {
  var ends = true;
  for (final message in messages.reversed) {
    if (message.role != 'assistant') {
      if (ends && message.isHeldByServer) continue;
      if (states.isEmpty) return;
      ends = false;
    } else if (message.isStreaming) {
      final state = states[message.id];
      if (state == AnswerState.written || ends && state == null) yield message;
    }
  }
}

/// Whether answer [message], as a stored or server copy gives it, is being
/// written, with its request in the outbox at [state]. The request goes before
/// what the copy says: one that waits has a placeholder that streams, and one
/// being written need not say so. An answer this device ended is over,
/// whatever its request still does ([kSettledHereMetadataKey]).
bool answerRuns(ChatMessage message, AnswerState? state) => switch (state) {
  AnswerState.waiting => false,
  AnswerState.written =>
    message.metadata?[kSettledHereMetadataKey] != true &&
        (_ChatMessagesDoneRecovery._serverReportsRunning(message) ||
            !answerLanded(message)),
  null => message.isStreaming,
};

/// The answers of [messages] side by side with answer [id], itself among them;
/// without one, those that end the list. Last first.
Iterable<ChatMessage> answersOfTurn(List<ChatMessage> messages, String? id) {
  final at = id == null ? -1 : messages.lastIndexWhere((m) => m.id == id);
  var end = at < 0 ? messages.length : at + 1;
  while (end < messages.length && messages[end].role == 'assistant') {
    end += 1;
  }
  return messages
      .sublist(0, end)
      .reversed
      .takeWhile((message) => message.role == 'assistant');
}

/// The messages of [messages] another one follows, stored yet or not.
Set<String> followedMessages(List<ChatMessage> messages) => {
  for (final message in messages) ?message.metadata?['parentId'] as String?,
};

Set<String> _waitingAnswers(Map<String, AnswerState> states) => {
  for (final MapEntry(:key, :value) in states.entries)
    if (value == AnswerState.waiting) key,
};

/// Whether a reply is being written in the open chat, as its "Responding"
/// label says: [isChatStreamingProvider], and nothing until the outbox was
/// read, which can say of an answer that it only waits.
final isChatRespondingProvider = Provider<bool>(_isChatResponding);

bool _isChatResponding(Ref ref) =>
    ref.watch(openChatAnswersProvider) != null &&
    ref.watch(isChatStreamingProvider);

/// Whether a reply is being written in the open chat ([answersBeingWritten]).
/// An answer whose request waits in the outbox is not: a message sent then
/// goes out behind it. What must not touch a chat with any answer still to
/// come reads [isChatAnswerOwedProvider]. Until the outbox is read, an answer
/// that ends the chat unfinished counts.
///
/// Rebuilds only as that changes, not on every update of the messages.
final isChatStreamingProvider = Provider<bool>(_isChatStreaming);

bool _isChatStreaming(Ref ref) {
  // The outbox is read only where it can say something: not with nothing
  // unfinished, nor of an answer no request there is for.
  final (streams, asked) = ref.watch(
    chatMessagesProvider.select((messages) {
      final newest = messages.reversed
          .where((message) => message.isStreaming)
          .firstOrNull;
      return (
        newest != null,
        newest != null && chatReplyGoesToOpenWebUi(newest),
      );
    }),
  );
  if (!asked) return streams;
  final states = ref.watch(openChatAnswersProvider) ?? const {};
  return ref.watch(
    chatMessagesProvider.select(
      (messages) => answersBeingWritten(messages, states).isNotEmpty,
    ),
  );
}

/// Whether the open chat still has an answer to come: one being written, or
/// one that waits to be sent. Its earlier messages are not to be changed.
final isChatAnswerOwedProvider = Provider<bool>(_isChatAnswerOwed);

bool _isChatAnswerOwed(Ref ref) =>
    ref.watch(isChatStreamingProvider) ||
    (ref.watch(openChatAnswersProvider)?.containsValue(AnswerState.waiting) ??
        false);

/// Whether the next message has to wait for the open chat's answers: one is
/// being written, or one waits and the message would not go out behind it, as
/// only one that takes the outbox itself does. A Direct model's would be
/// answered first, without the answer before it.
final isNextMessageHeldProvider = Provider<bool>(_isNextMessageHeld);

bool _isNextMessageHeld(Ref ref) {
  if (ref.watch(isChatStreamingProvider)) return true;
  final chat = ref.watch(activeConversationProvider);
  final model = ref.watch(selectedModelProvider);
  if (model == null || !conversationUsesOpenWebUiStorage(chat)) return false;
  // The outbox is read last, and not for a model whose messages take it.
  final sentAtOnce =
      isHermesModel(model) ||
      ref.watch(directModelRegistryProvider).resolve(model) != null;
  return sentAtOnce && ref.watch(isChatAnswerOwedProvider);
}

/// Whether Stop has a reply of [userId]'s to end in [messages], in a chat
/// [ownerId] owns ([answersBeingWritten]): the newest of its own, though another
/// person's runs after it, or one among the versions of the newest.
bool _ownAnswerIsStreaming(
  List<ChatMessage> messages,
  String? userId,
  String? ownerId,
  Map<String, AnswerState> states,
) {
  final written = answersBeingWritten(messages, states);
  return written.any((reply) => reply.isWrittenBy(userId)) ||
      written.isNotEmpty && _runsAnswerOf(written.first, userId, ownerId);
}

/// Whether another of [message]'s comparison answers still running is
/// [userId]'s: in a shared comparison the answer shown can be someone else's
/// while this account's runs among its versions. An answer the server names
/// no author for is the chat owner's, [ownerId].
bool _runsAnswerOf(ChatMessage message, String? userId, String? ownerId) {
  final unfinished = message.metadata?[kMessageUnfinishedAnswersMetadataKey];
  if (unfinished is! List || userId == null) return false;
  final authors = message.metadata?[kMessageUnfinishedAnswerAuthorsMetadataKey];
  for (final id in unfinished.whereType<String>()) {
    if (id == message.id) continue;
    final named = authors is Map ? authors[id] : null;
    final author = named is String ? named : ownerId;
    if (author == null || author == userId) return true;
  }
  return false;
}

/// [answersBeingWritten] of [messages] as a stored or server copy gives them
/// ([answerRuns]).
Iterable<ChatMessage> storedAnswersBeingWritten(
  List<ChatMessage> messages,
  Map<String, AnswerState> states,
) => answersBeingWritten(_asRunning(messages, states), states);

List<ChatMessage> _asRunning(
  List<ChatMessage> messages,
  Map<String, AnswerState> states,
) => [
  for (final message in messages)
    message.copyWith(isStreaming: answerRuns(message, states[message.id])),
];

/// [messages], a stored copy of Open WebUI chat [chatId], with the answer that ends it
/// shown running while its server writes it for this account: another device asked, and
/// of that the copy only says that the answer isn't done. [messages] itself otherwise.
List<ChatMessage> withAnswerServerWrites(
  dynamic ref,
  String chatId,
  List<ChatMessage> messages, {
  required String? ownerId,
}) {
  if (!serverWritesAnswerIn(ref, chatId, messages, ownerId: ownerId) ||
      messages.last.isStreaming) {
    return messages;
  }
  return [
    ...messages.take(messages.length - 1),
    messages.last.copyWith(isStreaming: true),
  ];
}

/// Whether the server of Open WebUI chat [chatId] is writing the answer that ends
/// [messages], a stored copy, for this account: the copy has it as not done, as one that
/// a crash left running is too, and the server says that it answers there.
bool serverWritesAnswerIn(
  dynamic ref,
  String chatId,
  List<ChatMessage> messages, {
  required String? ownerId,
}) {
  final tail = messages.lastOrNull;
  final transport = tail?.metadata?['transport'];
  return tail != null &&
      tail.role == 'assistant' &&
      transport != kDirectTransport &&
      transport != kHermesTransport &&
      _ChatMessagesDoneRecovery._serverReportsRunning(tail) &&
      (ref.read(activeChatIdsProvider) as Set<String>).contains(chatId) &&
      !(ref.read(onlyTasksChatIdsProvider) as Set<String>).contains(chatId) &&
      !(ref.read(activeChatIdsProvider.notifier) as ActiveChatIds).endedHere
          .contains(chatId) &&
      _ChatMessagesDoneRecovery._isThisAccounts(
        tail.authorUserId ?? ownerId,
        (ref.read(currentUserProvider2) as User?)?.id,
      );
}

/// Of a stored chat open nowhere: whether a reply runs in [messages], and
/// whether it is [userId]'s to stop, as the open chat's facts say
/// ([isChatStreamingProvider], [isOwnChatStreamingProvider]). [states] are its
/// answers in the outbox ([answerStates]).
({bool answering, bool stop}) storedReplyFacts(
  List<ChatMessage> messages, {
  required String? userId,
  required String? ownerId,
  required Map<String, AnswerState> states,
}) {
  final shown = _asRunning(messages, states);
  return (
    answering: answersBeingWritten(shown, states).isNotEmpty,
    stop: _ownAnswerIsStreaming(shown, userId, ownerId, states),
  );
}

/// Whether a reply this account asked for is streaming, the one the composer
/// offers to stop; not one still waiting to go out. In a chat shared with
/// Allow replies another person's reply can be running; it streams here too,
/// but only they can stop it, so Open WebUI's web client shows no Stop for it,
/// and neither does Conduit. With this account's own running before it, the
/// web client shows none either, and Conduit does.
final isOwnChatStreamingProvider = Provider<bool>(_isOwnChatStreaming);

bool _isOwnChatStreaming(Ref ref) {
  final states = ref.watch(openChatAnswersProvider);
  if (states == null || !ref.watch(isChatStreamingProvider)) return false;
  final userId = ref.watch(currentUserProvider2.select((user) => user?.id));
  final ownerId = ref.watch(
    activeConversationProvider.select((conversation) => conversation?.userId),
  );
  return ref.watch(
    chatMessagesProvider.select(
      (messages) => _ownAnswerIsStreaming(messages, userId, ownerId, states),
    ),
  );
}

/// Platform hook used by [chatWakelockCoordinatorProvider]; tests swap it to
/// observe toggles without a platform channel.
typedef ChatWakelockToggle = Future<void> Function({required bool enable});

final chatWakelockToggleProvider = Provider<ChatWakelockToggle>(
  (ref) => WakelockPort.hostDefault.toggle,
);

/// The generations this process runs, how many of them have a server that can be
/// reached, and how many of those only wait for the person. One state, so nothing
/// sees one count without the others.
typedef _Generations = ({int running, int reachable, int waiting});

final _localChatGenerationsProvider =
    NotifierProvider<_LocalChatGenerations, _Generations>(
      _LocalChatGenerations.new,
    );

/// True while any Direct, Hermes, or outbox generation owned by this process
/// is still running, regardless of which chat is visible.
final localChatGenerationActiveProvider = Provider<bool>(
  (ref) => ref.watch(_localChatGenerationsProvider).running > 0,
);

/// How many of them only wait for the person now.
@visibleForTesting
final localChatGenerationsWaitingProvider = Provider<int>(
  (ref) => ref.watch(_localChatGenerationsProvider).waiting,
);

/// Marks a process-owned generation as running until the returned callback
/// runs. Releasing twice is a no-op. A run that keeps going after the user
/// switches chats is otherwise invisible to [isChatStreamingProvider].
void Function() holdLocalChatGeneration(dynamic ref) =>
    ChatGenerationHold(ref).release;

/// [holdLocalChatGeneration] for a run that outlasts a server it can't reach:
/// until [reached] again it goes on running, but does not keep the screen
/// awake.
final class ChatGenerationHold {
  ChatGenerationHold(dynamic ref)
    : _generations =
          ref.read(_localChatGenerationsProvider.notifier)
              as _LocalChatGenerations {
    _generations.change(running: 1, reachable: 1);
  }

  final _LocalChatGenerations _generations;
  bool _reached = true;
  bool _waits = false;
  bool _released = false;

  set reached(bool reached) {
    if (_released || reached == _reached) return;
    _reached = reached;
    final by = reached ? 1 : -1;
    _generations.change(reachable: by, waiting: _waits ? by : 0);
  }

  /// The run goes on once the person answers, and not before.
  set waits(bool waits) {
    if (_released || waits == _waits) return;
    _waits = waits;
    if (_reached) _generations.change(waiting: waits ? 1 : -1);
  }

  void release() {
    if (_released) return;
    _released = true;
    _generations.change(
      running: -1,
      reachable: _reached ? -1 : 0,
      waiting: _reached && _waits ? -1 : 0,
    );
  }
}

class _LocalChatGenerations extends Notifier<_Generations> {
  @override
  _Generations build() => (running: 0, reachable: 0, waiting: 0);

  void change({int running = 0, int reachable = 0, int waiting = 0}) {
    if (!ref.mounted) return;
    state = (
      running: state.running + running,
      reachable: state.reachable + reachable,
      waiting: state.waiting + waiting,
    );
  }
}

/// Keeps the screen awake only while an assistant response is thinking or
/// streaming (#681). Direct and Hermes generations live in this process, so
/// letting the device lock mid-response drops the transport and loses the
/// reply. The hold follows both the visible chat's streaming message and the
/// process-owned generation count, so switching chats mid-response keeps the
/// lock until that run finishes. A run whose server can't be reached lets the
/// screen sleep until it can: that may take hours. Toggles are serialized so a
/// fast enable/disable pair cannot land out of order on the platform side.
final chatWakelockCoordinatorProvider = Provider<void>((ref) {
  final toggle = ref.watch(chatWakelockToggleProvider);
  var queue = Future<void>.value();
  // The platform idle timer starts enabled, so the first idle observation
  // must not issue a redundant disable.
  var applied = false;
  var visibleStreaming = false;
  var states = const <String, AnswerState>{};
  var messages = const <ChatMessage>[];
  var ownedGenerationActive = false;

  void apply(bool enable) {
    if (applied == enable) return;
    applied = enable;
    queue = queue.then((_) async {
      try {
        await toggle(enable: enable);
      } catch (error, stackTrace) {
        DebugLogger.error(
          'toggle-failed',
          scope: 'chat/wakelock',
          error: error,
          stackTrace: stackTrace,
          data: {'enable': enable},
        );
      }
    });
  }

  void sync() => apply(visibleStreaming || ownedGenerationActive);

  void look() {
    // A LibreChat reply holds the screen through its generation, which knows
    // when its server is out of reach.
    visibleStreaming =
        answersBeingWritten(messages, states).isNotEmpty &&
        messages.last.metadata?['transport'] != kLibreChatTransport;
    sync();
  }

  ref.listen(chatMessagesProvider, (_, next) {
    messages = next;
    look();
  }, fireImmediately: true);
  ref.listen(openChatAnswersProvider, (_, next) {
    states = next ?? const {};
    look();
  }, fireImmediately: true);
  // Listen to the counter itself: notifier state changes notify
  // synchronously, whereas a derived provider rebuild waits for the scheduler.
  ref.listen(_localChatGenerationsProvider, (_, generations) {
    ownedGenerationActive = generations.reachable > 0;
    sync();
  }, fireImmediately: true);
  ref.onDispose(() => apply(false));
});

final shouldProtectLocalStreamingStateProvider = Provider<bool>(
  _shouldProtectLocalStreamingState,
);

bool _shouldProtectLocalStreamingState(Ref ref) {
  final isStreaming = ref.watch(isChatStreamingProvider);
  if (isStreaming) {
    return true;
  }

  return ref.watch(
    streamingContentProvider.select(
      (content) => content != null && content.isNotEmpty,
    ),
  );
}

String? _connectedSocketSessionId(SocketService? socketService) {
  if (socketService?.isConnected != true) {
    return null;
  }

  final sessionId = socketService!.sessionId;
  if (sessionId == null || sessionId.isEmpty) {
    return null;
  }

  return sessionId;
}

const Duration _headlessStreamDrainTimeout = Duration(minutes: 5);

Future<String?> _ensureConnectedSocketSessionId(
  SocketService? socketService, {
  Duration timeout = const Duration(milliseconds: 1200),
}) async {
  if (socketService == null) {
    return null;
  }

  if (!socketService.isConnected) {
    try {
      await socketService.ensureConnected(timeout: timeout);
    } catch (e) {
      DebugLogger.log(
        'Socket reconnect before chat send failed: $e',
        scope: 'chat/providers',
      );
    }
  }

  return _connectedSocketSessionId(socketService);
}
