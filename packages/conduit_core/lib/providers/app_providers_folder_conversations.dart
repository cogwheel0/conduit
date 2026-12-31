part of 'app_providers.dart';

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

/// One stream for all folders. As a value, so that a folder nobody listens to
/// still hears it: Riverpod pauses a stream provider then.
final _chatsBeingMovedChangesProvider = Provider(
  (ref) => ref.watch(appDatabaseProvider)?.outboxDao.chatsBeingMovedChanges(),
);

/// What is asked of a folder's chats: whether the account has it, and whether
/// it is shared to it. Its name and icon change nothing of them.
final _folderSharedProvider = Provider.family<bool?, String>(
  (ref, folderId) => ref.watch(
    foldersProvider.select(
      (folders) => folders.value
          ?.where((folder) => folder.id == folderId)
          .firstOrNull
          ?.shared,
    ),
  ),
);

/// The chats that the server lists in a folder: other users', and in one shared
/// to this account its own too. Asked again with each [refreshConversationsCache].
final _folderChatsThereProvider =
    AsyncNotifierProvider.family<_FolderChatsThere, List<Conversation>, String>(
      _FolderChatsThere.new,
    );

class _FolderChatsThere extends AsyncNotifier<List<Conversation>>
    with HeldForAccount<List<Conversation>> {
  _FolderChatsThere(this.folderId);

  final String folderId;

  /// The server's last answer to [_account].
  List<Conversation>? _last;
  ListAccount? _account;

  @override
  Future<List<Conversation>> build() async {
    startForAccount();
    final ref = this.ref;
    final account = ref.watch(listAccountProvider);
    if (!identical(account, _account)) {
      _account = account;
      _last = null;
    }
    ref.watch(_folderConversationRefreshTickProvider);
    final shared = ref.watch(_folderSharedProvider(folderId));
    final api = ref.watch(apiServiceProvider);
    if (api == null || shared == null) return const <Conversation>[];
    try {
      final chats = [
        for (final item in await api.getSharedFolderChats(folderId))
          Conversation.fromJson(parseConversationSummary(item)),
      ];
      if (ref.mounted) _last = chats;
      return chats;
    } catch (error, stackTrace) {
      DebugLogger.error(
        'shared-chats-failed',
        scope: 'folders',
        error: error,
        stackTrace: stackTrace,
        data: {'folderId': folderId, 'shared': shared},
      );
      if (shared || !ref.mounted) rethrow;
      // An owned folder still renders its local rows.
      return _last ?? const <Conversation>[];
    }
  }
}

/// Loads folder conversation summaries from the local database
/// (CDT-RFC-001 Phase 1: per-folder server fetches are gone; pull sync keeps
/// the rows fresh and `_folderConversationRefreshTickProvider` invalidates
/// after pulls and mutations).
///
/// This device's rows are those of now. The server's last answer stays beside
/// them while it is asked again, which can take seconds
/// ([readFolderConversationsAgain] waits for it).
final folderConversationSummariesProvider =
    AsyncNotifierProvider.family<
      FolderConversationSummaries,
      List<Conversation>,
      String
    >(FolderConversationSummaries.new);

