part of 'app_providers.dart';

@Riverpod(keepAlive: true)
class Conversations extends _$Conversations {
  static const int _regularPageSize = 200;
  static const int _archivedPageSize = 200;

  int _databaseWatchGeneration = 0;
  StreamSubscription<List<LocatedChatListEntry>>? _databaseSubscription;
  StreamSubscription<int>? _archivedCountSubscription;
  Future<void> _databaseWatchCancellation = Future<void>.value();
  Object? _paginationRepository;
  bool? _paginationIncludesOpenWebUi;
  Object? _paginationAuthSessionEpoch;
  int _regularChatLimit = _regularPageSize;
  int _archivedChatLimit = 0;
  bool _hasMoreRegularChats = false;
  bool _isLoadingMoreRegularChats = false;
  int _archivedChatCount = 0;
  bool _hasMoreArchivedChats = false;
  bool _isLoadingMoreArchivedChats = false;
  List<Conversation>? _lastSuccessfulDatabaseProjection;

  /// The rows [_lastSuccessfulDatabaseProjection] was read from, one per
  /// conversation; null for the demo list.
  List<LocatedChatListEntry>? _lastSuccessfulDatabaseEntries;

  bool hasMoreRegularChats() => _hasMoreRegularChats;
  bool isLoadingMoreRegularChats() => _isLoadingMoreRegularChats;
  int archivedChatCount() => _archivedChatCount;
  bool hasMoreArchivedChats() => _hasMoreArchivedChats;
  bool isLoadingMoreArchivedChats() => _isLoadingMoreArchivedChats;
  bool archivedChatsVisible() => _archivedChatLimit > 0;

  @override
  Future<List<Conversation>> build() async {
    ref.watch(_conversationListPageTickProvider);
    final generation = ++_databaseWatchGeneration;
    final previousSubscription = _databaseSubscription;
    final previousArchivedCountSubscription = _archivedCountSubscription;
    _databaseSubscription = null;
    _archivedCountSubscription = null;
    ref.onDispose(() {
      if (generation == _databaseWatchGeneration) {
        _databaseWatchGeneration++;
        final subscription = _databaseSubscription;
        final archivedCountSubscription = _archivedCountSubscription;
        _databaseSubscription = null;
        _archivedCountSubscription = null;
        unawaited(
          _queueDatabaseWatchCancellation(
            subscription,
            archivedCountSubscription,
          ),
        );
      }
    });
    await _queueDatabaseWatchCancellation(
      previousSubscription,
      previousArchivedCountSubscription,
    );
    if (!ref.mounted || generation != _databaseWatchGeneration) {
      return const <Conversation>[];
    }

    if (ref.watch(reviewerModeProvider)) {
      final conversations = _demoConversations();
      // Force the next real database build to establish a fresh ownership
      // context. Demo rows must never become the retained fallback for a
      // production watch that fails before its first emission.
      _paginationRepository = null;
      _paginationIncludesOpenWebUi = null;
      _paginationAuthSessionEpoch = null;
      _lastSuccessfulDatabaseProjection = conversations;
      _lastSuccessfulDatabaseEntries = null;
      _hasMoreRegularChats = false;
      _isLoadingMoreRegularChats = false;
      _archivedChatCount = conversations
          .where((chat) => !chat.pinned && chat.archived)
          .length;
      _hasMoreArchivedChats = false;
      _isLoadingMoreArchivedChats = false;
      return conversations;
    }

    final accessPhase = ref.watch(openWebUiDatabaseAccessProvider);
    final certifiedServerId = ref.watch(
      openWebUiCertifiedDatabaseServerProvider,
    );
    final activeServerId = ref.watch(
      activeServerProvider.select((value) => value.asData?.value?.id),
    );
    final openWebUiDatabase = ref.watch(appDatabaseProvider);
    final unmanagedOpenWebUiDatabase =
        openWebUiDatabase != null &&
        ref
                .watch(databaseManagerProvider)
                .serverIdForDatabase(openWebUiDatabase) ==
            null;
    final includeOpenWebUi =
        accessPhase == OpenWebUiDatabaseAccessPhase.open &&
        ((certifiedServerId != null && certifiedServerId == activeServerId) ||
            unmanagedOpenWebUiDatabase);

    // Rebuild the repository when the active Open WebUI database changes. The
    // direct-local database is independent and remains available while signed
    // out or while switching servers.
    final repository = ref.watch(chatDatabaseRepositoryProvider);
    // A LibreChat account owning the Chats tab lists its own database, which
    // the repository holds only while that account is signed in.
    final includeAccountDatabase =
        includeOpenWebUi || repository.hasLibreChatDatabase;
    final authSessionEpoch = ref.watch(openWebUiAuthSessionEpochProvider);
    if (!identical(_paginationRepository, repository) ||
        _paginationIncludesOpenWebUi != includeAccountDatabase ||
        !identical(_paginationAuthSessionEpoch, authSessionEpoch)) {
      _lastSuccessfulDatabaseProjection = null;
      _lastSuccessfulDatabaseEntries = null;
      _paginationRepository = repository;
      _paginationIncludesOpenWebUi = includeAccountDatabase;
      _paginationAuthSessionEpoch = authSessionEpoch;
      _regularChatLimit = _regularPageSize;
      _archivedChatLimit = 0;
      _hasMoreRegularChats = false;
      _isLoadingMoreRegularChats = false;
      _archivedChatCount = 0;
      _hasMoreArchivedChats = false;
      _isLoadingMoreArchivedChats = false;
    }

    final completer = Completer<List<Conversation>>();
    // Cold-start instrumentation (CDT-RFC-001 §10 Budget 1): time from build()
    // start to the FIRST narrow-projection emission. Numeric-only data (no chat
    // content) so nothing untrusted is logged.
    final coldStart = Stopwatch()..start();
    final listStream = includeAccountDatabase
        ? repository.watchMergedChatList(
            regularLimit: _regularChatLimit + 1,
            archivedLimit: _archivedChatLimit > 0 ? _archivedChatLimit + 1 : 0,
          )
        : repository.watchDirectLocalChatList(
            regularLimit: _regularChatLimit + 1,
            archivedLimit: _archivedChatLimit > 0 ? _archivedChatLimit + 1 : 0,
          );
    final archivedCountStream = includeAccountDatabase
        ? repository.watchMergedArchivedChatCount()
        : repository.watchDirectLocalArchivedChatCount();
    final archivedCountSubscription = archivedCountStream.listen(
      (count) {
        if (generation != _databaseWatchGeneration) return;
        final normalizedCount = math.max(0, count);
        final changed = normalizedCount != _archivedChatCount;
        _archivedChatCount = normalizedCount;
        _hasMoreArchivedChats = _archivedChatCount > _archivedChatLimit;
        if (changed && completer.isCompleted && ref.mounted) {
          final current = state.asData?.value;
          if (current != null) {
            state = AsyncData<List<Conversation>>(
              List<Conversation>.unmodifiable(current),
            );
          }
        }
      },
      onError: (Object error, StackTrace stackTrace) {
        if (generation != _databaseWatchGeneration) return;
        DebugLogger.error(
          'archived-count-watch-failed',
          scope: 'conversations/watch',
          error: error,
          stackTrace: stackTrace,
        );
      },
    );
    _archivedCountSubscription = archivedCountSubscription;
    final subscription = listStream.listen(
      (entries) {
        if (generation != _databaseWatchGeneration) return;
        final activeEntries = entries
            .where(
              (located) => !located.entry.pinned && !located.entry.archived,
            )
            .toList(growable: false);
        final archivedEntries = entries
            .where((located) => !located.entry.pinned && located.entry.archived)
            .toList(growable: false);
        final includedUnpinned = <LocatedChatListEntry>{
          ...activeEntries.take(_regularChatLimit),
          ...archivedEntries.take(_archivedChatLimit),
        };
        final pagedEntries = entries
            .where(
              (located) =>
                  located.entry.pinned || includedUnpinned.contains(located),
            )
            .toList(growable: false);
        _hasMoreRegularChats = activeEntries.length > _regularChatLimit;
        _isLoadingMoreRegularChats = false;
        _hasMoreArchivedChats =
            archivedEntries.length > _archivedChatLimit ||
            _archivedChatCount > _archivedChatLimit;
        _isLoadingMoreArchivedChats = false;
        final conversations = List<Conversation>.unmodifiable(
          pagedEntries.map((located) {
            return withChatStorageProvenance(
              conversationFromListEntry(located.entry),
              located.storage,
            );
          }),
        );
        _lastSuccessfulDatabaseProjection = conversations;
        _lastSuccessfulDatabaseEntries = pagedEntries;
        final shown = _withOwnReadStates(conversations, pagedEntries);
        if (!completer.isCompleted) {
          coldStart.stop();
          DebugLogger.log(
            'cold-start-ms',
            scope: 'perf/list',
            data: {'ms': coldStart.elapsedMilliseconds, 'rows': entries.length},
          );
          completer.complete(shown);
          return;
        }
        // Drift invalidates table watchers on ANY chats write, including
        // sync-cycle upserts that change nothing — every background pull
        // re-emitted an identical projection here as fresh objects, and the
        // drawer rebuilt every mounted tile for it. Conversation is freezed
        // (structural ==), so drop emissions that match the PUBLISHED state
        // exactly; comparing against the published value (not the previous
        // raw projection) keeps emissions that must correct a diverged
        // optimistic in-memory update flowing through.
        if (const ListEquality<Object?>().equals(state.asData?.value, shown)) {
          return;
        }
        if (ref.mounted) {
          state = AsyncData<List<Conversation>>(shown);
        }
      },
      onError: (Object error, StackTrace stackTrace) {
        if (generation != _databaseWatchGeneration) return;
        _isLoadingMoreRegularChats = false;
        _isLoadingMoreArchivedChats = false;
        DebugLogger.error(
          'watch-failed',
          scope: 'conversations/watch',
          error: error,
          stackTrace: stackTrace,
        );
        if (!completer.isCompleted) {
          final retained = _lastSuccessfulDatabaseProjection;
          if (retained != null) {
            // A pagination/replacement watch can fail before its first row.
            // Keep the last projection from this exact repository/account
            // context instead of publishing a synthetic empty conversation
            // list. A true cold-start failure remains observable below.
            final entries = _lastSuccessfulDatabaseEntries;
            completer.complete(
              List<Conversation>.unmodifiable(
                entries == null
                    ? retained
                    : _withOwnReadStates(retained, entries),
              ),
            );
          } else {
            completer.completeError(error, stackTrace);
          }
        } else if (ref.mounted) {
          final current = state.asData?.value;
          if (current != null) {
            state = AsyncData<List<Conversation>>(
              List<Conversation>.unmodifiable(current),
            );
          }
        }
      },
    );
    _databaseSubscription = subscription;
    return completer.future;
  }

