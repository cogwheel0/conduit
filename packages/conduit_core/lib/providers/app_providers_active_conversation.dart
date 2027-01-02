part of 'app_providers.dart';

final activeConversationProvider =
    NotifierProvider<ActiveConversationNotifier, Conversation?>(
      () => ActiveConversationNotifier(followsAccount: true),
    );

/// The LibreChat account that owns the Chats tab, or null.
final _libreChatAccountInChargeProvider = Provider<String?>(
  (ref) => ref.watch(primaryAccountKindProvider) == PrimaryAccountKind.libreChat
      ? ref.watch(activeLibreChatAccountProvider)?.id
      : null,
);

enum ActiveConversationRemapNamespace { openWebUi, direct, hermes, libreChat }

@immutable
class ActiveConversationInPlaceRemap {
  const ActiveConversationInPlaceRemap({
    required this.fromId,
    required this.toId,
    this.namespace = ActiveConversationRemapNamespace.openWebUi,
    this.openWebUiDatabase,
    this.openWebUiApi,
    this.openWebUiAuthSessionEpoch,
  });

  final String fromId;
  final String toId;
  final ActiveConversationRemapNamespace namespace;
  final Object? openWebUiDatabase;
  final Object? openWebUiApi;
  final Object? openWebUiAuthSessionEpoch;

  bool matches(
    String? previousId,
    String? nextId, {
    ActiveConversationRemapNamespace? namespace,
  }) =>
      previousId == fromId &&
      nextId == toId &&
      (namespace == null || this.namespace == namespace);

  bool matchesOpenWebUiContext({
    required Object? database,
    required Object? api,
    required Object? authSessionEpoch,
  }) =>
      namespace == ActiveConversationRemapNamespace.openWebUi &&
      identical(openWebUiDatabase, database) &&
      identical(openWebUiApi, api) &&
      identical(openWebUiAuthSessionEpoch, authSessionEpoch);
}

final activeConversationInPlaceRemapProvider =
    NotifierProvider<
      ActiveConversationInPlaceRemapNotifier,
      ActiveConversationInPlaceRemap?
    >(ActiveConversationInPlaceRemapNotifier.new);

class ActiveConversationInPlaceRemapNotifier
    extends Notifier<ActiveConversationInPlaceRemap?> {
  @override
  ActiveConversationInPlaceRemap? build() => null;

  void mark({
    required String fromId,
    required String toId,
    ActiveConversationRemapNamespace namespace =
        ActiveConversationRemapNamespace.openWebUi,
  }) {
    Object? database;
    Object? api;
    Object? authSessionEpoch;
    if (namespace == ActiveConversationRemapNamespace.openWebUi) {
      // Remapping the durable row has already happened by the time this
      // navigation marker is emitted. A temporarily failing context provider
      // must not poison the remap stream or leave the UI on the deleted local
      // id. Capture what is available; the later exact-context check fails
      // closed when any captured component cannot be reproduced.
      try {
        database = ref.read(appDatabaseProvider);
      } catch (_) {}
      try {
        api = ref.read(apiServiceProvider);
      } catch (_) {}
      try {
        authSessionEpoch = ref.read(openWebUiAuthSessionEpochProvider);
      } catch (_) {}
    }
    state = ActiveConversationInPlaceRemap(
      fromId: fromId,
      toId: toId,
      namespace: namespace,
      openWebUiDatabase: database,
      openWebUiApi: api,
      openWebUiAuthSessionEpoch: authSessionEpoch,
    );
  }
}

