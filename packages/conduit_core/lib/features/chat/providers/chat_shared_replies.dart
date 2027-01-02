part of 'chat_providers.dart';

/// Whether [conversation] is another person's and takes messages of account
/// [currentUserId]. It stays theirs: it isn't stored here, and what only an
/// owner may do ([isReadOnlySharedConversation]) isn't offered.
bool takesRepliesOf(Conversation? conversation, String? currentUserId) =>
    conversation != null &&
    currentUserId != null &&
    conversation.metadata[kChatWriteAccessMetadataKey] == true &&
    !isUnlistedChat(conversation) &&
    !isSharedLinkChatId(conversation.id) &&
    isReadOnlySharedOwner(conversation.userId, currentUserId);

/// Whether a message in [chat] would go into another person's. Unlike what is
/// offered ([isReadOnlySharedConversation]), not while the app doesn't know yet
/// who is signed in: a stored chat is this account's, and its message waits.
bool _isAnotherPersonsChat(dynamic ref, Conversation? chat) =>
    isChatOfAnotherThan((ref.read(currentUserProvider2) as User?)?.id, chat);

/// Whether [chat] is somebody else's than [userId]'s, where that is known.
bool isChatOfAnotherThan(String? userId, Conversation? chat) =>
    isUnlistedChat(chat) ||
    isSharedLinkChatId(chat?.id) ||
    userId != null && isReadOnlySharedOwner(chat?.userId, userId);

/// [takesRepliesOf] for the open chat: its message box is there, though the
/// chat is [activeConversationReadOnlyProvider].
final activeConversationTakesRepliesProvider = Provider<bool>(
  (ref) => takesRepliesOf(
    ref.watch(activeConversationProvider),
    ref.watch(currentUserProvider2.select((user) => user?.id)),
  ),
);

/// Whether the question [questionId] is a reply that may have arrived in another
/// person's chat: it is only on this page, and can be put away there.
final replyMayHaveArrivedProvider = Provider.autoDispose.family<bool, String>(
  (ref, questionId) => ref.watch(
    chatMessagesProvider.select((messages) {
      final at = messages.indexWhere((message) => message.id == questionId) + 1;
      return at > 0 &&
          at < messages.length &&
          messages[at].error?.failure?.known == AnswerErrorCode.maybeSent;
    }),
  ),
);

/// Takes the reply [questionId] off the page if it is one of those
/// ([replyMayHaveArrivedProvider]), and says whether it was.
bool putAwayUndecidedReply(dynamic ref, String questionId) {
  final chatId = (ref.read(activeConversationProvider) as Conversation?)?.id;
  if (chatId == null ||
      ref.read(replyMayHaveArrivedProvider(questionId)) != true) {
    return false;
  }
  (ref.read(undecidedRepliesProvider) as UndecidedReplies).drop(
    chatId,
    questionId,
  );
  _takeOffPage(ref, questionId);
  return true;
}

/// Why a reply in another person's chat did not go into it.
enum SharedReplyRefusal {
  /// The owner took the right back, or the chat is gone.
  notAllowed,

  /// The server wasn't reached. Nothing waits here for such a chat.
  unreachable,

  /// The server turned the message down.
  refused,
}

/// A reply that is not in the chat for certain, and was taken off the page: its
/// words are the message box's again. [reason] is why, but for one that isn't
/// allowed, as an answer's error says it.
final class SharedReplyNotSent extends ChatSendNotSent {
  SharedReplyNotSent(this.refusal, [this.reason])
    : super('Not sent: ${refusal.name}.');

  final SharedReplyRefusal refusal;
  final ChatMessageError? reason;
}

/// A [model] such a chat can be answered by: one of the account's server, which
/// writes the answer into the chat itself.
bool _answersOnAccountServer(dynamic ref, Model? model) =>
    model != null &&
    !isHermesModel(model) &&
    !isLibreChatModel(model) &&
    !hasReservedDirectIdentity(model) &&
    ref.read(directModelRegistryProvider).resolve(model) == null;

