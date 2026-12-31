part of 'sync_engine.dart';

/// Why a pull is asked for as the app starts or comes back (`SyncTriggers`),
/// and by a desktop's list, which has no other trigger.
const _returns = {'start', 'account-certified', 'foreground', 'chats.list'};

extension _Reconcile on SyncEngine {
  /// Engine-internal: the §7.5 deletion reconcile, sharing the engine's
  /// db/client/chatLocks/clock. Its own 24h throttle gates the [background]
  /// reason; [reconcileNow] drives [ReconcileReason.manualRefresh].
  DeletionReconcile? _buildReconcile(Ref ref) {
    final db = _boundDb;
    final client = db == null ? null : _boundClient?.ownedBy(db);
    final chatLocks = _boundChatLocks;
    final clock = _boundClock;
    if (db == null || client == null || chatLocks == null || clock == null) {
      return null;
    }
    final boxes = ref.read(draftBoxesProvider);
    final session = ref.read(openWebUiAuthSessionEpochProvider);
    return DeletionReconcile(
      client: client,
      db: db,
      locks: chatLocks,
      clock: clock,
      onPurged: ref.read(chatPurgesProvider).report,
      onListedTitle: _showListedTitle(ref),
      boxHolds: (id) => boxes.holds(
        ChatStorageIdentity(
          rawId: id,
          storage: ChatStorageKind.openWebUi,
        ).scopedId,
      ),
      // What the server says to one session is nothing to the next.
      onChangeLost: (title) {
        if (ref.mounted &&
            identical(ref.read(appDatabaseProvider), db) &&
            identical(ref.read(openWebUiAuthSessionEpochProvider), session)) {
          _tellRefused(ref, ChatRefusal.gone, title);
        }
      },
    );
  }

  /// Shows titles the server listed, while the session that asked lasts.
  void Function(String id, String title) _showListedTitle(Ref ref) {
    final asked = _sessionEpoch;
    return (id, title) {
      if (ref.mounted && asked == _sessionEpoch) {
        ref.read(conversationsProvider.notifier).showTitle(id, title);
      }
    };
  }

  /// What was written in a note that is gone is a new note, to be sent: every
  /// drain of a cycle is over by then.
  Future<ReconcileResult?> _reconcileNotes(
    Ref ref,
    ReconcileReason reason,
  ) async {
    final result = await _buildNoteReconcile(ref)?.run(reason);
    if (result != null && result.purged > 0) _drainOutbox().ignore();
    return result;
  }

  void _tellRefused(Ref ref, ChatRefusal refusal, String title) {
    // An open folder's page reads no change of the database.
    ref.read(conversationsProvider.notifier).refreshFolderConversations();
    _showOpenChatAsStored(ref).ignore();
    ref.read(hostChatChangeRefusedProvider)(refusal, title);
  }

  /// The list follows the database, the open chat doesn't: what was put back
  /// shows there too.
  Future<void> _showOpenChatAsStored(Ref ref) async {
    Conversation? open() => ref.read(activeConversationProvider);
    final asked = open();
    final db = ref.read(appDatabaseProvider);
    if (asked == null ||
        db == null ||
        chatStorageKindOf(asked) != ChatStorageKind.openWebUi) {
      return;
    }
    final chat = await db.chatsDao.getChat(asked.id);
    if (chat == null || !ref.mounted) return;
    final shown = open();
    if (!isSameStoredConversation(asked, shown) ||
        !identical(ref.read(appDatabaseProvider), db)) {
      return;
    }
    ref
        .read(activeConversationProvider.notifier)
        .set(
          shown!.copyWith(
            title: chat.title,
            pinned: chat.pinned,
            archived: chat.archived,
            folderId: chat.folderId,
          ),
        );
  }