  Future<void> _queueDatabaseWatchCancellation(
    StreamSubscription<List<LocatedChatListEntry>>? subscription, [
    StreamSubscription<int>? archivedCountSubscription,
  ]) {
    final prior = _databaseWatchCancellation;
    final cancellation = () async {
      await prior;
      try {
        await subscription?.cancel();
      } catch (_) {
        // A stale/closed Drift executor must not reject an async provider build
        // or escape as an unhandled error during provider disposal.
        try {
          DebugLogger.error(
            'watch-cancel-failed',
            scope: 'conversations/watch',
          );
        } catch (_) {}
      }
      try {
        await archivedCountSubscription?.cancel();
      } catch (_) {
        try {
          DebugLogger.error(
            'archived-count-watch-cancel-failed',
            scope: 'conversations/watch',
          );
        } catch (_) {}
      }
    }();
    _databaseWatchCancellation = cancellation;
    return cancellation;
  }

  /// Refreshing pulls changed rows and reconciles remote deletions; the
  /// database stream delivers the result. Folders are part of every pull
  /// cycle, so [includeFolders] needs no extra work.
  Future<void> refresh({
    bool includeFolders = false,
    bool forceFresh = false,
  }) async {
    final folderConversationRefresh = ref.read(
      _folderConversationRefreshTickProvider.notifier,
    );
    // Local-only direct chats are already live through Drift. Refresh the
    // account side when it is available.
    final sync = ref.read(primarySyncProvider);
    if (sync.canSync) {
      await sync.requestPull(reason: 'refresh');
      // A normal pull uses the 24-hour background deletion throttle. A user
      // initiated refresh must also run the unthrottled reconcile so chats
      // deleted from another client disappear immediately.
      await sync.reconcileNow();
    }
    folderConversationRefresh.bumpIfMounted();
  }

  /// Expands the live database window; the replacement stream remains the
  /// source of truth and includes all pinned rows regardless of age.
  Future<void> loadMore() async {
    if (_isLoadingMoreRegularChats || !_hasMoreRegularChats) return;
    _isLoadingMoreRegularChats = true;
    _regularChatLimit += _regularPageSize;
    ref.read(_conversationListPageTickProvider.notifier).bump();
    await Future<void>.delayed(Duration.zero);
  }