/// Sends a message in [chat], another person's. It goes to the server at once,
/// which writes the question and its answer into the chat; nothing of it is
/// stored or queued here.
///
/// The chat is read first, for the right to write and the newest message, which
/// the question follows. [send] shows the turn and asks, giving [shown] its
/// handle. A failure before the server took it is looked up in the chat, as a
/// lost answer doesn't say that the question was lost, too.
Future<void> _replyInSharedChat(
  dynamic ref, {
  required Conversation chat,
  required ChatMutationOwnerToken owner,
  required Model? model,
  required Future<void> Function(
    void Function(ChatSendPlaceholderHandle handle) shown,
  )
  send,
  required void Function() onTaken,
  required List<String> attachments,
  required Iterable<FileUploadState> sentStates,
  required List<ChatContextAttachment>? ownContext,
}) async {
  final userId = (ref.read(currentUserProvider2) as User?)?.id;
  // Whether it takes one is the server's to say, below: [chat] may be a copy from
  // before that changed.
  if (userId == null || isUnlistedChat(chat) || isSharedLinkChatId(chat.id)) {
    throw SharedReplyNotSent(SharedReplyRefusal.notAllowed);
  }
  if (!_answersOnAccountServer(ref, model)) {
    throw const ChatBackendNotReadyException(
      ChatBackendNotReady.modelCannotAnswer,
    );
  }
  // This sign-in's: another's are never reached by it.
  final undecided = ref.read(undecidedRepliesProvider) as UndecidedReplies;
  final Conversation? now;
  try {
    now = await _readSharedChat(owner, chat.id, undecided);
  } catch (_) {
    throw SharedReplyNotSent(
      SharedReplyRefusal.unreachable,
      answerErrorFor(AnswerErrorCode.unreachable, _openWebUiSource(ref)),
    );
  }
  _requireChatStillOpen(ref, owner);
  _showSharedChat(ref, now);
  if (now == null || !takesRepliesOf(now, userId)) {
    throw SharedReplyNotSent(SharedReplyRefusal.notAllowed);
  }

  ChatSendPlaceholderHandle? handle;
  var turn = const <ChatMessage>[];
  await send((shown) {
    handle = shown;
    turn = [
      for (final message in ref.read(chatMessagesProvider) as List<ChatMessage>)
        if (message.id == shown.userMessageId ||
            message.id == shown.assistantMessageId)
          message,
    ];
    unawaited(shown.whenTaken.then((_) => onTaken()));
  });
  final sent = handle;
  if (sent == null || sent.accepted || sent.failure == null) return;
  final stopped = sent.failure is ChatCompletionStopped;
  if (stopped && !sent._storing) return;
  final waits = await _settleSharedReply(
    ref,
    owner: owner,
    chatId: chat.id,
    handle: sent,
    turn: turn,
    undecided: undecided,
  );
  if (stopped && !sent.accepted) return;
  final box = ref.read(contextAttachmentsProvider.notifier)
      as ContextAttachmentsNotifier;
  final held = [...box.everywhere];
  sent._emptyTray?.call();
  if (waits == null) return;
  final left = box.everywhere.toList();
  undecided.add(
    chat.id,
    waits,
    along: (
      files: uploadedFilesOf(waits.first, attachments, sentStates),
      context:
          ownContext ??
          [
            for (final item in held)
              if (!left.any((other) => identical(other, item))) item,
          ],
    ),
  );
  unawaited(
    _lookForReply(
      _shownIn(ref),
      owner: owner,
      chatId: chat.id,
      handle: sent,
      reply: waits,
      undecided: undecided,
    ),
  );
}