bool isActiveConversationInPlaceRemap(
  dynamic ref,
  String? previousId,
  String? nextId,
) {
  try {
    if (previousId == null || nextId == null) return false;
    final previousIdentity = ChatStorageIdentity.parse(previousId);
    final nextIdentity = ChatStorageIdentity.parse(nextId);
    if (previousIdentity.storage != null &&
        nextIdentity.storage != null &&
        previousIdentity.storage != nextIdentity.storage) {
      return false;
    }
    final active = ref.read(activeConversationProvider) as Conversation?;
    if (active == null || !conversationMatchesScopedId(active, nextId)) {
      return false;
    }
    final namespace = _activeConversationRemapNamespaceFor(active);
    final remap = ref.read(activeConversationInPlaceRemapProvider);
    if (remap?.matches(
          previousIdentity.rawId,
          nextIdentity.rawId,
          namespace: namespace,
        ) !=
        true) {
      return false;
    }
    if (namespace != ActiveConversationRemapNamespace.openWebUi) return true;
    return remap!.matchesOpenWebUiContext(
      database: ref.read(appDatabaseProvider),
      api: ref.read(apiServiceProvider),
      authSessionEpoch: ref.read(openWebUiAuthSessionEpochProvider),
    );
  } catch (_) {
    return false;
  }
}

/// Goes up as another chat is opened, or none: the same one opened again after that is
/// told from one that was open all along. Only to compare.
final openChatVisitProvider = NotifierProvider<OpenChatVisit, int>(
  OpenChatVisit.new,
);

class OpenChatVisit extends Notifier<int> {
  @override
  int build() => 0;

  void next() => state++;
}

class ActiveConversationNotifier extends Notifier<Conversation?> {
  ActiveConversationNotifier({this.followsAccount = false});

  /// Whether a LibreChat chat closes once its account no longer owns the
  /// Chats tab, and an Open WebUI account's once somebody else has that. The
  /// app's open chat does; a chat session's scope is ended by its host.
  final bool followsAccount;

  @override
  Conversation? build() {
    if (followsAccount) {
      // Closed here, not by a listener elsewhere: what reads both the open
      // chat and the account then rebuilds once, with the chat closed. A
      // write from outside while providers refresh can rebuild it twice,
      // which in a debug build stops every provider until a restart.
      ref.listen(_libreChatAccountInChargeProvider, (previous, _) {
        final open = state;
        if (previous != null && open != null && isLibreChatConversation(open)) {
          set(null);
        }
      });
      ref.listen(activeAccountHolderProvider, (_, _) {
        final open = state;
        if (open != null &&
            accountChangeEndsChat(
              AccountChange.openWebUiSession,
              chatOwnerOf(open),
            )) {
          set(null);
        }
      });
    }
    return null;
  }

  void set(Conversation? conversation) {
    final previous = state;
    final selectionChanged = previous == null
        ? conversation != null
        : conversation == null ||
              !isSameStoredConversation(previous, conversation);
    if (selectionChanged) {
      ref.read(hermesSessionNavigationEpochProvider.notifier).bump();
      ref.read(openChatVisitProvider.notifier).next();
    }
    state = previous == null || conversation == null
        ? conversation
        : keepAccountAnswered(previous, conversation);
  }

  void remapIdInPlace({required String fromId, required String toId}) {
    final current = state;
    if (current == null || current.id != fromId) return;
    final namespace = _activeConversationRemapNamespaceFor(current);
    ref
        .read(activeConversationInPlaceRemapProvider.notifier)
        .mark(fromId: fromId, toId: toId, namespace: namespace);
    state = inheritNativeHermesConversationProvenance(
      current,
      current.copyWith(id: toId),
    );
  }

  void clear() {
    ref.read(hermesSessionNavigationEpochProvider.notifier).bump();
    ref.read(openChatVisitProvider.notifier).next();
    state = null;
  }
}