  /// Opens or releases the independently paged archived-row window.
  Future<void> setArchivedChatsVisible(bool visible) async {
    final nextLimit = visible ? _archivedPageSize : 0;
    if ((visible && _archivedChatLimit > 0) ||
        (!visible && _archivedChatLimit == 0)) {
      return;
    }
    _archivedChatLimit = nextLimit;
    _isLoadingMoreArchivedChats = visible;
    _hasMoreArchivedChats = _archivedChatCount > _archivedChatLimit;
    ref.read(_conversationListPageTickProvider.notifier).bump();
    await Future<void>.delayed(Duration.zero);
  }

  /// Expands only the archived-row window; active-chat pagination is untouched.
  Future<void> loadMoreArchived() async {
    if (_archivedChatLimit <= 0 ||
        _isLoadingMoreArchivedChats ||
        !_hasMoreArchivedChats) {
      return;
    }
    _isLoadingMoreArchivedChats = true;
    _archivedChatLimit += _archivedPageSize;
    _hasMoreArchivedChats = _archivedChatCount > _archivedChatLimit;
    ref.read(_conversationListPageTickProvider.notifier).bump();
    await Future<void>.delayed(Duration.zero);
  }

  void removeConversation(String id) {
    final identity = ChatStorageIdentity.parse(id);
    final current = state.asData?.value;
    final index = current == null
        ? -1
        : _conversationIndexForSelection(current, id);
    final removedConversation = index >= 0 ? current![index] : null;
    if (current != null) {
      if (index >= 0) {
        final updated = <Conversation>[...current]..removeAt(index);
        _replaceState(updated);
      }
    }
    // The caller already confirmed any required remote deletion. Drop the row
    // from the database that owns it. Local-only direct chats never touch the
    // active Open WebUI database or its outbox.
    final storage = chatStorageKindOf(removedConversation) ?? identity.storage;
    final directLocal =
        isDirectLocalConversation(removedConversation) ||
        (removedConversation == null &&
            identity.storage == ChatStorageKind.directLocal);
    final db = directLocal
        ? ref.read(directLocalDatabaseProvider)
        : storage == ChatStorageKind.libreChat
        ? ref.read(chatDatabaseRepositoryProvider).libreChatLocation?.database
        : ref.read(appDatabaseProvider);
    final rawId = identity.rawId;
    if (db == null || isTemporaryChat(rawId)) return;
    final locks = storage == ChatStorageKind.libreChat
        ? ref.read(libreChatChatLocksProvider)
        : ref.read(chatLocksProvider);
    final folderConversationRefresh = ref.read(
      _folderConversationRefreshTickProvider.notifier,
    );
    unawaited(
      locks
          .runExclusive(
            rawId,
            () => directLocal
                ? db.chatsDao.deleteLocalOnlyChat(rawId)
                : db.chatsDao.hardDelete(rawId),
          )
          .then((_) => folderConversationRefresh.bumpIfMounted())
          .catchError((Object error, StackTrace stackTrace) {
            DebugLogger.error(
              'row-delete-failed',
              scope: 'conversations',
              error: error,
              stackTrace: stackTrace,
              data: {'id': rawId},
            );
          }),
    );
  }

  void upsertConversation(
    Conversation conversation, {
    bool trustFolderConversation = false,
  }) {
    final current = state.asData?.value ?? const <Conversation>[];
    final existingIndex = _conversationIndexForSelection(
      current,
      conversationScopedId(conversation),
    );
    final existing = existingIndex >= 0 ? current[existingIndex] : null;
    var preparedConversation = existing == null
        ? conversation
        : conversation.copyWith(
            lastReadAt: _latestDateTime(
              existing.lastReadAt,
              conversation.lastReadAt,
            ),
          );
    final existingStorage = chatStorageKindOf(existing);
    if (existingStorage != null) {
      preparedConversation = withChatStorageProvenance(
        preparedConversation,
        existingStorage,
      );
    }
    final updated = <Conversation>[...current];
    if (existingIndex >= 0) {
      updated[existingIndex] = preparedConversation;
    } else {
      updated.add(preparedConversation);
    }
    _replaceState(updated);
    _writeEnvelopeStub(preparedConversation);
  }

  void upsertConversations(
    Iterable<Conversation> conversations, {
    bool trustFolderConversations = false,
  }) {
    for (final conversation in conversations) {
      upsertConversation(conversation);
    }
  }

  void updateConversation(
    String id,
    Conversation Function(Conversation conversation) transform, {
    bool trustFolderConversation = false,
  }) {
    final current = state.asData?.value;
    final index = current == null
        ? -1
        : _conversationIndexForSelection(current, id);
    if (current == null || index < 0) {
      // The chat list stream has not loaded yet, or this id is absent from the
      // loaded projection. Request a reconcile pull so the server-confirmed
      // envelope mutation is not lost (mirrors Folders.updateFolder).
      _requestConversationReconcilePull(
        action: current == null ? 'update-cold' : 'update-missing',
      );
      return;
    }
    final existing = current[index];
    var transformed = transform(existing);
    final storage = chatStorageKindOf(existing);
    if (storage != null) {
      transformed = withChatStorageProvenance(transformed, storage);
    }
    final updated = <Conversation>[...current]..[index] = transformed;
    _replaceState(updated);
    _writeEnvelopeUpdate(transformed);
  }

  void _requestConversationReconcilePull({required String action}) {
    _submitReconcilePull(
      ref,
      reason: 'conversations-reconcile',
      scope: 'conversations',
      action: action,
    );
  }

  /// Each chat's reads still being written, by its database and raw id (two
  /// accounts, or an account and this device, may hold the same id).
  final Map<(AppDatabase, String), _ReadWrites> _readWrites =
      <(AppDatabase, String), _ReadWrites>{};

  /// The read states this device has shown, by database and raw id, until
  /// the list shows them from the database ([_withOwnReadStates]).
  final Map<(AppDatabase, String), _OwnReadState> _ownReadStates =
      <(AppDatabase, String), _OwnReadState>{};

