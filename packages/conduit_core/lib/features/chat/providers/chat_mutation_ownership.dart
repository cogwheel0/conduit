part of 'chat_providers.dart';

/// Collision-free runtime ownership for asynchronous chat mutations.
///
/// Stored conversations include their database provenance. Unstored direct
/// and Hermes conversations use backend-specific namespaces so an id collision
/// cannot let late work from one backend mutate another backend's active chat.
String chatMutationOwnerScopeForConversation(Conversation conversation) {
  final storage = chatStorageKindOf(conversation);
  if (storage != null) {
    return ChatStorageIdentity(
      rawId: conversation.id,
      storage: storage,
    ).scopedId;
  }
  if (conversation.metadata['backend'] == kDirectTransport) {
    return 'conduit-direct-runtime://${Uri.encodeComponent(conversation.id)}';
  }
  if (isNativeHermesConversation(conversation)) {
    return hermesChatMutationOwnerScope(conversation.id);
  }
  // Unannotated conversations retain their historical OpenWebUI ownership.
  return ChatStorageIdentity(
    rawId: conversation.id,
    storage: ChatStorageKind.openWebUi,
  ).scopedId;
}

/// The scope of a chat of Hermes's own list.
String hermesChatMutationOwnerScope(String chatId) =>
    'conduit-hermes-runtime://${Uri.encodeComponent(chatId)}';

/// Storage-scoped owner for a server-backed OpenWebUI chat.
///
/// Raw ids are not sufficient here because a direct-local chat may legally
/// use the same id. Completion runners use this value to decide whether their
/// target still owns the globally-visible chat state after an async boundary.
String openWebUiChatMutationOwnerScope(String chatId) => ChatStorageIdentity(
  rawId: chatId,
  storage: ChatStorageKind.openWebUi,
).scopedId;

/// Immutable ownership captured before an asynchronous chat mutation starts.
/// OpenWebUI ownership includes the exact API and database instances so equal
/// raw ids on two configured servers remain distinct. Direct/Hermes ownership
/// continues to use its backend-scoped conversation identity.
final class ChatMutationOwnerToken {
  const ChatMutationOwnerToken._({
    required this.conversation,
    required this.ownerConversationId,
    required this.usesOpenWebUiContext,
    required this.openWebUiDatabase,
    required this.openWebUiApi,
    required this.openWebUiAuthSnapshot,
    required this.openWebUiAuthSessionEpoch,
    required this.draft,
  });

  final Conversation? conversation;

  /// Which empty draft it is, with no [conversation]: another New Chat's is
  /// another chat ([ChatPicksSession.conversation]).
  final Object? draft;
  final String? ownerConversationId;
  final bool usesOpenWebUiContext;
  final AppDatabase? openWebUiDatabase;
  final Object? openWebUiApi;
  final ApiAuthSnapshot? openWebUiAuthSnapshot;
  final Object? openWebUiAuthSessionEpoch;
}

ChatMutationOwnerToken captureChatMutationOwner(
  dynamic ref,
  Conversation? conversation,
) {
  final ownerConversationId = conversation == null
      ? null
      : chatMutationOwnerScopeForConversation(conversation);
  final isOpenWebUi =
      conversation == null ||
      ownerConversationId == openWebUiChatMutationOwnerScope(conversation.id);
  final openWebUiApi = isOpenWebUi ? _readApiServiceOrNull(ref) : null;
  return ChatMutationOwnerToken._(
    conversation: conversation,
    ownerConversationId: ownerConversationId,
    usesOpenWebUiContext: isOpenWebUi,
    openWebUiDatabase: isOpenWebUi ? _readAppDatabaseOrNull(ref) : null,
    openWebUiApi: openWebUiApi,
    openWebUiAuthSnapshot: openWebUiApi is ApiService
        ? openWebUiApi.captureAuthSnapshot()
        : null,
    openWebUiAuthSessionEpoch: isOpenWebUi
        ? _readOpenWebUiAuthSessionEpoch(ref)
        : null,
    draft: conversation == null ? _readChatDraft(ref) : null,
  );
}

