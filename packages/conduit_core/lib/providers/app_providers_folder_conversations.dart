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
    FutureProvider.family<List<Conversation>, String>((ref, folderId) async {
      ref.watch(_folderConversationRefreshTickProvider);
      final shared = ref.watch(_folderSharedProvider(folderId));
      final api = ref.watch(apiServiceProvider);
      if (api == null || shared == null) return const <Conversation>[];
      try {
        return [
          for (final item in await api.getSharedFolderChats(folderId))
            Conversation.fromJson(parseConversationSummary(item)),
        ];
      } catch (error, stackTrace) {
        // An owned folder still renders its local rows.
        DebugLogger.error(
          'shared-chats-failed',
          scope: 'folders',
          error: error,
          stackTrace: stackTrace,
          data: {'folderId': folderId, 'shared': shared},
        );
        if (shared) rethrow;
        return const <Conversation>[];
      }
    });

/// Loads folder conversation summaries from the local database
/// (CDT-RFC-001 Phase 1: per-folder server fetches are gone; pull sync keeps
/// the rows fresh and `_folderConversationRefreshTickProvider` invalidates
/// after pulls and mutations).
///
/// This device's rows are those of now. The server's last answer stays beside
/// them while it is asked again, which can take seconds
/// ([readFolderConversationsAgain] waits for it).
final folderConversationSummariesProvider =
    FutureProvider.family<List<Conversation>, String>((ref, folderId) async {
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
      final moves = changes?.listen((now) async {
        final same = const MapEquality<String, String?>()
            .equals(now, await asked);
        if (same || !ref.mounted) return;
        ref.invalidate(_folderChatsThereProvider(folderId));
        ref.invalidateSelf();
      });
      ref.onDispose(() => moves?.cancel());
      // Not watched: the answer this waits for would begin it anew, and a read
      // that nobody listens to would never end.
      final server = _folderChatsThereProvider(folderId);
      final there = ref.read(server);
      List<Conversation>? taken = there.value;
      ref.listen(server, (_, now) {
        if (taken == null || now.isLoading || identical(now.value, taken)) {
          return;
        }
        ref.invalidateSelf();
      });
      final List<Conversation> remote =
          taken ?? await ref.read(server.future);
      taken = remote;
      if (isShared && api == null) return remote;

      final moving = await asked ?? const <String, String?>{};
      if (db == null) {
        return remote;
      }

      final entries = await db.chatsDao.getChatsInFolder(folderId);
      final local = [
        // The server lists this user's own chats there too. Only one it does
        // not have yet, or not there, is missing.
        for (final entry in entries)
          // Nor does the server list an archived one in its folder.
          if (!entry.archived &&
              (!isShared ||
                  isTemporaryChat(entry.id) ||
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
      final here = {for (final entry in entries) entry.id};
      // An older answer still lists a chat of this user's deleted since.
      bool isGone(Conversation chat) =>
          (there.isLoading || there.hasError) &&
          chat.userId != null &&
          chat.userId == me &&
          !here.contains(chat.id);
      return [
        ...local,
        for (final c in remote)
          if (!localIds.contains(c.id) &&
              !moving.containsKey(c.id) &&
              !isGone(c))
            c,
      ];
    });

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