  /// [listed], as just read from the database into [entries] (one per
  /// conversation), with the read states this device has shown since. A
  /// list can reach here holding rows read before such a change was stored:
  /// the merged stores' list sends the account's last rows again whenever
  /// the on-device list changes (`_combineChatLists`). A row read once the
  /// change was stored ([ChatListEntry.readStatesStored]) shows the
  /// database's own read state, whatever changed it since, and so does one
  /// showing the read shown or a later one: the database never lowers a
  /// read.
  List<Conversation> _withOwnReadStates(
    List<Conversation> listed,
    List<LocatedChatListEntry> entries,
  ) {
    if (_ownReadStates.isEmpty) return listed;
    List<Conversation>? kept;
    _ownReadStates.removeWhere((key, own) {
      final index = _conversationIndexForSelection(listed, own.id);
      if (index < 0) return true;
      final conversation = listed[index];
      try {
        final identity = ChatStorageIdentity.parse(own.id);
        if (!identical(_readDatabase(conversation, identity), key.$1)) {
          return true;
        }
      } catch (_) {
        // Storage that cannot be read now cannot tell which chat is listed.
        return true;
      }
      final storedAt = own.storedAt;
      final read = conversation.lastReadAt;
      if ((storedAt != null &&
              entries[index].entry.readStatesStored >= storedAt) ||
          (own.shown.millisecondsSinceEpoch != 0 &&
              read != null &&
              !read.isBefore(own.shown))) {
        return true;
      }
      if (conversation.lastReadAt != own.shown) {
        (kept ??= <Conversation>[...listed])[index] = conversation.copyWith(
          lastReadAt: own.shown,
        );
      }
      return false;
    });
    final shown = kept;
    return shown == null ? listed : List<Conversation>.unmodifiable(shown);
  }

  /// Completes once the read is stored, with an error when it could not be
  /// (no database holds the chat, or the write failed, which takes the read
  /// shown back); throws at once when the chat cannot be looked up. A read
  /// no later than the one shown completes with the write still storing
  /// that one, unless it is [explicit], the user's own Mark as Read, which
  /// is always stored: it ends a hold the read shown can't tell
  /// ([ChatsDao.setLastReadAt]).
  Future<void> markConversationRead(
    String id,
    DateTime readAt, {
    bool explicit = false,
  }) {
    if (id.isEmpty) return Future<void>.value();
    final identity = ChatStorageIdentity.parse(id);
    final rawId = identity.rawId;
    final current = state.asData?.value;
    final index = current == null
        ? -1
        : _conversationIndexForSelection(current, id);
    final listed = index >= 0 ? current![index] : null;
    final db = _readDatabase(listed, identity);
    final temporary = isTemporaryChat(rawId);
    if (db == null && !temporary) {
      return Future<void>.error(StateError('no database holds chat $rawId'));
    }
    if (listed != null) {
      final existing = listed.lastReadAt;
      if (existing != null && !readAt.isAfter(existing)) {
        if (explicit && db != null && !temporary) {
          // The list shows a read no earlier: this write only ends a hold,
          // and the reads skipped here go on waiting for the read shown.
          return db.chatsDao.setLastReadAt(
            rawId,
            _epochSecondsOf(readAt),
            explicit: true,
          );
        }
        return (db == null ? null : _readWrites[(db, rawId)])?.newest ??
            Future<void>.value();
      }
      final updated = <Conversation>[...current!]
        ..[index] = listed.copyWith(lastReadAt: readAt);
      _replaceState(updated);
    }
    if (db == null || temporary) return Future<void>.value();
    final key = (db, rawId);
    final own = listed == null
        ? null
        : _ownReadStates[key] = _OwnReadState(
            id,
            readAt,
            before: _ownReadStates[key],
          );
    // Pre-existing UI-only read marks come from the device clock; the DAO's
    // max() rule means the column is never lowered and the value never enters
    // watermark logic.
    final write = db.chatsDao.setLastReadAt(
      rawId,
      _epochSecondsOf(readAt),
      explicit: explicit,
    );
    final writes = _readWrites.putIfAbsent(key, _ReadWrites.new);
    if (listed != null && !writes.seeded) {
      // Nothing optimistic is shown yet: the list holds what is stored.
      writes
        ..seeded = true
        ..stored = _latestDateTime(writes.stored, listed.lastReadAt);
    }
    final entry = (readAt, write);
    writes.pending.add(entry);
    void settled() {
      writes.pending.remove(entry);
      if (writes.pending.isEmpty && identical(_readWrites[key], writes)) {
        _readWrites.remove(key);
      }
    }

    write.then(
      (_) {
        own
          ?..storedAt = db.chatsDao.readStatesStored
          ..before = null;
        writes.stored = _latestDateTime(writes.stored, readAt);
        settled();
      },
      onError: (Object _) {
        settled();
        if (own != null) {
          own.failed = true;
          if (identical(_ownReadStates[key], own)) {
            // A read this one replaced still needs its own record.
            final standing = own.standing;
            if (standing == null) {
              _ownReadStates.remove(key);
            } else {
              _ownReadStates[key] = standing;
            }
          }
        }
        if (listed != null) {
          _takeBackRead(id, readAt, writes.goingBackTo, db);
        }
      },
    );
    return write;
  }

  /// The database that stores chat [id]'s reads.
  AppDatabase? _readDatabaseOf(String id) {
    final current = state.asData?.value;
    final index = current == null
        ? -1
        : _conversationIndexForSelection(current, id);
    return _readDatabase(
      index >= 0 ? current![index] : null,
      ChatStorageIdentity.parse(id),
    );
  }

  /// The database that stores chat [listed]'s reads, or, while it is not
  /// listed, that of the storage [identity] names, or its raw id's
  /// on-device prefix.
  AppDatabase? _readDatabase(
    Conversation? listed,
    ChatStorageIdentity identity,
  ) {
    final directLocal =
        isDirectLocalConversation(listed) ||
        (listed == null &&
            (identity.storage == ChatStorageKind.directLocal ||
                (identity.storage == null &&
                    identity.rawId.startsWith('direct-local:'))));
    final libreChat =
        isLibreChatConversation(listed) ||
        (listed == null && identity.storage == ChatStorageKind.libreChat);
    return directLocal
        ? ref.read(directLocalDatabaseProvider)
        : libreChat
        ? ref.read(chatDatabaseRepositoryProvider).libreChatLocation?.database
        : ref.read(appDatabaseProvider);
  }

  /// A read that could not be stored in [db] goes from the list too, unless
  /// a later one replaced it, so asking again writes it: back to [before],
  /// or to the newer read [db] last published for the chat. Only while the
  /// list still shows [db]'s chat: another account's may share the id, and
  /// even the read time.
  void _takeBackRead(
    String id,
    DateTime readAt,
    DateTime? before,
    AppDatabase db,
  ) {
    if (!ref.mounted) return;
    final current = state.asData?.value;
    final index = current == null
        ? -1
        : _conversationIndexForSelection(current, id);
    if (index < 0 || current![index].lastReadAt != readAt) return;
    var back = before;
    try {
      final identity = ChatStorageIdentity.parse(id);
      if (!identical(_readDatabase(current[index], identity), db)) return;
      final published = _lastSuccessfulDatabaseProjection;
      final at = published == null
          ? -1
          : _conversationIndexForSelection(published, id);
      if (at >= 0 && identical(_readDatabase(published![at], identity), db)) {
        back = _latestDateTime(back, published[at].lastReadAt);
      }
    } catch (_) {
      // Storage that cannot be read now cannot tell which chat is listed.
      return;
    }
    _replaceState(
      <Conversation>[...current]
        ..[index] = current[index].copyWith(lastReadAt: back),
    );
  }