ActiveConversationRemapNamespace _activeConversationRemapNamespaceFor(
  Conversation conversation,
) {
  final storage = chatStorageKindOf(conversation);
  // Storage ownership and the transport used by the latest turn are separate.
  // A direct/Hermes turn inside a server-owned chat still needs the exact
  // OpenWebUI database/API remap fence.
  if (storage == ChatStorageKind.openWebUi) {
    return ActiveConversationRemapNamespace.openWebUi;
  }
  if (storage == ChatStorageKind.libreChat) {
    return ActiveConversationRemapNamespace.libreChat;
  }
  if (isNativeHermesConversation(conversation)) {
    return ActiveConversationRemapNamespace.hermes;
  }
  if (conversation.metadata['backend'] == 'direct' ||
      storage == ChatStorageKind.directLocal) {
    return ActiveConversationRemapNamespace.direct;
  }
  return ActiveConversationRemapNamespace.openWebUi;
}

/// Settles each Direct answer stored as still being written while no run
/// here writes it: the process that ran it quit or died mid-reply. Without
/// it the chat would open writing, with Stop offered for nothing and Send
/// refused. Returns whether there was one: the caller reads the chat again,
/// as a run may also have finished or replaced it meanwhile.
///
/// One this device wrote is ended for good: its end goes to the server, whose copy
/// would have it running again otherwise. One another device may be writing stays
/// as it is for as long as that can be ([kDirectAnswerLongest]), and is ended
/// here alone after that.
///
/// Under the chat's lock, so a run's own writes, which take it too, land
/// whole before or after; one that started after the check here writes its
/// placeholder over the settled row. The chat keeps its time, so opening it does
/// not move it in the list here. One ended here alone is not marked for a push
/// (which another device shows as Unread) either; a row already owed to the
/// server stays dirty, its push still to go.
Future<bool> _settleOrphanedDirectAnswers(
  Ref ref,
  Conversation conversation, {
  required String chatId,
  required ChatDatabaseLocation location,
}) async {
  final registry = ref.read(directRunRegistryProvider);
  final now = ref.read(syncClockProvider).nowEpochSeconds();
  final orphans = <String>[
    for (final message in conversation.messages)
      if (message.role == 'assistant' &&
          message.isStreaming &&
          message.metadata?['transport'] == kDirectTransport &&
          directAnswerIsCutOff(
            message,
            storage: location.storage,
            now: now,
          ) &&
          !registry.hasLiveIntentForMessage(message.id))
        message.id,
  ];
  if (orphans.isEmpty) return false;
  try {
    final messages = location.database.messagesDao;
    await ref.read(chatLocksProvider).runExclusive(chatId, () async {
      for (final id in orphans) {
        if (registry.hasLiveIntentForMessage(id)) continue;
        final row = await messages.getMessage(chatId, id);
        if (row == null) continue;
        final payload = jsonDecode(row.payload);
        if (payload is! Map<String, dynamic> || payload['isStreaming'] != true) {
          continue;
        }
        final error = answerErrorFor(
          AnswerErrorCode.cutOff,
          const AnswerSource(AnswerSource.genericKind),
        );
        final empty = !storedAnswerShowsAnything(row.content, payload);
        final metadata = payload['metadata'];
        if (location.storage == ChatStorageKind.openWebUi &&
            (metadata is! Map || metadata[kWrittenHereMetadataKey] != true)) {
          await messages.markAssistantStopped(
            chatId: chatId,
            messageId: id,
            keepDirty: true,
            unlessEnded: error,
            saysWhy: empty,
          );
          continue;
        }
        await ref.read(chatDatabaseRepositoryProvider).persistDirectMessages(
          location,
          chatId: chatId,
          messages: [
            MessageRowData(
              id: id,
              chatId: chatId,
              parentId: row.parentId,
              role: row.role,
              content: row.content,
              model: row.model,
              createdAt: row.createdAt,
              orderIndex: row.orderIndex,
              payload: {
                ...payload,
                'isStreaming': false,
                'done': true,
                if (empty) 'error': error.toJson(),
                'metadata': <String, dynamic>{
                  if (metadata is Map)
                    for (final entry in metadata.entries)
                      '${entry.key}': entry.value,
                  if (location.storage == ChatStorageKind.openWebUi)
                    kSettledHereMetadataKey: true,
                },
              },
            ),
          ],
          updatedAt: (await location.database.chatsDao.getChat(
            chatId,
          ))?.updatedAt,
        );
      }
    });
  } catch (error, stackTrace) {
    DebugLogger.error(
      'orphaned-direct-settle-failed',
      scope: 'conversation',
      error: error,
      stackTrace: stackTrace,
      data: {'id': chatId},
    );
  }
  return true;
}