class FolderConversationSummaries extends AsyncNotifier<List<Conversation>>
    with HeldForAccount<List<Conversation>> {
  FolderConversationSummaries(this.folderId);

  final String folderId;

  /// The answer of the server's that is shown, to [_account].
  List<Conversation>? _answer;
  ListAccount? _account;

  /// The chats this device had in the folder as that came, whose place there
  /// was the server's to say.
  Set<String> _settled = const {};

  /// Those it had there at any time since.
  Set<String> _seen = const {};

  @override
  Future<List<Conversation>> build() async {
    startForAccount();
    final ref = this.ref;
    final account = ref.watch(listAccountProvider);
    if (!identical(account, _account)) {
      _account = account;
      _answer = null;
    }
    ref.watch(_folderConversationRefreshTickProvider);

    if (!ref.watch(isAuthenticatedProvider2) ||
        ref.watch(reviewerModeProvider)) {
      return const <Conversation>[];
    }

    // Other users' chats never enter the local sync store (they are absent
    // from `/api/v1/chats/` and must not be pushed or reconciled), so they
    // are listed from the folder's shared-chats route, beside this user's own
    // local rows (local wins on id). A folder shared TO this user is not
    // shown without that route's answer: it would look complete.
    final shared = ref.watch(_folderSharedProvider(folderId));
    final api = ref.watch(apiServiceProvider);
    final isShared = shared ?? false;
    final db = ref.watch(appDatabaseProvider);
    final me = ref.watch(currentUserProvider2.select((user) => user?.id));
    // While a chat's move waits, its folder is the one here, whatever the
    // server lists. Once one ends, either way, the folder is read again.
    final outbox = api != null && shared != null ? db?.outboxDao : null;
    final asked = outbox?.chatsBeingMoved();
    final changes = outbox == null
        ? null
        : ref.watch(_chatsBeingMovedChangesProvider);
    final server = _folderChatsThereProvider(folderId);
    final moves = changes?.listen((now) async {
      final same = const MapEquality<String, String?>().equals(
        now,
        await asked,
      );
      if (same || !ref.mounted) return;
      ref.invalidate(server);
      ref.invalidateSelf();
    });
    ref.onDispose(() => moves?.cancel());
    // Not watched: the answer this waits for would begin it anew, and a read
    // that nobody listens to would never end.
    List<Conversation>? taken = ref.read(server).value;
    var waits = taken == null;
    ref.listen(server, (_, now) {
      if (waits || now.isLoading || identical(now.value, taken)) return;
      ref.invalidateSelf();
    });
    final List<Conversation> remote;
    try {
      remote = taken ?? await ref.read(server.future);
      taken = remote;
    } finally {
      waits = false;
    }
    if (isShared && api == null) return remote;

    final moving = await asked ?? const <String, String?>{};
    if (db == null) return remote;

    final entries = await db.chatsDao.getChatsInFolder(folderId);
    final here = {for (final entry in entries) entry.id};
    final isNew = !identical(remote, _answer);
    final settled = isNew
        ? {
            for (final id in here)
              if (!isTemporaryChat(id) && !moving.containsKey(id)) id,
          }
        : _settled;
    final seen = isNew ? const <String>{} : _seen;
    if (ref.mounted) {
      _answer = remote;
      _settled = settled;
      _seen = {...seen, ...here};
    }
    final local = [
      // The server lists this user's own chats there too. Only one it does not
      // have yet, or not there, is missing: one made or moved here, also since
      // its answer.
      for (final entry in entries)
        // Nor does the server list an archived one in its folder.
        if (!entry.archived &&
            (!isShared ||
                !settled.contains(entry.id) ||
                moving.containsKey(entry.id)))
          withChatStorageProvenance(
            conversationFromListEntry(entry),
            ChatStorageKind.openWebUi,
          ),
    ];
    if (remote.isEmpty) return local;
    final localIds = {
      for (final c in local) c.id,
      for (final entry in entries)
        if (entry.archived) entry.id,
    };
    // One of this user's that was here since the answer, and no longer is, was
    // deleted or moved away. One that never was is still to be synced.
    bool isGone(Conversation chat) =>
        chat.userId != null &&
        chat.userId == me &&
        seen.contains(chat.id) &&
        !here.contains(chat.id);
    return [
      ...local,
      for (final c in remote)
        if (!localIds.contains(c.id) &&
            !moving.containsKey(c.id) &&
            !isGone(c))
          c,
    ];
  }
}

/// Folder [folderId]'s chats as they are now, the server asked anew. Where it
/// doesn't answer for a shared one, this fails.
Future<List<Conversation>> readFolderConversationsAgain(
  ProviderContainer container,
  String folderId,
) async {
  container.invalidate(_folderChatsThereProvider(folderId));
  await readSettled(container, _folderChatsThereProvider(folderId).future);
  container.invalidate(folderConversationSummariesProvider(folderId));
  return readSettled(
    container,
    folderConversationSummariesProvider(folderId).future,
  );
}