  /// Re-reads the drawer's folder listings, which load their rows once
  /// rather than following the list stream, after a caller's database write.
  void refreshFolderConversations() {
    if (!ref.mounted) return;
    ref.read(_folderConversationRefreshTickProvider.notifier).bumpIfMounted();
  }

  /// Shows the chat [id] as unread at once, once the caller has stored it.
  /// The database row takes over once the list shows it. Returns what
  /// [forgetConversationUnread] takes if the server refuses.
  Object? showConversationUnread(String id) {
    if (!ref.mounted) return null;
    final current = state.asData?.value;
    final index = current == null
        ? -1
        : _conversationIndexForSelection(current, id);
    if (index < 0) return null;
    final listed = current![index];
    final unread = DateTime.fromMillisecondsSinceEpoch(0);
    final identity = ChatStorageIdentity.parse(id);
    final db = _readDatabase(listed, identity);
    _OwnReadState? own;
    if (db != null) {
      final key = (db, identity.rawId);
      own = _ownReadStates[key] = _OwnReadState(
        id,
        unread,
        before: _ownReadStates[key],
      )..storedAt = db.chatsDao.readStatesStored;
    }
    _replaceState(
      <Conversation>[...current]..[index] = listed.copyWith(lastReadAt: unread),
    );
    return own;
  }

  /// A Mark as Unread the server refused, as [showConversationUnread]
  /// returned it: the read the database has back shows again, unless the
  /// chat was read or marked again since.
  void forgetConversationUnread(Object? shown) {
    if (shown is! _OwnReadState) return;
    // A read made since may hold it to fall back on ([_OwnReadState.before]).
    shown.failed = true;
    for (final MapEntry(:key, :value) in [..._ownReadStates.entries]) {
      if (!identical(value, shown)) continue;
      // The read it replaced is what the database has back.
      final standing = shown.standing;
      if (standing == null) {
        _ownReadStates.remove(key);
      } else {
        _ownReadStates[key] = standing;
      }
    }
  }

  /// Applies a server-confirmed conversation summary mutation.
  void updateConversationFromRemote(
    String id,
    Conversation Function(Conversation conversation) transform,
  ) {
    updateConversation(id, transform);
  }

  /// Task events have their own persistence signal: the server does not bump
  /// the chat body timestamp when changing its checklist.
  void applyServerTasks(String serverId, List<Map<String, dynamic>> tasks) {
    final identity = ChatStorageIdentity.parse(serverId);
    if (identity.rawId.isEmpty ||
        identity.storage == ChatStorageKind.directLocal ||
        identity.storage == ChatStorageKind.libreChat) {
      return;
    }
    final scopedId = ChatStorageIdentity(
      rawId: identity.rawId,
      storage: ChatStorageKind.openWebUi,
    ).scopedId;
    final active = ref.read(activeConversationProvider);
    if (active != null && conversationMatchesScopedId(active, scopedId)) {
      ref
          .read(activeConversationProvider.notifier)
          .set(
            active.copyWith(
              metadata: {...active.metadata, 'openwebui_tasks': tasks},
            ),
          );
    }
    final db = ref.read(appDatabaseProvider);
    if (db == null || isTemporaryChat(identity.rawId)) return;
    final locks = ref.read(chatLocksProvider);
    unawaited(
      locks
          .runExclusive(
            identity.rawId,
            () => db.chatsDao.updateServerTasks(identity.rawId, tasks),
          )
          .catchError((Object error, StackTrace stackTrace) {
            DebugLogger.error(
              'task-checklist-write-failed',
              scope: 'conversations',
              error: error,
              stackTrace: stackTrace,
            );
          }),
    );
  }

  /// Applies Open WebUI's `chat:title` event without changing `updatedAt`.
  ///
  /// Title generation updates the server row and blob but does not advance the
  /// server watermark. Persist the event directly so a title cannot remain
  /// stale merely because the row is outside the loaded page.
  ///
  /// Stored once the chat is free, so it carries the moment it arrived: a
  /// title this device wrote since (a rename that waited for the chat) is
  /// neither replaced nor hidden.
  void applyServerGeneratedTitle(String serverId, String title) {
    final normalizedTitle = title.trim();
    final identity = ChatStorageIdentity.parse(serverId);
    final rawId = identity.rawId;
    if (rawId.isEmpty ||
        normalizedTitle.isEmpty ||
        identity.storage == ChatStorageKind.directLocal ||
        identity.storage == ChatStorageKind.libreChat ||
        isTemporaryChat(rawId)) {
      return;
    }

    final db = ref.read(appDatabaseProvider);
    if (db == null) {
      _applyGeneratedTitleToLoadedState(rawId, normalizedTitle);
      return;
    }
    final locks = ref.read(chatLocksProvider);
    final since = db.chatsDao.localTitleClock;
    unawaited(
      locks
          .runExclusive(
            rawId,
            () async => db.chatsDao.titleWrittenSince(rawId, since)
                ? null
                : db.chatsDao.updateServerGeneratedTitle(
                    rawId,
                    normalizedTitle,
                  ),
          )
          .then<void>((persistedTitle) {
            if (persistedTitle != null) {
              _applyGeneratedTitleToLoadedState(rawId, persistedTitle);
            }
          })
          .catchError((Object error, StackTrace stackTrace) {
            DebugLogger.error(
              'generated-title-write-failed',
              scope: 'conversations',
              error: error,
              stackTrace: stackTrace,
              data: {'id': rawId},
            );
          }),
    );
  }