/// Reads chat [chatId] until a copy settles [reply], which may have arrived, and
/// shows what became of it. So it does once another read settled it, also after the
/// last look, and after its chat was closed: a window can still have that open.
Future<void> _lookForReply(
  ProviderContainer container, {
  required ChatMutationOwnerToken owner,
  required String chatId,
  required ChatSendPlaceholderHandle handle,
  required List<ChatMessage> reply,
  required UndecidedReplies undecided,
}) async {
  T? whileOpen<T>(T Function() work) {
    try {
      return work();
    } on StateError {
      return null;
    }
  }

  final pause = whileOpen(() => container.read(undecidedReplyPauseProvider));
  if (pause == null) return;
  final settled = undecided.settled(reply);
  Conversation? copy;
  for (final wait in [...undecidedReplyLooks, null]) {
    await (wait == null ? settled : Future.any([pause(wait), settled]));
    // An answer being written has the page. The look waits for its end.
    while (undecided.has(chatId, reply) &&
        (whileOpen(() => container.read(isChatStreamingProvider)) ?? false)) {
      await Future.any([pause(undecidedReplyLooks.first), settled]);
    }
    if (undecided.isOver) return;
    if (!undecided.has(chatId, reply)) break;
    try {
      copy = await _readSharedChat(owner, chatId, undecided, sent: handle);
    } catch (_) {
      continue;
    }
    // Another account can have come in during the read.
    if (undecided.isOver) return;
    if (!undecided.has(chatId, reply)) break;
    copy = null;
  }
  final arrived = undecided.arrived(reply);
  if (arrived == null) return;
  whileOpen(() {
    if (container.read(activeConversationProvider)?.id != chatId) return;
    if (!arrived) {
      _takeOffPage(container, reply.first.id);
    } else if (copy != null) {
      _showSharedChat(container, copy, follow: true);
    }
  });
  undecided
    ..tellReturned()
    ..onFound?.call(chatId);
}

/// Takes the question [questionId] and its answer off the page.
void _takeOffPage(dynamic ref, String questionId) {
  final messages = ref.read(chatMessagesProvider) as List<ChatMessage>;
  final at = messages.indexWhere((message) => message.id == questionId);
  if (at < 0) return;
  (ref.read(chatMessagesProvider.notifier) as ChatMessagesNotifier).setMessages(
    [...messages.take(at), ...messages.skip(at + 2)],
  );
}

/// Finds out what became of a reply whose send failed before the server said
/// that it has it. The [turn], saying so, where that can't be found out: it waits
/// for its chat to be opened again.
Future<List<ChatMessage>?> _settleSharedReply(
  dynamic ref, {
  required ChatMutationOwnerToken owner,
  required String chatId,
  required ChatSendPlaceholderHandle handle,
  required List<ChatMessage> turn,
  required UndecidedReplies undecided,
}) async {
  final cause = handle.failure!;
  final reason = chatMessageErrorFor(cause, _openWebUiSource(ref));
  Never notSent(SharedReplyRefusal refusal) {
    discardUncommittedChatSend(ref, handle);
    throw SharedReplyNotSent(refusal, reason);
  }

  List<ChatMessage> waits() {
    final maybeSent = answerErrorFor(
      AnswerErrorCode.maybeSent,
      _openWebUiSource(ref),
    );
    ChatMessage unsure(ChatMessage answer) =>
        answer.copyWith(isStreaming: false, error: maybeSent);
    // The message stays on the page, where it can be read and copied.
    if (handle.ownsActiveChat(ref)) {
      (ref.read(chatMessagesProvider.notifier) as ChatMessagesNotifier)
          .updateMessageById(handle.assistantMessageId, unsure);
    }
    handle.accepted = true;
    return [
      for (final message in turn)
        message.id == handle.assistantMessageId
            ? unsure(message)
            : handle._question ?? message,
    ];
  }

  if (!handle._storing) notSent(_refusalOf(cause));
  final Conversation? now;
  try {
    now = await _readSharedChat(owner, chatId, undecided, sent: handle);
  } catch (_) {
    if (_neverLeft(cause)) notSent(SharedReplyRefusal.unreachable);
    return waits();
  }
  final question = handle.userMessageId;
  if (now != null && now.messages.any((message) => message.id == question)) {
    handle.accepted = true;
    if (!handle.ownsActiveChat(ref)) return null;
    _showSharedChat(ref, now, follow: true);
    return null;
  }
  final userId = (ref.read(currentUserProvider2) as User?)?.id;
  // The server can still be at it.
  if (takesRepliesOf(now, userId) && _mayHaveArrived(cause)) return waits();
  // It was stopped, which is no refusal: it stands as any stopped message does.
  if (takesRepliesOf(now, userId) && cause is ChatCompletionStopped) return null;
  discardUncommittedChatSend(ref, handle);
  if (chatMutationTokenStillActive(ref, owner)) _showSharedChat(ref, now);
  throw SharedReplyNotSent(
    takesRepliesOf(now, userId)
        ? _refusalOf(cause)
        : SharedReplyRefusal.notAllowed,
    reason,
  );
}

