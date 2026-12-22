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
      ..write(_messageModelName(message) ?? '')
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
    chatMessagesProvider.select(_ChatMessageListStructure.fromMessages),
  );
});

final _chatMessageMapProvider = Provider<Map<String, ChatMessage>>((ref) {
  return ref.watch(
    chatMessagesProvider.select((messages) {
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

bool _messagesAreStreaming(List<ChatMessage> messages) {
  // The answers of one multi-model turn sit side by side at the end of the
  // list, so the chat is streaming while ANY of them is, not just the last.
  for (var index = messages.length - 1; index >= 0; index -= 1) {
    final message = messages[index];
    if (message.role != 'assistant') return false;
    if (message.isStreaming) return true;
  }
  return false;
}

/// The answers of the open chat whose request has not gone out: it waits in
/// the outbox, or was given up on, and nothing writes them. One being sent, and
/// one the server has accepted, are not among them.
final _waitingAnswersProvider =
    StreamProvider<({String? chatId, Set<String> ids})>(_waitingAnswers);

Stream<({String? chatId, Set<String> ids})> _waitingAnswers(Ref ref) {
  final chatId = ref.watch(_outboxChatIdProvider);
  final db = ref.watch(appDatabaseProvider);
  if (chatId == null || db == null) {
    return Stream.value((chatId: chatId, ids: const {}));
  }
  return db.outboxDao
      .watchQueuedCompletionsForChat(chatId)
      .map(
        (ops) => (
          chatId: chatId,
          ids: {
            for (final op in ops)
              if (op.status == OutboxStatus.failed ||
                  !requestCompletionSubmitted(op.payload))
                ...requestCompletionAnswerIds(op.payload),
          },
        ),
      );
}

/// The open chat's id where its requests go through the outbox.
final _outboxChatIdProvider = Provider<String?>(_outboxChatId);

String? _outboxChatId(Ref ref) => ref.watch(appDatabaseProvider) == null
    ? null
    : ref.watch(
        activeConversationProvider.select(
          (chat) => conversationUsesOpenWebUiStorage(chat) ? chat?.id : null,
        ),
      );

/// [_waitingAnswersProvider]'s answers, or null while the open chat's outbox
/// has not been read. A chat that just got its id had nothing waiting.
Set<String>? _readWaitingAnswers(Ref ref) {
  final chatId = ref.watch(_outboxChatIdProvider);
  final waiting = ref.watch(_waitingAnswersProvider);
  if (chatId == null || waiting.hasError) return const {};
  final read = waiting.value;
  return read == null || read.chatId != null && read.chatId != chatId
      ? null
      : read.ids;
}

/// Whether a reply is being written in the open chat, as its "Responding"
/// label says: [isChatStreamingProvider], less the answers whose request waits
/// in the outbox, which write nothing until it goes. The message queue, the
/// account guards and the outbox runner read [isChatStreamingProvider], where
/// such an answer still counts.
final isChatRespondingProvider = Provider<bool>(_isChatResponding);

bool _isChatResponding(Ref ref) {
  final waiting = _readWaitingAnswers(ref);
  if (waiting == null || !ref.watch(isChatStreamingProvider)) return false;
  return ref.watch(
    chatMessagesProvider.select(
      (messages) => _answersStreamingBesides(messages, waiting),
    ),
  );
}

/// [_messagesAreStreaming], leaving out the answers [skipped].
bool _answersStreamingBesides(List<ChatMessage> messages, Set<String> skipped) {
  for (var index = messages.length - 1; index >= 0; index -= 1) {
    final message = messages[index];
    if (message.role != 'assistant') return false;
    if (message.isStreaming && !skipped.contains(message.id)) return true;
  }
  return false;
}

/// Whether chat is currently streaming a response.
/// Used by router to avoid showing connection issues during active streaming.
/// Uses select() to only rebuild when the streaming state actually changes,
/// not on every content update to the message list.
final isChatStreamingProvider = Provider<bool>(_isChatStreaming);

bool _isChatStreaming(Ref ref) {
  return ref.watch(chatMessagesProvider.select(_messagesAreStreaming));
}

/// Whether the newest reply being written at the end of [messages], the one
/// Stop stops, is [userId]'s, in a chat [ownerId] owns. The answers [waiting]
/// to go out are not being written.
bool _ownAnswerIsStreaming(
  List<ChatMessage> messages,
  String? userId,
  String? ownerId,
  Set<String> waiting,
) {
  var anyWaits = false;
  for (var index = messages.length - 1; index >= 0; index -= 1) {
    final message = messages[index];
    if (message.role != 'assistant') break;
    if (!message.isStreaming) continue;
    if (waiting.contains(message.id)) {
      anyWaits = true;
      continue;
    }
    return message.isWrittenBy(userId) ||
        _runsAnswerOf(message, userId, ownerId);
  }
  return !anyWaits;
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

/// Whether a reply this account asked for is streaming, the one the composer
/// offers to stop; not one still waiting to go out. In a chat shared with
/// Allow replies another person's reply can be running; it streams here too,
/// but only they can stop it, so Open WebUI's web client shows no Stop for it,
/// and neither does Conduit.
final isOwnChatStreamingProvider = Provider<bool>(_isOwnChatStreaming);

bool _isOwnChatStreaming(Ref ref) {
  final waiting = _readWaitingAnswers(ref);
  if (waiting == null || !ref.watch(isChatStreamingProvider)) return false;
  final userId = ref.watch(currentUserProvider2.select((user) => user?.id));
  final ownerId = ref.watch(
    activeConversationProvider.select((conversation) => conversation?.userId),
  );
  return ref.watch(
    chatMessagesProvider.select(
      (messages) => _ownAnswerIsStreaming(messages, userId, ownerId, waiting),
    ),
  );
}

/// Platform hook used by [chatWakelockCoordinatorProvider]; tests swap it to
/// observe toggles without a platform channel.
typedef ChatWakelockToggle = Future<void> Function({required bool enable});

final chatWakelockToggleProvider = Provider<ChatWakelockToggle>(
  (ref) => WakelockPort.hostDefault.toggle,
);

final _localChatGenerationCountProvider =
    NotifierProvider<_LocalChatGenerationCount, int>(
      _LocalChatGenerationCount.new,
    );

/// True while any Direct, Hermes, or outbox generation owned by this process
/// is still running, regardless of which chat is visible.
final localChatGenerationActiveProvider = Provider<bool>(
  (ref) => ref.watch(_localChatGenerationCountProvider) > 0,
);

/// Marks a process-owned generation as running until the returned callback
/// runs. Releasing twice is a no-op. A run that keeps going after the user
/// switches chats is otherwise invisible to [isChatStreamingProvider].
void Function() holdLocalChatGeneration(dynamic ref) {
  final counter = ref.read(
    _localChatGenerationCountProvider.notifier,
  ) as _LocalChatGenerationCount;
  counter.hold();
  var released = false;
  return () {
    if (released) return;
    released = true;
    counter.release();
  };
}

class _LocalChatGenerationCount extends Notifier<int> {
  @override
  int build() => 0;

  void hold() {
    if (ref.mounted) state++;
  }

  void release() {
    if (ref.mounted && state > 0) state--;
  }
}

/// Keeps the screen awake only while an assistant response is thinking or
/// streaming (#681). Direct and Hermes generations live in this process, so
/// letting the device lock mid-response drops the transport and loses the
/// reply. The hold follows both the visible chat's streaming message and the
/// process-owned generation count, so switching chats mid-response keeps the
/// lock until that run finishes. Toggles are serialized so a fast
/// enable/disable pair cannot land out of order on the platform side.
final chatWakelockCoordinatorProvider = Provider<void>((ref) {
  final toggle = ref.watch(chatWakelockToggleProvider);
  var queue = Future<void>.value();
  // The platform idle timer starts enabled, so the first idle observation
  // must not issue a redundant disable.
  var applied = false;
  var visibleStreaming = false;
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

  ref.listen<bool>(chatMessagesProvider.select(_messagesAreStreaming), (
    _,
    streaming,
  ) {
    visibleStreaming = streaming;
    sync();
  }, fireImmediately: true);
  // Listen to the counter itself: notifier state changes notify
  // synchronously, whereas a derived provider rebuild waits for the scheduler.
  ref.listen<int>(_localChatGenerationCountProvider, (_, count) {
    ownedGenerationActive = count > 0;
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