  /// Applies a title LibreChat generated for its conversation [rawId]: a
  /// server-origin write to the LibreChat database (no outbox, nothing to
  /// push back), and to the loaded list and open chat.
  void applyLibreChatGeneratedTitle(String rawId, String title) {
    final normalizedTitle = title.trim();
    if (rawId.isEmpty || normalizedTitle.isEmpty) return;
    final location = ref.read(chatDatabaseRepositoryProvider).libreChatLocation;
    if (location == null) {
      _applyGeneratedTitleToLoadedState(
        rawId,
        normalizedTitle,
        storage: ChatStorageKind.libreChat,
      );
      return;
    }
    final locks = ref.read(libreChatChatLocksProvider);
    unawaited(
      locks
          .runExclusive(
            rawId,
            () => location.database.chatsDao.updateServerGeneratedTitle(
              rawId,
              normalizedTitle,
            ),
          )
          .then<void>((persistedTitle) {
            // Written for the account it came from. Another account in use
            // by now lists its own chats, one of which can share the id.
            if (!ref.mounted ||
                !identical(
                  ref
                      .read(chatDatabaseRepositoryProvider)
                      .libreChatLocation
                      ?.database,
                  location.database,
                )) {
              return;
            }
            _applyGeneratedTitleToLoadedState(
              rawId,
              persistedTitle ?? normalizedTitle,
              storage: ChatStorageKind.libreChat,
            );
          })
          .catchError((Object error, StackTrace stackTrace) {
            DebugLogger.error(
              'librechat-generated-title-write-failed',
              scope: 'conversations',
              error: error,
              stackTrace: stackTrace,
              data: {'id': rawId},
            );
          }),
    );
  }

  /// Shows [title] for Open WebUI chat [rawId] in the loaded list and the
  /// open chat, without storing it: for a writer that has stored it already,
  /// in the chat's lock.
  void showTitle(String rawId, String title) =>
      _applyGeneratedTitleToLoadedState(rawId, title);

  void _applyGeneratedTitleToLoadedState(
    String rawId,
    String title, {
    ChatStorageKind storage = ChatStorageKind.openWebUi,
  }) {
    final scopedId = ChatStorageIdentity(
      rawId: rawId,
      storage: storage,
    ).scopedId;
    final current = state.asData?.value;
    final index = current == null
        ? -1
        : _conversationIndexForSelection(current, scopedId);
    if (current != null && index >= 0 && current[index].title != title) {
      final updated = <Conversation>[...current];
      updated[index] = current[index].copyWith(title: title);
      state = AsyncData<List<Conversation>>(
        List<Conversation>.unmodifiable(updated),
      );
    }

    final active = ref.read(activeConversationProvider);
    if (active != null && conversationMatchesScopedId(active, scopedId)) {
      ref
          .read(activeConversationProvider.notifier)
          .set(active.copyWith(title: title));
    }
  }

  /// Rows are id-keyed in the database; the summary "trust" machinery is
  /// obsolete. Kept as a frozen no-op for callers.
  void trustConversation(String id) {}

  void _replaceState(List<Conversation> conversations) {
    state = AsyncData<List<Conversation>>(_sortByUpdatedAt(conversations));
  }

  void _writeEnvelopeStub(Conversation conversation) {
    // A LibreChat chat's rows are written by its own sync and mutations, in
    // its account's database; never here, and never to Open WebUI's.
    if (isLibreChatConversation(conversation)) return;
    final directLocal = isDirectLocalConversation(conversation);
    final db = directLocal
        ? ref.read(directLocalDatabaseProvider)
        : ref.read(appDatabaseProvider);
    if (db == null || isTemporaryChat(conversation.id)) return;
    final lastReadAt = conversation.lastReadAt;
    // ChatLocks discipline: every write touching one chat's rows serializes
    // through the per-chat mutex so a stale optimistic stub can never be
    // ordered after (and overwrite) a concurrent locked pull merge.
    final locks = ref.read(chatLocksProvider);
    // An account-wide delete that ends before this runs may have removed the
    // chat; a stub written from this older copy would bring it back.
    final queuedGeneration = locks.generation;
    final folderConversationRefresh = ref.read(
      _folderConversationRefreshTickProvider.notifier,
    );
    unawaited(
      locks
          .runExclusive(conversation.id, () async {
            if (directLocal) {
              return db.chatsDao.updateLocalOnlyEnvelope(
                conversation.id,
                title: Value(conversation.title),
                folderId: Value(conversation.folderId),
                pinned: Value(conversation.pinned),
                archived: Value(conversation.archived),
                updatedAt: Value(_epochSecondsOf(conversation.updatedAt)),
              );
            }
            if (locks.generation != queuedGeneration &&
                await db.chatsDao.getChat(conversation.id) == null) {
              return;
            }
            return db.chatsDao.upsertEnvelopeStub(
              id: conversation.id,
              title: conversation.title,
              createdAt: _epochSecondsOf(conversation.createdAt),
              updatedAt: _epochSecondsOf(conversation.updatedAt),
              pinned: conversation.pinned,
              archived: conversation.archived,
              folderId: Value(conversation.folderId),
              lastReadAt: lastReadAt == null
                  ? null
                  : _epochSecondsOf(lastReadAt),
              keepTitleWrittenHere: true,
            );
          })
          .then((_) => folderConversationRefresh.bumpIfMounted())
          .catchError((Object error, StackTrace stackTrace) {
            DebugLogger.error(
              'envelope-stub-failed',
              scope: 'conversations',
              error: error,
              stackTrace: stackTrace,
              data: {'id': conversation.id},
            );
          }),
    );
  }

  void _writeEnvelopeUpdate(Conversation conversation) {
    if (isLibreChatConversation(conversation)) return;
    final directLocal = isDirectLocalConversation(conversation);
    final db = directLocal
        ? ref.read(directLocalDatabaseProvider)
        : ref.read(appDatabaseProvider);
    if (db == null || isTemporaryChat(conversation.id)) return;
    final locks = ref.read(chatLocksProvider);
    final folderConversationRefresh = ref.read(
      _folderConversationRefreshTickProvider.notifier,
    );
    unawaited(
      locks
          .runExclusive(conversation.id, () {
            return directLocal
                ? db.chatsDao.updateLocalOnlyEnvelope(
                    conversation.id,
                    title: Value(conversation.title),
                    folderId: Value(conversation.folderId),
                    pinned: Value(conversation.pinned),
                    archived: Value(conversation.archived),
                    updatedAt: Value(_epochSecondsOf(conversation.updatedAt)),
                  )
                : db.chatsDao.updateEnvelope(
                    conversation.id,
                    title: Value(conversation.title),
                    folderId: Value(conversation.folderId),
                    pinned: Value(conversation.pinned),
                    archived: Value(conversation.archived),
                    updatedAt: Value(_epochSecondsOf(conversation.updatedAt)),
                    keepTitleWrittenHere: true,
                  );
          })
          .then((_) => folderConversationRefresh.bumpIfMounted())
          .catchError((Object error, StackTrace stackTrace) {
            DebugLogger.error(
              'envelope-update-failed',
              scope: 'conversations',
              error: error,
              stackTrace: stackTrace,
              data: {'id': conversation.id},
            );
          }),
    );
  }

  List<Conversation> _sortByUpdatedAt(List<Conversation> conversations) {
    final sorted = [...conversations];
    sorted.sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    return List<Conversation>.unmodifiable(sorted);
  }