SharedReplyRefusal _refusalOf(Object cause) =>
    cause is DioException && unansweredRequestOf(cause) != null
    ? SharedReplyRefusal.unreachable
    : SharedReplyRefusal.refused;

bool _mayHaveArrived(Object cause) =>
    cause is DioException &&
    unansweredRequestOf(cause) == UnansweredRequest.mayHaveArrived;

bool _neverLeft(Object cause) =>
    cause is DioException &&
    unansweredRequestOf(cause) == UnansweredRequest.neverSent;

/// The server's copy of chat [chatId], read as [owner]; null when it gives this
/// account none. Throws when the server didn't say.
///
/// The turn [sent] is in the copy if the server has it, though somebody went on
/// from an earlier message since: the copy is then the chat up to that turn. The
/// copy settles the [undecided] replies.
Future<Conversation?> _readSharedChat(
  ChatMutationOwnerToken owner,
  String chatId,
  UndecidedReplies undecided, {
  ChatSendPlaceholderHandle? sent,
}) async {
  final api = owner.openWebUiApi;
  if (api is! ApiService) throw StateError('No server to read the chat from.');
  final asked = undecided.of(chatId);
  try {
    final raw = await api.getChatRaw(
      chatId,
      authSnapshot: owner.openWebUiAuthSnapshot,
    );
    if (raw == null) return null;
    final copy = parseFullConversationModel(raw);
    final settled = undecided.settle(copy, raw, asked);
    // A reply never follows one that waits.
    if (copy.metadata[kChatWriteAccessMetadataKey] != true) return settled;
    final question = sent?.userMessageId;
    if (question == null || copy.messages.any((m) => m.id == question)) {
      return copy;
    }
    if (raw
        case {
          'chat':
              final Map<String, dynamic> chat &&
              {
                'history':
                    final Map<String, dynamic> history &&
                    {'messages': final Map stored},
              },
        }
        when stored.containsKey(question)) {
      final answer = sent!.assistantMessageId;
      final last = stored.containsKey(answer) ? answer : question;
      return parseFullConversationModel({
        ...raw,
        'chat': {
          ...chat,
          'history': {...history, 'currentId': last},
        },
      });
    }
    return copy;
  } on DioException catch (error) {
    if (saysChatIsGone(error.response)) return null;
    rethrow;
  }
}

/// Shows the open chat as [copy] has it, with its right to write; without one,
/// only that the right is gone. With [follow] an answer that runs in it is
/// followed to its end.
void _showSharedChat(dynamic ref, Conversation? copy, {bool follow = false}) {
  final active = ref.read(activeConversationProvider) as Conversation?;
  if (active == null) return;
  final messages =
      ref.read(chatMessagesProvider.notifier) as ChatMessagesNotifier;
  if (copy != null) {
    messages._adoptServerMessages(
      copy.messages,
      source: 'shared chat',
      justRead: true,
    );
  }
  final mayWrite = copy?.metadata[kChatWriteAccessMetadataKey] == true;
  final shown = withChatWriteAccess(active, mayWrite).copyWith(
    title: copy?.title ?? active.title,
    messages: ref.read(chatMessagesProvider) as List<ChatMessage>,
  );
  ref.read(activeConversationProvider.notifier).set(shown);
  if (follow) unawaited(messages._detectActiveOnOpen(shown));
}