/// The account, its sign-in session and the chat a send was asked for in,
/// named before the send waits on anything ([chatSendOwnerIsCurrent]): the
/// Open WebUI session, and the LibreChat account (while LibreChat owns the
/// Chats tab) and Hermes connection, which change apart from it. With them the
/// notes and pages in the composer's tray then: a send that takes any takes
/// those or none ([chatSendTrayIsCurrent]).
///
/// [temporary] and [folderId] are what the message was sent as: the chat it
/// goes on in decides, or for a new one the switch and the folder on show. A
/// send uses these and never asks again: what changes later is the next
/// message's. Only a server that turns out to keep every chat temporary
/// ([_chatsAreKeptTemporary]) still makes an unstored one so.
///
/// [question] takes what the send's question about its Hermes chat says to the
/// session it starts. [model] is the one it is asked of ([TurnModel]).
typedef ChatSendOwner = ({
  Object? api,
  Object? authSessionEpoch,
  String? libreChatAccountId,
  String? hermesConnectionId,
  ChatMutationOwnerToken chat,
  List<ChatContextAttachment> tray,
  bool temporary,
  String? folderId,
  HermesHistoryQuestion question,
  TurnModel model,
});

/// What one send, or one answer asked for again, is told of its Hermes chat
/// before it goes on in another session: whether the messages so far go along.
/// It goes with that send alone, so no other can change it. What was answered
/// goes with it too: a send prepared before it goes doesn't ask again.
final class HermesHistoryQuestion {
  bool _asked = false;
  bool? _goesAlong;

  /// The gateway said the same before anything of the chat was changed for
  /// the send: it is not asked again, and what was said stays true. A session
  /// made with the messages is refused by a gateway that takes none.
  bool _settled = false;

  /// It was answered, and the send could go on: where it was, with [_stays]
  /// what was offered and what was in use, or on the connection it switched to.
  bool _answered = false;
  (_NamedHermesConnection, _NamedHermesConnection)? _stays;

  /// It was answered, and the send could not go.
  ChatSendNotSent? _refusal;
}

/// A saved connection's name and identity as a question named it, both null
/// for one that is not saved any more.
typedef _NamedHermesConnection = (String?, String?);

/// Asked again within one send, that send keeps its [question] and its [model].
ChatSendOwner captureChatSendOwner(
  dynamic ref, {
  HermesHistoryQuestion? question,
  TurnModel? model,
}) {
  final chat = ref.read(activeConversationProvider) as Conversation?;
  return (
    api: _readApiServiceOrNull(ref),
    authSessionEpoch: _readOpenWebUiAuthSessionEpoch(ref),
    libreChatAccountId: _readPrimaryLibreChatAccountId(ref),
    hermesConnectionId: _readHermesConnectionId(ref),
    chat: captureChatMutationOwner(ref, chat),
    tray: ref.read(contextAttachmentsProvider),
    temporary: chat == null
        ? _newChatIsTemporary(ref.read)
        : isUnstoredChat(chat),
    folderId: chat == null
        ? ref.read(pendingFolderIdProvider) as String?
        : chat.folderId,
    question: question ?? HermesHistoryQuestion(),
    model: model ?? TurnModel.chosenNow(ref, chat),
  );
}

/// [asked], sent as a temporary message from here on.
ChatSendOwner _askedAsTemporary(ChatSendOwner asked) =>
    _askedWith(asked, temporary: true);

/// [asked], answered by [model]: one the host set for it since.
ChatSendOwner askedOnModel(ChatSendOwner asked, TurnModel model) =>
    _askedWith(asked, model: model);

/// [asked], its new chat made in [folderId], or in none for null.
ChatSendOwner askedInFolder(ChatSendOwner asked, String? folderId) =>
    _askedWith(asked, folder: (id: folderId));

ChatSendOwner _askedWith(
  ChatSendOwner asked, {
  bool? temporary,
  TurnModel? model,
  ({String? id})? folder,
}) => (
  api: asked.api,
  authSessionEpoch: asked.authSessionEpoch,
  libreChatAccountId: asked.libreChatAccountId,
  hermesConnectionId: asked.hermesConnectionId,
  chat: asked.chat,
  tray: asked.tray,
  temporary: temporary ?? asked.temporary,
  folderId: folder == null ? asked.folderId : folder.id,
  question: asked.question,
  model: model ?? asked.model,
);

/// Whether a new chat sent now is a temporary one: the switch is on, or the
/// account's server makes every chat temporary, however the switch was left.
/// LibreChat's chats are not that server's.
bool _newChatIsTemporary(T Function<T>(ProviderListenable<T>) read) {
  if (read(temporaryChatEnabledProvider)) return true;
  final model = read(selectedModelProvider);
  if (model != null && isLibreChatModel(model)) return false;
  return read(temporaryChatEnforcedProvider);
}