  List<Conversation> _demoConversations() => [
    Conversation(
      id: 'demo-conv-1',
      title: 'Welcome to Conduit (Demo)',
      createdAt: DateTime.now().subtract(const Duration(minutes: 15)),
      updatedAt: DateTime.now().subtract(const Duration(minutes: 10)),
      messages: [
        ChatMessage(
          id: 'demo-msg-1',
          role: 'assistant',
          content: '**Welcome to Conduit Demo Mode**\n\nThis is a demo for app review - responses are pre-written, not from real AI.\n\nTry these features:\n• Send messages\n• Attach images\n• Use voice input\n• Switch models (tap header)\n• Create new chats (menu)\n\nAll features work offline. No server needed.',
          timestamp: DateTime.now().subtract(const Duration(minutes: 10)),
          model: 'Gemma 2 Mini (Demo)',
          isStreaming: false,
        ),
      ],
    ),
  ];
}

/// A read state this device has shown for a chat, until the list shows it
/// from the database.
final class _OwnReadState {
  _OwnReadState(this.id, this.shown, {this.before});

  /// The chat, as the list selects it.
  final String id;

  /// The read shown, or the epoch for a Mark as Unread.
  final DateTime shown;

  /// [ChatsDao.readStatesStored] once [shown] is stored; null while its
  /// write runs.
  int? storedAt;

  /// The record this one replaced, kept until this one can no longer fail:
  /// a read's until it is stored, a Mark as Unread's for as long as it lasts.
  _OwnReadState? before;

  /// Whether this one's write failed.
  bool failed = false;

  /// The latest of the records this one replaced whose write has not failed.
  _OwnReadState? get standing {
    var record = before;
    while (record != null && record.failed) {
      record = record.before;
    }
    return record;
  }
}

/// A chat's reads still being written, and the read last stored.
final class _ReadWrites {
  /// The newest read known stored: the one listed before these writes, or
  /// one a write stored since.
  DateTime? stored;

  /// Whether [stored] holds what the list showed.
  bool seeded = false;

  /// Reads being written, with their writes, oldest first.
  final List<(DateTime, Future<void>)> pending = <(DateTime, Future<void>)>[];

  Future<void>? get newest => pending.lastOrNull?.$2;

  /// What a read whose write failed goes back to: the newest still being
  /// written, which goes back in turn if it fails, or else the one stored.
  DateTime? get goingBackTo =>
      pending.fold(stored, (newest, read) => _latestDateTime(newest, read.$1));
}

final _folderConversationRefreshTickProvider =
    NotifierProvider<_FolderConversationRefreshTick, int>(
      _FolderConversationRefreshTick.new,
    );

class _FolderConversationRefreshTick extends Notifier<int> {
  @override
  int build() => 0;

  void bump() => state++;

  void bumpIfMounted() {
    if (!ref.mounted) return;
    bump();
  }
}

/// Loads folder conversation summaries from the local database
/// (CDT-RFC-001 Phase 1: per-folder server fetches are gone; pull sync keeps
/// the rows fresh and `_folderConversationRefreshTickProvider` invalidates
/// after pulls and mutations).
final folderConversationSummariesProvider =
    FutureProvider.family<List<Conversation>, String>((ref, folderId) async {
      ref.watch(_folderConversationRefreshTickProvider);

      if (!ref.watch(isAuthenticatedProvider2) ||
          ref.watch(reviewerModeProvider)) {
        return const <Conversation>[];
      }

      // Other users' chats never enter the local sync store (they are absent
      // from `/api/v1/chats/` and must not be pushed or reconciled), so they
      // are listed from the folder's shared-chats route:
      //  * a folder shared TO this user is served entirely from the network;
      //  * an owned folder unions its local rows with chats that users holding
      //    a write grant created inside it (local wins on id).
      final folder = ref
          .watch(foldersProvider)
          .asData
          ?.value
          .where((folder) => folder.id == folderId)
          .firstOrNull;
      final api = ref.watch(apiServiceProvider);
      final isShared = folder?.shared ?? false;
      List<Conversation> remote = const <Conversation>[];
      if (api != null && folder != null) {
        try {
          final raw = await api.getSharedFolderChats(folderId);
          remote = [
            for (final item in raw)
              Conversation.fromJson(parseConversationSummary(item)),
          ];
        } catch (error, stackTrace) {
          // An owned folder still renders its local rows; a shared one has
          // nothing else to show.
          DebugLogger.error(
            'shared-chats-failed',
            scope: 'folders',
            error: error,
            stackTrace: stackTrace,
            data: {'folderId': folderId, 'shared': isShared},
          );
          if (isShared) rethrow;
        }
      }
      if (isShared) return remote;

      final db = ref.watch(appDatabaseProvider);
      if (db == null) {
        return remote;
      }

      final entries = await db.chatsDao.getChatsInFolder(folderId);
      final local = entries.map(conversationFromListEntry).toList();
      if (remote.isEmpty) return local;
      final localIds = {for (final c in local) c.id};
      return [
        ...local,
        for (final c in remote)
          if (!localIds.contains(c.id)) c,
      ];
    });

/// True when [conversation] belongs to another user (reached through a shared
/// folder). Such chats are viewable but every write is rejected server-side.
/// Fails closed: a known owner with the signed-in user not yet resolved reads
/// as read-only (the auth manager never publishes `authenticated` without a
/// user, so this only bites during hydration).
///
/// Also true for a chat Open WebUI keeps out of its lists (a sub-agent's,
/// [Conversation.internal]): it is read, never stored, and nothing here
/// changes it, though the server would take the write (a host refuses each
/// change by [isServerWrittenChat]).
bool isReadOnlySharedConversation(
  Conversation? conversation,
  String? currentUserId,
) =>
    conversation?.internal == true ||
    isReadOnlySharedOwner(conversation?.userId, currentUserId);

/// The chats Open WebUI keeps out of its lists (a sub-agent's) that this
/// core has opened, by id: never stored, so known only from their open.
final serverWrittenChatIdsProvider =
    NotifierProvider<ServerWrittenChatIds, Set<String>>(
      ServerWrittenChatIds.new,
    );

final class ServerWrittenChatIds extends Notifier<Set<String>> {
  @override
  Set<String> build() => const <String>{};

  void add(String id) {
    if (!state.contains(id)) state = <String>{...state, id};
  }
}

/// Whether [chatId] is a chat Open WebUI keeps out of its lists that this
/// core opened ([serverWrittenChatIdsProvider]).
bool isServerWrittenChat(dynamic ref, String chatId) {
  final ids = ref.read(serverWrittenChatIdsProvider) as Set<String>;
  return ids.contains(chatId) ||
      ids.contains(ChatStorageIdentity.parse(chatId).rawId);
}