// Provider to load full conversation with messages
@riverpod
Future<Conversation> loadConversation(Ref ref, String conversationId) {
  final keepAliveLink = ref.keepAlive();
  return _loadConversation(ref, conversationId).whenComplete(() {
    // Riverpod disposes by the provider, not by the load: closed for one that is gone,
    // the link would take the chat from those who listen to the next.
    if (ref.mounted) keepAliveLink.close();
  });
}

/// The first answer of [loadConversationProvider]: the chat, or why it could
/// not be read.
Future<Conversation> loadConversationOnce(
  ProviderContainer container,
  String conversationId,
) => readFirstAnswer(container, loadConversationProvider(conversationId));

/// Tells who waits for a chat that it is not on this device, and is read from
/// its server now.
final conversationReadsProvider = Provider<ConversationReads>(
  (ref) => ConversationReads(),
);

final class ConversationReads {
  final _waiting = <String, void Function()>{};

  /// Calls [tell] as [conversationId] turns to its server, until the function
  /// returned is called.
  void Function() whenFromServer(String conversationId, void Function() tell) {
    _waiting[conversationId] = tell;
    return () {
      if (identical(_waiting[conversationId], tell)) {
        _waiting.remove(conversationId);
      }
    };
  }

  void _fromServer(String conversationId) => _waiting[conversationId]?.call();
}

/// This device keeps no such chat, and no server is asked for it: it is gone.
final class ChatNotKeptException extends StateError {
  ChatNotKeptException(super.message);
}

