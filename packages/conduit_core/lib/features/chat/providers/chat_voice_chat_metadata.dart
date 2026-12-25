part of 'chat_providers.dart';

/// How long a chat a realtime call created waits for its server id, once its
/// creation was tried, before it is titled; offline any longer, it keeps the
/// title from its first words.
const _voiceChatServerIdWait = Duration(minutes: 2);

/// The root container, where a provider nothing overrides is made: it
/// outlives the scope or the page of the call that asks for a title.
final _accountContainerProvider = Provider<ProviderContainer>(
  (ref) => ref.container,
);

/// What the send does with the titling and tagging of a voice chat: it goes on
/// without them. A test waits for their end here.
@visibleForTesting
final voiceChatMetadataDetachedProvider =
    Provider<void Function(Future<void> run)>((ref) => unawaited);

/// Titles and tags the chat a realtime call's first exchange created.
///
/// The voice answered that exchange itself, so no chat completion ran to
/// generate them. Mirrors Open WebUI 0.12.1's web client
/// (`generateVoiceChatMetadata` in `Chat.svelte`): a generated title replaces
/// the one from the first words unless the chat was renamed meanwhile, and
/// generated tags are added, each as the user's settings allow, and neither
/// while those cannot be read: the user may have turned them off. Every request
/// goes as [session], the one that sent, through the client in use then
/// ([sendAuthorizedInOpenWebUiSession]), so a sign-in change on the way ends
/// the rest instead of sending the words with another account's credentials.
/// Stops quietly when anything fails.
Future<void> _generateVoiceChatMetadata(
  dynamic ref, {
  required AppDatabase db,
  required Object session,
  required SyncEngine syncEngine,
  required String localChatId,
  required String userMessageId,
  required String modelId,
  required String content,
  required String initialTitle,
  required Future<void> drained,
}) async {
  final ProviderContainer account = ref.read(_accountContainerProvider);
  bool current() =>
      identical(session, account.read(openWebUiAuthSessionEpochProvider));
  Future<T> send<T>(
    Future<T> Function(ApiService api, ApiAuthSnapshot authSnapshot) request,
  ) => sendAuthorizedInOpenWebUiSession(account, session, request);
  final titleLocks = ref.read(chatTitleLocksProvider) as ChatTitleLocks;
  // The locks of the chat's own database, whichever account is signed in by
  // the time the title is written.
  final chatLocks = chatLocksOf(db);
  final databases = ref.read(databaseManagerProvider) as DatabaseManager;
  final chats = ref.read(conversationsProvider.notifier) as Conversations;
  try {
    final chatId = await _createdChatServerId(
      db,
      syncEngine,
      localChatId: localChatId,
      userMessageId: userMessageId,
      drained: drained,
    );
    if (chatId == null) return;
    final userSettings = await _TurnUserSettings.read(
      account,
      session: session,
      first: () => send(
        (api, authSnapshot) => api.getUserSettings(authSnapshot: authSnapshot),
      ),
      stored: true,
      takesNothing: true,
    );
    // Named here since, though the server may not have heard of it.
    final named = (await db.chatsDao.getChat(chatId))?.title != initialTitle;
    final tasks = userSettings.backgroundTasks(
      shouldGenerateTitle: true,
      titleGiven: named,
    );
    final messages = [
      <String, dynamic>{'role': 'user', 'content': content},
    ];
    if (tasks['title_generation'] == true) {
      final title = (await send(
        (api, authSnapshot) => api.generateChatTitle(
          model: modelId,
          messages: messages,
          chatId: chatId,
          authSnapshot: authSnapshot,
        ),
      ))?.trim();
      // Leased as a rename is: an account switch to another server keeps
      // the database open for the title, and one closing already is not
      // asked to.
      final lease = title == null || title.isEmpty
          ? null
          : databases.tryAcquireLease(db);
      if (title != null &&
          title.isNotEmpty &&
          (lease != null || databases.serverIdForDatabase(db) == null)) {
        try {
          // A rename the user started meanwhile finishes first. The server's
          // title shows it, and one made elsewhere, so it is kept. In the
          // chat's lock too, stored and shown from there, as a rename is: a
          // pull of a title set elsewhere since lands after it, and keeps
          // that title.
          await titleLocks.runExclusive(
            chatId,
            () => chatLocks.runExclusive(chatId, () async {
              final saved = await send(
                (api, authSnapshot) =>
                    api.getConversation(chatId, authSnapshot: authSnapshot),
              );
              if (saved.title != initialTitle) return;
              await send(
                (api, authSnapshot) => api.updateConversation(
                  chatId,
                  title: title,
                  authSnapshot: authSnapshot,
                ),
              );
              db.chatsDao.noteTitleWritten(chatId, title);
              final stored = await db.chatsDao.updateServerGeneratedTitle(
                chatId,
                title,
              );
              if (current()) {
                chats.showTitle(chatId, stored ?? title);
              }
            }),
          );
        } finally {
          await lease?.release();
        }
      }
    }
    if (tasks['tags_generation'] == true) {
      final tags = await send(
        (api, authSnapshot) => api.generateChatTags(
          model: modelId,
          messages: messages,
          chatId: chatId,
          authSnapshot: authSnapshot,
        ),
      );
      for (final tag in tags) {
        await send(
          (api, authSnapshot) =>
              api.addChatTag(chatId, tag, authSnapshot: authSnapshot),
        );
      }
      if (tags.isNotEmpty && current()) {
        refreshConversationsCache(account);
      }
    }
  } catch (error, stackTrace) {
    DebugLogger.error(
      'voice-chat-metadata-failed',
      scope: 'chat/voice',
      error: error,
      stackTrace: stackTrace,
    );
  }
}

/// The server id of the chat created as [localChatId], once its creation
/// has synced; null when it is gone, or still unsynced
/// [_voiceChatServerIdWait] after its creation was tried. Older writes go out
/// first, and [drained] does not say they have: a drain asked for while
/// another runs returns at once, and that other one sends the chat. Nor does
/// it say when a creation failed: other chats can keep the drain going.
Future<String?> _createdChatServerId(
  AppDatabase db,
  SyncEngine syncEngine, {
  required String localChatId,
  required String userMessageId,
  required Future<void> drained,
}) async {
  // Listen before looking, so a remap committing in between is not missed.
  final remapped = syncEngine.remapEvents
      .where(
        (event) => event.entityKind == 'chat' && event.fromId == localChatId,
      )
      .map((event) => event.toId)
      .first;
  final owner = await resolveDurableChatMessageOwner(
    db,
    recordedChatId: localChatId,
    messageId: userMessageId,
    expectedRole: 'user',
  );
  if (owner == null || owner != localChatId) {
    remapped.ignore();
    return owner;
  }
  try {
    final create = await db.outboxDao.liveCreateForChat(localChatId);
    if (create != null && create.attempts == 0) {
      await db.outboxDao.untilTried(
        create,
        orUntil: Future.any<void>([
          remapped,
          drained.then((_) => syncEngine.untilCreateTried(localChatId)),
        ]),
      );
    }
    return await remapped.timeout(_voiceChatServerIdWait);
  } on Object {
    return null;
  }
}
