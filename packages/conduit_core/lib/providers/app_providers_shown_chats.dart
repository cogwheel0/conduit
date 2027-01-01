part of 'app_providers.dart';

/// The chats on screen, each by the view showing it: a window's chat pane, a
/// panel, a phone's chat page.
///
/// A chat on screen is being read. When its stored copy changes while it
/// shows (Open WebUI's own save of a finished answer, brought by a pull;
/// another device's message), it is read up to that copy, here and on the
/// server, once per change however many views show it. One held unread for
/// the server's text is read once a pull stores that text, not before. Each
/// shown chat's own stored row is watched, so one the chat list does not
/// hold (archived, or past its loaded page) is read too. A chat marked unread stays so until it
/// is read again, as opening it does. Nothing is read in another account's
/// database, and an account switch forgets the views of the account left,
/// while an on-device chat on screen stays shown and read. An account whose
/// session ends and is signed in again, as a refused renewal ends one, keeps
/// its views.
final shownChatsProvider = NotifierProvider<ShownChats, Map<String, String>>(
  ShownChats.new,
);

/// The Hermes session each view shows on screen, by view, as [ShownChats]
/// is told. A session's chat has a `local:` id with nothing stored here to
/// read, so [ShownChats] leaves it out; what a session shown on screen
/// clears (its notifications) follows this instead.
final shownHermesSessionsProvider =
    NotifierProvider<ShownOnScreen, Map<String, String>>(ShownOnScreen.new);

/// The temporary chat each view shows on screen, by view, as [ShownChats] is
/// told. A temporary chat (a `local:` id, not a Hermes session's) has nothing
/// stored to read, so [ShownChats] leaves it out; whether it is on screen,
/// for its alerts, follows this.
final shownTemporaryChatsProvider =
    NotifierProvider<ShownOnScreen, Map<String, String>>(ShownOnScreen.new);

/// The Open WebUI channel each view shows on screen, by view: the channel
/// page's, while it is visible with the app in front and nothing over it, or
/// the one a window has in front (`channels.focus`).
final shownChannelsProvider =
    NotifierProvider<ShownOnScreen, Map<String, String>>(ShownOnScreen.new);

/// What each view shows on screen now, by view: an id, or nothing.
class ShownOnScreen extends Notifier<Map<String, String>> {
  @override
  Map<String, String> build() => const <String, String>{};

  /// [view] shows [id] now, or nothing (null).
  void show(String view, String? id) {
    if (!ref.mounted || state[view] == id) return;
    state = id == null ? ({...state}..remove(view)) : {...state, view: id};
  }
}

/// A shown chat's stored row: the database its reads go to, and its id there.
typedef _StoredChat = (AppDatabase, String);

/// Where a shown chat is kept: its storage, the account that owned the Chats
/// tab when it was shown (none for an on-device chat), and the database it
/// was last read in.
typedef _Home = (ChatStorageKind, Object?, AppDatabase);

class ShownChats extends Notifier<Map<String, String>> {
  /// Where each view's chat is stored now, while its database is open.
  final Map<String, _StoredChat> _stored = <String, _StoredChat>{};

  /// Where each view's chat is kept, as it was when it was shown.
  final Map<String, _Home> _homes = <String, _Home>{};

  /// One watch of each shown chat's stored row, shared by every view that
  /// shows it.
  final Map<_StoredChat, _StoredRowWatch> _watches =
      <_StoredChat, _StoredRowWatch>{};

  @override
  Map<String, String> build() {
    // Open WebUI's and LibreChat's databases each come from their own
    // account, and the repository holds the one whose account owns the Chats
    // tab. A Ref's listener can stall while this notifier is only read, as
    // conduitd reads it: the database check before each read is what keeps
    // reads in their account.
    ref.listen<ChatDatabaseRepository>(
      chatDatabaseRepositoryProvider,
      (_, next) => _followDatabases(next),
    );
    ref.onDispose(() {
      _stored.clear();
      _homes.clear();
      _followStoredRows();
    });
    return const <String, String>{};
  }