Future<Conversation> _loadConversation(Ref ref, String conversationId) async {
  final identity = ChatStorageIdentity.parse(conversationId);
  final rawConversationId = identity.rawId;
  // A shared chat's id is this app's: it was read whole when its link was
  // opened, and is nowhere else.
  if (isSharedLinkChatId(rawConversationId)) {
    final open = ref.read(activeConversationProvider);
    if (open?.id == rawConversationId) return open!;
    throw StateError('A shared chat is opened from its link');
  }
  // A Hermes session's chat is its gateway's: only this device is read for
  // it, and no server of any backend is asked, which would hand that server
  // the session's id.
  final hermesSessionChat = rawConversationId.startsWith(
    kHermesSessionConversationIdPrefix,
  );
  // Preserve database provenance from the selected summary when possible.
  // Prefixing makes locally-created ids collision-resistant, while the marker
  // handles imported or legacy rows whose ids do collide.
  Conversation? summary;
  final active = ref.read(activeConversationProvider);
  final activeConfirmsOpenWebUiOwnership =
      identity.storage == null &&
      chatStorageKindOf(active) == ChatStorageKind.openWebUi;
  if (active != null &&
      (identity.storage != null || activeConfirmsOpenWebUiOwnership) &&
      conversationMatchesScopedId(active, conversationId)) {
    // Legacy callers still pass raw OpenWebUI ids. An explicitly annotated
    // active summary can restore that ownership while the merged list loads;
    // a Direct-local or unannotated active row is never trusted for this.
    summary = active;
  } else {
    final conversations = ref.read(conversationsProvider).asData?.value;
    if (conversations != null) {
      final index = _conversationIndexForSelection(
        conversations,
        conversationId,
      );
      if (index >= 0) {
        summary = conversations[index];
      }
    }
  }
  final preferredStorage =
      identity.storage ??
      (rawConversationId.startsWith('direct-local:')
          ? ChatStorageKind.directLocal
          : null) ??
      chatStorageKindOf(summary);

  final openWebUiOwnership = captureOpenWebUiConversationRead(ref);
  // Who last answered it, for which model it opens on: read beside it, so that
  // its page does not wait for that.
  final notesRead = openWebUiOwnership == null || hermesSessionChat
      ? null
      : ref
            .read(chatConnectionNotesProvider.future)
            .then<void>((_) {}, onError: (Object _) {});
  final repository = ref.read(chatDatabaseRepositoryProvider);
  // The LibreChat account's database as the load starts. An account switch
  // replaces it; a chat read from the old one must never be handed to the
  // account that took over.
  final libreChatDatabase = repository.libreChatLocation?.database;
  bool libreChatReadIsCurrent(AppDatabase? database) =>
      libreChatDatabase != null &&
      identical(database, libreChatDatabase) &&
      identical(
        ref.read(chatDatabaseRepositoryProvider).libreChatLocation?.database,
        libreChatDatabase,
      );
  Future<LocatedConversation?> readStored() => repository.loadConversation(
    rawConversationId,
    preferred: preferredStorage,
    locationIsCurrent: (location) => switch (location.storage) {
      ChatStorageKind.openWebUi =>
        openWebUiOwnership != null &&
            identical(location.database, openWebUiOwnership.database) &&
            openWebUiConversationReadIsCurrent(ref, openWebUiOwnership),
      ChatStorageKind.libreChat => libreChatReadIsCurrent(location.database),
      ChatStorageKind.directLocal => true,
    },
    offload: (envelope) => ref
        .read(workerManagerProvider)
        .schedule(
          parseFullConversationModelWorker,
          envelope,
          debugLabel: 'db.assembleConversation',
        ),
  );
  LocatedConversation? located;
  var deletedHere = false;
  try {
    located = await readStored();
    deletedHere =
        located == null &&
        ((await openWebUiOwnership?.database?.chatsDao.getChat(
              rawConversationId,
            ))?.deleted ??
            false);
    // Read again once an orphaned Direct answer is settled: every message
    // is then as stored, the settled one finished and one that a run
    // finished, or took over, meanwhile as that run left it.
    if (located != null &&
        await _settleOrphanedDirectAnswers(
          ref,
          located.conversation,
          chatId: rawConversationId,
          location: located.location,
        )) {
      located = await readStored() ?? located;
    }
  } catch (error, stackTrace) {
    // Asked for anew meanwhile: who waits gets that load's answer, not this one's.
    if (!ref.mounted) rethrow;
    DebugLogger.error(
      'load-failed',
      scope: 'conversation/cache',
      error: error,
      stackTrace: stackTrace,
      data: {
        'id': conversationId,
        'storage': preferredStorage?.name ?? 'unknown',
      },
    );
    // Only an explicitly OpenWebUI-owned summary may use the network fallback.
    // Unknown provenance can mean the same raw id exists in both stores; in
    // that case fetching OpenWebUI would silently cross the storage boundary.
    if (preferredStorage != ChatStorageKind.openWebUi) {
      Error.throwWithStackTrace(error, stackTrace);
    }
  }
  // Another person's, stored as the account's once: it is read from its server.
  // Not once the account has changed, to which every chat read here is another's.
  if (located != null &&
      located.location.storage == ChatStorageKind.openWebUi &&
      openWebUiOwnership != null &&
      openWebUiConversationReadIsCurrent(ref, openWebUiOwnership) &&
      await located.location.database.dropIfOthers(
        ref.read(chatLocksProvider),
        rawConversationId,
            reader: ref.read(currentUserProvider2)?.id,
          ) ==
          OthersChat.dropped) {
    located = null;
  }
  if (located != null) {
    if (located.location.storage == ChatStorageKind.openWebUi &&
        (openWebUiOwnership == null ||
            !identical(
              located.location.database,
              openWebUiOwnership.database,
            ) ||
            !openWebUiConversationReadIsCurrent(ref, openWebUiOwnership))) {
      throw OpenWebUiConversationOwnershipException(
        OpenWebUiConversationOwnershipFailureReason.changedWhileLoading,
      );
    }
    if (located.location.storage == ChatStorageKind.libreChat &&
        !libreChatReadIsCurrent(located.location.database)) {
      throw const LibreChatAccountChangedException();
    }
    if (located.location.storage == ChatStorageKind.openWebUi) await notesRead;
    final local = withChatStorageProvenance(
      located.conversation,
      located.location.storage,
    );
    DebugLogger.log(
      'load-local-ok',
      scope: 'conversation',
      data: {
        'id': conversationId,
        'messages': local.messages.length,
        'storage': located.location.storage.name,
      },
    );
    if (located.location.storage == ChatStorageKind.openWebUi &&
        !hermesSessionChat) {
      await scheduleOpenedChatRefresh(
        ref,
        rawConversationId,
        ownership: openWebUiOwnership,
      );
      // Sizing the refresh awaited the database; recheck before handing out
      // this account's chat.
      if (openWebUiOwnership == null ||
          !openWebUiConversationReadIsCurrent(ref, openWebUiOwnership)) {
        throw OpenWebUiConversationOwnershipException(
          OpenWebUiConversationOwnershipFailureReason.changedWhileLoading,
        );
      }
    }
    return local;
  }

  if (preferredStorage == ChatStorageKind.directLocal) {
    throw ChatNotKeptException('On-device conversation is unavailable');
  }
  if (hermesSessionChat) {
    throw ChatNotKeptException('A Hermes chat is not stored on a server');
  }
  // A LibreChat chat is never fetched from Open WebUI, whatever its id: one
  // not stored yet, or without its messages, comes from its own server. So
  // does any chat of unknown provenance while a LibreChat account owns the
  // Chats tab, since Open WebUI is parked.
  if (preferredStorage == ChatStorageKind.libreChat ||
      (preferredStorage == null &&
          ref.read(primaryAccountKindProvider) ==
              PrimaryAccountKind.libreChat)) {
    // No LibreChat account owned the Chats tab as the load started (Open
    // WebUI does, or LibreChat's store is not open yet): its server is not
    // asked for a chat that tab could not show.
    if (libreChatDatabase == null) {
      throw StateError('LibreChat conversation is unavailable');
    }
    // A new chat whose first reply is still being written here is not
    // pulled until it ends: it opens as the run named it, and the run puts
    // its messages back.
    final started = ref
        .read(libreChatActiveGenerationsProvider.notifier)
        .startedChat(rawConversationId);
    if (started != null) {
      return withChatStorageProvenance(started, ChatStorageKind.libreChat);
    }
    // Another account's by now: its server is told nothing of this chat.
    if (!libreChatReadIsCurrent(libreChatDatabase)) {
      throw const LibreChatAccountChangedException();
    }
    ref.read(conversationReadsProvider)._fromServer(conversationId);
    final pulled = await ref
        .read(libreChatPrimarySyncProvider)
        .pullChatNow(rawConversationId);
    // The pull read the database of the account in use when it started.
    if (!libreChatReadIsCurrent(libreChatDatabase)) {
      throw const LibreChatAccountChangedException();
    }
    if (pulled == null) {
      throw LibreChatChatUnavailableException();
    }
    DebugLogger.log(
      'load-librechat-ok',
      scope: 'conversation',
      data: {'messages': pulled.messages.length},
    );
    return withChatStorageProvenance(pulled, ChatStorageKind.libreChat);
  }

  if (openWebUiOwnership == null ||
      !openWebUiConversationReadIsCurrent(ref, openWebUiOwnership)) {
    // The demo's chats are stored nowhere: the list has them whole.
    if (demoIsOn(ref.read)) {
      final chats = await ref.read(conversationsProvider.future);
      return chats.firstWhere((chat) => chat.id == rawConversationId);
    }
    throw OpenWebUiConversationOwnershipException(
      OpenWebUiConversationOwnershipFailureReason.unavailable,
    );
  }
  // Its server still has it until it has taken the delete, or refuses it.
  if (deletedHere) {
    throw ChatNotKeptException('The chat was deleted on this device');
  }
  final api = openWebUiOwnership.api;
  if (api == null) {
    throw Exception('No API service available');
  }

  ref.read(conversationReadsProvider)._fromServer(conversationId);
  DebugLogger.log(
    'load-start',
    scope: 'conversation',
    data: {'id': conversationId},
  );
  // Materialize the local row so the next open is DB-first, from the same
  // download. Another user's chat (shared folder) stays network-only: the
  // sync store would otherwise push edits to it and it can never appear in
  // this user's chat list.
  final currentUserId = ref.read(currentUserProvider2)?.id;
  final undecided = ref.read(undecidedRepliesProvider);
  final waiting = undecided.of(rawConversationId);
  Map<String, dynamic>? answered;
  var fullConversation = await fetchChatNowForOpen(
    ref,
    rawConversationId,
    storeIf: (response) {
      answered = response;
      return !isReadOnlySharedOwner(
        response['user_id']?.toString(),
        currentUserId,
      );
    },
  );
  if (!openWebUiConversationReadIsCurrent(ref, openWebUiOwnership)) {
    throw OpenWebUiConversationOwnershipException(
      OpenWebUiConversationOwnershipFailureReason.changedWhileFetching,
    );
  }
  if (fullConversation == null) {
    // The sync engine had nothing to give: fetch directly and store it in the
    // background instead. Bound to the session just checked: another can sign
    // in while the deletes still to land are read.
    final authSnapshot = api.captureAuthSnapshot();
    try {
      fullConversation = await readChatWithoutUnsentDeletes(
        ref,
        api,
        openWebUiOwnership.database,
        rawConversationId,
        authSnapshot: authSnapshot,
      );
    } on DioException {
      if (api.authSnapshotIsCurrent(authSnapshot)) rethrow;
      throw OpenWebUiConversationOwnershipException(
        OpenWebUiConversationOwnershipFailureReason.changedWhileFetching,
      );
    }
    if (!openWebUiConversationReadIsCurrent(ref, openWebUiOwnership)) {
      throw OpenWebUiConversationOwnershipException(
        OpenWebUiConversationOwnershipFailureReason.changedWhileFetching,
      );
    }
    // What the sync engine read is older than this copy.
    answered = null;
    if (!isReadOnlySharedConversation(
      fullConversation,
      ref.read(currentUserProvider2)?.id,
    )) {
      schedulePullChatNow(
        ref,
        rawConversationId,
        ownership: openWebUiOwnership,
      );
    }
  }
  DebugLogger.log(
    'load-ok',
    scope: 'conversation',
    data: {'messages': fullConversation.messages.length},
  );

  // Read without the sync engine, it is one branch: another can have a reply.
  if (answered == null && undecided.hasAny(rawConversationId)) {
    try {
      answered = await api.getChatRaw(
        rawConversationId,
        authSnapshot: api.captureAuthSnapshot(),
      );
    } catch (_) {
      // Not known, then: the reply goes on waiting.
    }
    if (!openWebUiConversationReadIsCurrent(ref, openWebUiOwnership)) {
      throw OpenWebUiConversationOwnershipException(
        OpenWebUiConversationOwnershipFailureReason.changedWhileFetching,
      );
    }
  }
  scheduleMicrotask(undecided.tellReturned);
  return withChatStorageProvenance(
    undecided.settle(fullConversation, answered, waiting),
    ChatStorageKind.openWebUi,
  );
}