/// [isReadOnlySharedConversation] for a chat's owner id, so a raw response's
/// `user_id` can be checked before it is parsed.
bool isReadOnlySharedOwner(String? owner, String? currentUserId) =>
    owner != null && owner != currentUserId;

/// Whether the server makes every new chat temporary for this account.
///
/// Open WebUI 0.12 refuses to create chats for a non-admin whose
/// `chat.temporary` and `chat.temporary_enforced` permissions are both on, and
/// its web client then keeps temporary chat on with no toggle. Chats that
/// already exist go on as before.
final temporaryChatEnforcedProvider = Provider<bool>((ref) {
  if (ref.watch(apiServiceProvider) == null) return false;
  final user = ref.watch(currentUserProvider2);
  if (user == null || user.role == 'admin') return false;
  final chat = ref.watch(userPermissionsProvider).value?['chat'];
  return chat is Map &&
      chat['temporary'] != false &&
      chat['temporary_enforced'] == true;
});

/// Whether the current chat session is temporary (not persisted to server).
///
/// When true, conversations use `local:{socketId}` IDs and skip all
/// server persistence. Resets on app restart unless the user has
/// `temporaryChatByDefault` enabled in settings, or the server enforces
/// temporary chats ([temporaryChatEnforcedProvider]).
@riverpod
class TemporaryChatEnabled extends _$TemporaryChatEnabled {
  @override
  bool build() {
    // The account's permissions arrive after sign-in. Once they enforce
    // temporary chats, a chat not yet saved becomes temporary too, since the
    // server would refuse to create it.
    ref.listen(temporaryChatEnforcedProvider, (_, enforced) {
      final active = ref.read(activeConversationProvider);
      if (enforced && (active == null || isTemporaryChat(active.id))) {
        state = true;
      }
    });
    return _newChatValue;
  }

  // Use ref.read (not watch) so settings changes don't reset
  // the ephemeral toggle state mid-conversation.
  bool get _newChatValue =>
      ref.read(temporaryChatEnforcedProvider) ||
      ref.read(appSettingsProvider).temporaryChatByDefault;

  void set(bool value) => state = value;

  /// Sets the state a new chat starts in: temporary when the user's setting
  /// asks for it or the server enforces it.
  void startNewChat() => state = _newChatValue;
}

/// Returns true if the given conversation ID represents a temporary chat.
bool isTemporaryChat(String? id) => id != null && id.startsWith('local:');

/// Marks [conversationId] read up to [readAt] (or now). Completes once the
/// read is stored on this device: true, or false when it could not be
/// (logged). Never throws, so a caller may leave it unawaited.
///
/// [explicit] is the user's own Mark as Read: it also ends a hold on the
/// chat for the server's text not stored here yet, which the reads the app
/// makes itself (opening or leaving a chat, [ShownChats]) leave in place.
Future<bool> markConversationRead(
  dynamic ref,
  String? conversationId, {
  DateTime? readAt,
  bool explicit = false,
}) async {
  final scopedId = conversationId?.trim();
  if (scopedId == null || scopedId.isEmpty) {
    return true;
  }
  final identity = ChatStorageIdentity.parse(scopedId);
  final id = identity.rawId;
  if (isTemporaryChat(id)) {
    return true;
  }

  final timestamp = readAt ?? DateTime.now();
  Conversation? targetConversation;
  var resolvedSelectionId = scopedId;
  Future<void>? stored;
  Object? failure;
  StackTrace? failureStack;
  try {
    final conversations = (ref.read(
      conversationsProvider,
    ) as AsyncValue<List<Conversation>>).asData?.value;
    if (conversations != null) {
      final index = _conversationIndexForSelection(conversations, scopedId);
      if (index >= 0) {
        targetConversation = conversations[index];
        resolvedSelectionId = conversationScopedId(targetConversation);
      }
    }
    stored =
        ref
                .read(conversationsProvider.notifier)
                .markConversationRead(
                  resolvedSelectionId,
                  timestamp,
                  explicit: explicit,
                )
            as Future<void>;
  } catch (error, stackTrace) {
    failure = error;
    failureStack = stackTrace;
  }

  try {
    final active = ref.read(activeConversationProvider) as Conversation?;
    if (active != null &&
        (targetConversation != null
            ? isSameStoredConversation(active, targetConversation)
            : conversationMatchesScopedId(active, resolvedSelectionId))) {
      targetConversation ??= active;
      final current = active.lastReadAt;
      if (current == null || timestamp.isAfter(current)) {
        ref
            .read(activeConversationProvider.notifier)
            .set(active.copyWith(lastReadAt: timestamp));
      }
    }
  } catch (_) {}

  final onServer =
      !isDirectLocalConversation(targetConversation) &&
      !isLibreChatConversation(targetConversation) &&
      identity.storage != ChatStorageKind.directLocal &&
      identity.storage != ChatStorageKind.libreChat &&
      !(identity.storage == null && id.startsWith('direct-local:'));
  if (onServer) {
    try {
      ref.read(socketServiceProvider)?.emit('events:chat', {
        'chat_id': id,
        'data': {'type': 'last_read_at'},
      });
    } catch (_) {}
  }
  if (stored != null) {
    try {
      await stored;
    } catch (error, stackTrace) {
      failure = error;
      failureStack = stackTrace;
    }
  }
  if (failure == null) {
    if (explicit && onServer) {
      unawaited(_pullTextMarkedRead(ref, resolvedSelectionId, id));
    }
    return true;
  }
  DebugLogger.error(
    'read-mark-failed',
    scope: 'conversations',
    error: failure,
    stackTrace: failureStack,
    data: {'id': id},
  );
  return false;
}

/// After the user's own Mark as Read of [scopedId], a chat whose server text
/// that read covers isn't stored here yet is pulled at once: the text shows,
/// and a later save made here goes over it.
Future<void> _pullTextMarkedRead(
  dynamic ref,
  String scopedId,
  String rawId,
) async {
  try {
    final conversations =
        ref.read(conversationsProvider.notifier) as Conversations;
    final db = conversations._readDatabaseOf(scopedId);
    if (db == null) return;
    if ((await db.chatsDao.getChat(rawId))?.heldTextAt == null) return;
    // The engine pulls into the signed-in account's database only.
    if (!identical(ref.read(appDatabaseProvider), db)) return;
    await ref.read(syncEngineProvider.notifier).pullChatNow(rawId);
  } catch (error) {
    DebugLogger.warning(
      'marked-read-pull-failed',
      scope: 'conversations',
      data: {'id': rawId, 'error': '$error'},
    );
  }
}