  /// [view] shows chat [chatId] now, or no chat (null). A report that comes
  /// once the core is gone, as a page's last one can, changes nothing.
  void show(String view, String? chatId) {
    if (!ref.mounted) return;
    final id = chatId?.trim() ?? '';
    final rawId = ChatStorageIdentity.parse(id).rawId;
    final hermes = rawId.startsWith(kHermesSessionConversationIdPrefix);
    ref
        .read(shownHermesSessionsProvider.notifier)
        .show(
          view,
          hermes && rawId.length > kHermesSessionConversationIdPrefix.length
              ? rawId.substring(kHermesSessionConversationIdPrefix.length)
              : null,
        );
    ref
        .read(shownTemporaryChatsProvider.notifier)
        .show(view, !hermes && isTemporaryChat(rawId) ? rawId : null);
    final shows = id.isNotEmpty && !isChatIdOnlyHere(rawId);
    if (shows ? state[view] == id : !state.containsKey(view)) return;
    final db = shows
        ? ref.read(conversationsProvider.notifier)._readDatabaseOf(id)
        : null;
    if (db == null) {
      _stored.remove(view);
      _homes.remove(view);
    } else {
      _stored[view] = (db, rawId);
      _homes[view] = _homeOf(db);
    }
    state = shows ? {...state, view: id} : ({...state}..remove(view));
    _followStoredRows();
  }

  _Home _homeOf(AppDatabase db) {
    final repository = ref.read(chatDatabaseRepositoryProvider);
    if (identical(db, repository.directLocalLocation.database)) {
      return (ChatStorageKind.directLocal, null, db);
    }
    return (
      identical(db, repository.libreChatLocation?.database)
          ? ChatStorageKind.libreChat
          : ChatStorageKind.openWebUi,
      ref.read(personInChargeProvider),
      db,
    );
  }

  /// Follows a change of the databases [repository] holds. A view whose
  /// database closes, as a session's end closes it, keeps its chat and reads
  /// it again once that database, or another opened for the same account, is
  /// back. A view is forgotten once its account no longer owns the Chats tab,
  /// when its chat had no database to be read in (a report must show it
  /// anew), or when another database takes its own's place otherwise.
  void _followDatabases(ChatDatabaseRepository repository) {
    final account = ref.read(personInChargeProvider);
    final gone = <String>{};
    for (final MapEntry(key: view, value: id) in state.entries) {
      final home = _homes[view];
      if (home == null || (home.$2 != null && home.$2 != account)) {
        gone.add(view);
        continue;
      }
      final (storage, owner, readIn) = home;
      final db = switch (storage) {
        ChatStorageKind.directLocal => repository.directLocalLocation.database,
        ChatStorageKind.openWebUi => repository.openWebUiLocation?.database,
        ChatStorageKind.libreChat => repository.libreChatLocation?.database,
      };
      if (db == null) {
        _stored.remove(view);
        continue;
      }
      // Whatever the account in charge says at this moment, which can lag
      // behind its database: never from one open database to another, and
      // from a closed one only to one opened for the same account.
      if (!identical(db, readIn) &&
          (_stored.containsKey(view) || !_sameAccount(storage, readIn, db))) {
        gone.add(view);
        continue;
      }
      _homes[view] = (storage, owner, db);
      _stored[view] = (db, ChatStorageIdentity.parse(id).rawId);
    }
    _stored.removeWhere((view, _) => gone.contains(view));
    _homes.removeWhere((view, _) => gone.contains(view));
    _followStoredRows();
    if (gone.isNotEmpty) {
      state = {...state}..removeWhere((view, _) => gone.contains(view));
    }
  }

  /// Whether [a] and [b] were opened for the same account, as the manager of
  /// [storage]'s databases keeps it, once they are closed too.
  bool _sameAccount(ChatStorageKind storage, AppDatabase a, AppDatabase b) {
    final manager = switch (storage) {
      ChatStorageKind.openWebUi => ref.read(databaseManagerProvider),
      ChatStorageKind.libreChat => ref.read(libreChatDatabaseManagerProvider),
      ChatStorageKind.directLocal => null,
    };
    final account = manager?.serverIdForDatabase(a);
    return account != null && account == manager!.serverIdForDatabase(b);
  }