/// Whether the account's server makes every chat temporary, as its rights say
/// now: they can arrive while a send waits. Not for a LibreChat send. With
/// [session], what another account's say since is nothing to it.
bool _chatsAreKeptTemporary(dynamic ref, {Object? session}) =>
    (session == null ||
        identical(session, _readOpenWebUiAuthSessionEpoch(ref))) &&
    ref.read(temporaryChatEnforcedProvider) as bool;

/// Refuses a comparison that would start a chat ([active] is null) such a
/// server does not keep.
void _refuseComparisonKeptTemporary(
  dynamic ref,
  Conversation? active, {
  required Object? session,
}) {
  if (active != null || !_chatsAreKeptTemporary(ref, session: session)) return;
  throw const ComparisonAdmissionException(
    ComparisonAdmissionFailure.unavailable,
  );
}

/// Whether the composer's tray still holds the notes and pages [owner] named.
bool chatSendTrayIsCurrent(dynamic ref, ChatSendOwner owner) =>
    const ListEquality<Object?>().equals(
      ref.read(contextAttachmentsProvider) as List<Object?>,
      owner.tray,
    );

/// Whether the account, session and chat [owner] named still hold. Once
/// another has taken over, the send goes nowhere and takes none of its files.
bool chatSendOwnerIsCurrent(dynamic ref, ChatSendOwner owner) =>
    identical(_readApiServiceOrNull(ref), owner.api) &&
    identical(_readOpenWebUiAuthSessionEpoch(ref), owner.authSessionEpoch) &&
    _readPrimaryLibreChatAccountId(ref) == owner.libreChatAccountId &&
    _readHermesConnectionId(ref) == owner.hermesConnectionId &&
    chatMutationTokenStillActive(ref, owner.chat);

/// Notes whether [next], open now after [previous], is the chat the empty draft
/// has become: it holds the messages [shown] there.
void _noteChatOfDraft(
  Ref ref,
  Conversation? previous,
  Conversation? next,
  List<ChatMessage> shown,
) {
  final made =
      previous == null &&
      next != null &&
      next.messages.any((message) => shown.any((m) => m.id == message.id));
  ref.read(chatPicksSessionProvider.notifier).draftIsOpenChat = made;
  if (made) ref.read(isManualModelSelectionProvider.notifier).goOnIn(next);
}

/// Whether the new chat [owner] was named in is the open one by now: its first
/// message has made it. For what a person had open meanwhile, as a list to
/// pick from; a message named for the empty draft does not go into the chat.
bool chatOfDraftIsOpen(dynamic ref, ChatSendOwner owner) {
  final session =
      ref.read(chatPicksSessionProvider.notifier) as ChatPicksSession;
  return owner.chat.conversation == null &&
      ref.read(activeConversationProvider) != null &&
      session.draftIsOpenChat &&
      identical(session.conversation, owner.chat.draft) &&
      _chatMutationAccountIsCurrent(ref, owner.chat) &&
      _readPrimaryLibreChatAccountId(ref) == owner.libreChatAccountId &&
      _readHermesConnectionId(ref) == owner.hermesConnectionId;
}

/// Whether the chat [owner] named is open, of the same account and session.
bool chatSendChatIsOpen(dynamic ref, ChatSendOwner owner) =>
    chatSendAccountIsCurrent(ref, owner) &&
    chatMutationTokenStillActive(ref, owner.chat);

/// Whether what keeps the chat [owner] named still holds, whichever chat is
/// open: the Open WebUI session, the LibreChat account or the Hermes
/// connection, each only for a chat of its own. A chat on this device
/// depends on none of them, whatever answers in it.
bool chatSendAccountIsCurrent(dynamic ref, ChatSendOwner owner) {
  final chat = owner.chat.conversation;
  if (owner.chat.usesOpenWebUiContext &&
      (!identical(_readApiServiceOrNull(ref), owner.api) ||
          !identical(
            _readOpenWebUiAuthSessionEpoch(ref),
            owner.authSessionEpoch,
          ))) {
    return false;
  }
  if ((chat == null || isLibreChatConversation(chat)) &&
      _readPrimaryLibreChatAccountId(ref) != owner.libreChatAccountId) {
    return false;
  }
  return !isNativeHermesConversation(chat) ||
      _readHermesConnectionId(ref) == owner.hermesConnectionId;
}