  Future<void> _letGoneNotesGo(Ref ref) async {
    if (!_refreshBoundDependencies() || _inert) return;
    try {
      await _reconcileNotes(ref, ReconcileReason.manualRefresh);
    } catch (error, stackTrace) {
      DebugLogger.error(
        'gone-notes-failed',
        scope: 'sync/engine',
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  /// Engine-internal: the §7.5 NOTE deletion reconcile (own throttle key + note
  /// list/probe endpoints + note lock domain). Mirrors [_buildReconcile].
  NoteDeletionReconcile? _buildNoteReconcile(Ref ref) {
    final db = _boundDb;
    final client = db == null ? null : _boundClient?.ownedBy(db);
    final noteLocks = _boundNoteLocks;
    final clock = _boundClock;
    if (db == null || client == null || noteLocks == null || clock == null) {
      return null;
    }
    // A refusal is evidence about the account signed in when the run is built.
    // The API client and database outlive a sign-in change on the same server,
    // so the epoch of the authentication session is fenced as well as the
    // engine's own dependency epoch: a held probe or lock wait must not
    // attribute its answer to whoever signed in meanwhile.
    final boundSessionEpoch = _sessionEpoch;
    final readerId = ref.read(currentUserProvider2)?.id;
    final authSession = ref.read(openWebUiAuthSessionEpochProvider);
    return NoteDeletionReconcile(
      adapter: _buildNoteAdapterForPull(boundSessionEpoch),
      goneOnce: _noteFetchMemo.notesGoneOnce,
      recordingWaits: _recordingWaits(ref, readerId),
      client: client,
      db: db,
      locks: noteLocks,
      clock: clock,
      readerAccountId: () =>
          ref.mounted &&
              boundSessionEpoch == _sessionEpoch &&
              identical(
                ref.read(openWebUiAuthSessionEpochProvider),
                authSession,
              )
          ? readerId
          : null,
    );
  }

  /// The chats' full pass in a cycle: when the day's is due, and at once when
  /// [pulled] saw, or a look as the app starts or comes back finds, that the
  /// server has chats this device lacks. A failure must not end the cycle.
  Future<void> _reconcileChatsInCycle(Ref ref, PullResult pulled) async {
    final epoch = _sessionEpoch;
    final looks = _looksForMoreChats;
    final memo = _pullFetchMemo;
    final db = _boundDb;
    final client = db == null ? null : _boundClient?.ownedBy(db);
    final clock = _boundClock;
    if (db == null || client == null || clock == null) return;
    // It waits for a server whose version is still to be read.
    _looksForMoreChats = looks && !client.pagesChatsAsKnown;
    try {
      final seen = memo.asksForPass(pulled.notHeld);
      final more = seen || !looks
          ? null
          : await serverHasMoreChats(
              client: client,
              db: db,
              now: clock.nowEpochSeconds(),
              accountId: ref.read(currentUserProvider2)?.id,
            );
      if (!_cycleStillBound(epoch, 'after-more-chats-look')) return;
      final pass = await _buildReconcile(ref)?.run(
        seen || more != null
            ? ReconcileReason.lacksSome
            : ReconcileReason.background,
      );
      if (!_cycleStillBound(epoch, 'after-chat-pass')) return;
      if (seen) memo.notePass(pulled.notHeld, ran: pass?.ran ?? false);
      if (more != null && pass != null) await keepUnsettled(db, more, pass);
    } catch (error, stackTrace) {
      DebugLogger.error(
        'reconcile-background-failed',
        scope: 'sync/engine',
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  /// [_reconcileChatsInCycle] for notes, of which the cycle's pull listed
  /// [lacking] and left them unread. One that the last full pass got a 404 for
  /// asks for no other: that one is asked for once more by itself.
  Future<void> _reconcileNotesInCycle(Ref ref, Set<String> lacking) async {
    final memo = _noteFetchMemo;
    try {
      final notHeld = lacking.difference(memo.notesGoneOnce);
      final seen = memo.asksForPass(notHeld);
      final pass = await _reconcileNotes(
        ref,
        seen ? ReconcileReason.lacksSome : ReconcileReason.background,
      );
      if (seen) memo.notePass(notHeld, ran: pass?.ran ?? false);
    } catch (error, stackTrace) {
      DebugLogger.error(
        'note-reconcile-background-failed',
        scope: 'sync/engine',
        error: error,
        stackTrace: stackTrace,
      );
    }
  }
}