  /// Watches the stored row of each chat a view shows, and of no other.
  void _followStoredRows() {
    final shown = _stored.values.toSet();
    _watches.removeWhere((chat, watch) {
      if (shown.contains(chat)) return false;
      unawaited(watch.subscription.cancel());
      return true;
    });
    for (final chat in shown) {
      if (_watches.containsKey(chat)) continue;
      final (db, rawId) = chat;
      final watch = _StoredRowWatch();
      watch.subscription = db.chatsDao
          .watchChatMeta(rawId)
          .listen(
            (entry) => _seen(chat, watch, entry),
            onError: (Object error, StackTrace stackTrace) {
              DebugLogger.error(
                'shown-chat-watch-failed',
                scope: 'conversations/shown',
                error: error,
                stackTrace: stackTrace,
              );
            },
          );
      _watches[chat] = watch;
    }
  }

  void _seen(_StoredChat chat, _StoredRowWatch watch, ChatListEntry? entry) {
    if (entry == null || !identical(_watches[chat], watch)) return;
    if (!_unreadCopy(entry) || entry.heldTextUnstored) {
      // Read, marked unread, or held for text a pull has yet to store: no
      // read is pending. A later change at the same date (unseen text held
      // unread or stored, a refused mark's rollback) is read anew.
      watch.readCopy = null;
      return;
    }
    if (watch.readCopy == entry.updatedAt) return;
    watch.readCopy = entry.updatedAt;
    unawaited(
      outsideTransaction(() => _read(chat, watch, entry.updatedAt)),
    );
  }

  /// Reads [chat] up to its stored copy dated [copy] (epoch seconds), if it
  /// still needs it.
  Future<void> _read(_StoredChat chat, _StoredRowWatch watch, int copy) async {
    final (db, rawId) = chat;
    final ChatListEntry? stored;
    try {
      stored = await db.chatsDao.getChatMeta(rawId);
    } catch (error, stackTrace) {
      DebugLogger.error(
        'shown-chat-read-failed',
        scope: 'conversations/shown',
        error: error,
        stackTrace: stackTrace,
      );
      return;
    }
    if (!ref.mounted || !identical(_watches[chat], watch)) return;
    if (db.chatsDao.isMarkingUnread(rawId)) {
      // A refused mark puts the earlier read back without a new copy: read
      // the copy then. Checked first, since the mark may already be stored.
      watch.readCopy = null;
      return;
    }
    // As the chat is stored now: a mark of unread may have landed since
    // the copy was seen, and the read would raise it again.
    if (stored == null ||
        stored.updatedAt != copy ||
        !_unreadCopy(stored) ||
        stored.heldTextUnstored) {
      return;
    }
    final conversations = ref.read(conversationsProvider.notifier);
    final id = _stored.entries
        .where((shown) => shown.value == chat)
        .map((shown) => state[shown.key])
        .nonNulls
        .where((id) => identical(conversations._readDatabaseOf(id), db))
        .firstOrNull;
    if (id == null) return;
    final shownAt = DateTime.fromMillisecondsSinceEpoch(copy * 1000);
    final now = DateTime.now();
    // Up to the copy shown, whichever clock dated it.
    unawaited(
      markConversationRead(
        ref,
        id,
        readAt: now.isAfter(shownAt) ? now : shownAt,
      ),
    );
  }
}

/// Whether [entry]'s copy is newer than its read. Open WebUI's explicit
/// unread (`last_read_at = 0`) is no read to raise.
bool _unreadCopy(ChatListEntry entry) {
  final read = entry.lastReadAt;
  if (read == 0) return false;
  return read == null || entry.updatedAt > read;
}

final class _StoredRowWatch {
  late final StreamSubscription<ChatListEntry?> subscription;

  /// The copy (its date, epoch seconds) asked to be read and not yet shown
  /// read, so a read that could not be stored is not asked again until the
  /// copy changes. Cleared once the row shows it read or marked unread.
  int? readCopy;
}