String? _readPrimaryLibreChatAccountId(dynamic ref) {
  try {
    if (ref.read(primaryAccountKindProvider) != PrimaryAccountKind.libreChat) {
      return null;
    }
    return (ref.read(activeLibreChatAccountProvider) as LibreChatAccount?)?.id;
  } catch (_) {
    return null;
  }
}

String? _readHermesConnectionId(dynamic ref) {
  try {
    return ref.read(hermesActiveConnectionIdProvider) as String?;
  } catch (_) {
    return null;
  }
}

void _requireChatMutationOpenWebUiAuthSession(
  dynamic ref,
  ChatMutationOwnerToken token,
) {
  if (!token.usesOpenWebUiContext || token.openWebUiApi == null) return;
  final capturedEpoch = token.openWebUiAuthSessionEpoch;
  if (capturedEpoch == null ||
      !identical(capturedEpoch, _readOpenWebUiAuthSessionEpoch(ref))) {
    throw StateError(
      'The OpenWebUI authentication session changed while preparing files.',
    );
  }
}

/// Whether the account and session [token] was named in are still in charge,
/// whichever chat is open.
bool _chatMutationAccountIsCurrent(dynamic ref, ChatMutationOwnerToken token) =>
    !token.usesOpenWebUiContext ||
    // One named before the account's store opened holds once it is open.
    (token.openWebUiDatabase == null ||
            identical(_readAppDatabaseOrNull(ref), token.openWebUiDatabase)) &&
        identical(_readApiServiceOrNull(ref), token.openWebUiApi) &&
        identical(
          _readOpenWebUiAuthSessionEpoch(ref),
          token.openWebUiAuthSessionEpoch,
        );

/// Never for a shared chat ([isSharedLinkChatId]): it takes no change and no
/// message, whoever asks.
bool chatMutationTokenStillActive(dynamic ref, ChatMutationOwnerToken token) {
  if (isSharedLinkChatId(token.conversation?.id)) return false;
  if (!_chatMutationAccountIsCurrent(ref, token)) return false;
  final current = ref.read(activeConversationProvider) as Conversation?;
  final origin = token.conversation;
  if (origin == null || current == null) {
    return origin == null &&
        current == null &&
        identical(_readChatDraft(ref), token.draft);
  }
  if (token.ownerConversationId ==
      chatMutationOwnerScopeForConversation(current)) {
    return true;
  }
  if (!token.usesOpenWebUiContext) {
    return false;
  }
  final remap = ref.read(activeConversationInPlaceRemapProvider);
  return _openWebUiRemapMatchesOwner(
        remap,
        fromId: origin.id,
        toId: current.id,
        database: token.openWebUiDatabase,
        api: token.openWebUiApi,
        authSessionEpoch: token.openWebUiAuthSessionEpoch,
      ) &&
      chatMutationOwnerScopeForConversation(current) ==
          openWebUiChatMutationOwnerScope(current.id);
}

bool _openWebUiRemapMatchesOwner(
  ActiveConversationInPlaceRemap? remap, {
  required String fromId,
  required String toId,
  required Object? database,
  required Object? api,
  required Object? authSessionEpoch,
}) =>
    remap?.matches(
          fromId,
          toId,
          namespace: ActiveConversationRemapNamespace.openWebUi,
        ) ==
        true &&
    remap!.matchesOpenWebUiContext(
      database: database,
      api: api,
      authSessionEpoch: authSessionEpoch,
    );

final class OpenWebUiCompletionOwner {
  OpenWebUiCompletionOwner({
    required this.chatId,
    required this.database,
    required this.api,
    required this.contextWasCoherent,
    required this.authSessionEpoch,
    this.authSnapshot,
  });

  String chatId;
  final AppDatabase? database;
  final Object? api;
  final bool contextWasCoherent;
  final Object? authSessionEpoch;

  /// [api]'s session as the owner was captured: a request sent with it is
  /// refused once another session has replaced it.
  final ApiAuthSnapshot? authSnapshot;
}

OpenWebUiCompletionOwner captureOpenWebUiCompletionOwner(
  dynamic ref, {
  required String chatId,
  AppDatabase? database,
  Object? api,
}) {
  final capturedDatabase = database ?? _readAppDatabaseOrNull(ref);
  final capturedApi = api ?? _readApiServiceOrNull(ref);
  final capturedSocket = _readOpenWebUiSocketForApi(ref, capturedApi);
  return OpenWebUiCompletionOwner(
    chatId: chatId,
    database: capturedDatabase,
    api: capturedApi,
    authSessionEpoch: _readOpenWebUiAuthSessionEpoch(ref),
    authSnapshot: capturedApi is ApiService
        ? capturedApi.captureAuthSnapshot()
        : null,
    contextWasCoherent: _openWebUiContextTupleIsCoherent(
      ref,
      database: capturedDatabase,
      api: capturedApi,
      socket: capturedSocket,
    ),
  );
}

/// Whether [ownerConversationId] still owns the active global chat state.
bool chatMutationOwnerScopeIsActive(dynamic ref, String ownerConversationId) {
  final active = ref.read(activeConversationProvider) as Conversation?;
  return active != null &&
      chatMutationOwnerScopeForConversation(active) == ownerConversationId;
}

/// Returns the active OpenWebUI id when it still represents [chatId], including
/// the one explicit in-place remap recorded by the active-conversation owner.
String? activeOpenWebUiChatIdForMutation(
  dynamic ref,
  OpenWebUiCompletionOwner owner,
) {
  if (!openWebUiCompletionContextIsCurrent(ref, owner)) return null;
  final active = ref.read(activeConversationProvider) as Conversation?;
  if (active == null ||
      chatMutationOwnerScopeForConversation(active) !=
          openWebUiChatMutationOwnerScope(active.id)) {
    return null;
  }
  if (active.id == owner.chatId) return owner.chatId;
  final remap = ref.read(activeConversationInPlaceRemapProvider);
  return _openWebUiRemapMatchesOwner(
        remap,
        fromId: owner.chatId,
        toId: active.id,
        database: owner.database,
        api: owner.api,
        authSessionEpoch: owner.authSessionEpoch,
      )
      ? active.id
      : null;
}

bool openWebUiCompletionContextIsCurrent(
  dynamic ref,
  OpenWebUiCompletionOwner owner,
) {
  if (!owner.contextWasCoherent) return false;
  final database = _readAppDatabaseOrNull(ref);
  final api = _readApiServiceOrNull(ref);
  return identical(database, owner.database) &&
      identical(api, owner.api) &&
      identical(_readOpenWebUiAuthSessionEpoch(ref), owner.authSessionEpoch) &&
      _openWebUiContextTupleIsCoherent(
        ref,
        database: database,
        api: api,
        socket: _readOpenWebUiSocketForApi(ref, api),
      );
}

bool _sameOpenWebUiOwnerContext(
  OpenWebUiCompletionOwner? left,
  OpenWebUiCompletionOwner right,
) =>
    left != null &&
    left.contextWasCoherent &&
    right.contextWasCoherent &&
    identical(left.database, right.database) &&
    identical(left.api, right.api) &&
    identical(left.authSessionEpoch, right.authSessionEpoch);

/// Resolves an OpenWebUI completion placeholder's current durable chat id after
/// a possible local-to-server remap. The lookup is confined to the OpenWebUI
/// database, so a colliding direct-local row or an unrelated Hermes remap can
/// never redirect recovery.
Future<String> resolveOpenWebUiCompletionChatId(
  dynamic ref, {
  required OpenWebUiCompletionOwner owner,
  required String assistantMessageId,
}) async {
  final recordedChatId = owner.chatId;
  try {
    final database = owner.database;
    if (database != null) {
      final resolved = await resolveDurableChatMessageOwner(
        database,
        recordedChatId: recordedChatId,
        messageId: assistantMessageId,
        expectedRole: 'assistant',
      );
      if (resolved != null) return resolved;
    }
  } catch (_) {}

  // A truly inline request may have no durable row. It may follow a remap only
  // when the active OpenWebUI context carries that exact in-place remap and the
  // current UI still owns this assistant placeholder. Headless work never
  // follows sync metadata alone.
  final activeId = activeOpenWebUiChatIdForMutation(ref, owner);
  if (activeId != null && activeId != recordedChatId) {
    final currentMessages = ref.read(chatMessagesProvider) as List<ChatMessage>;
    final ownsPlaceholder = currentMessages.any(
      (message) =>
          message.id == assistantMessageId && message.role == 'assistant',
    );
    if (ownsPlaceholder) return activeId;
  }
  return recordedChatId;
}
