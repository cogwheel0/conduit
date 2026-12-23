import 'dart:async';

import 'package:riverpod_annotation/riverpod_annotation.dart';

import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';

import 'package:conduit_core/utils/debug_logger.dart';

part 'chat_locks.g.dart';

/// Per-key async mutex (CDT-RFC-001 §10 REQ 3).
///
/// Every write touching one chat's rows — pull merge (`upsertServerChat`),
/// stream-completion echo, pause checkpoint, future push — must go through
/// [runExclusive] for that chat id. DAO methods assert nothing; the
/// discipline lives at call sites.
///
/// Implementation: `Map<String, Future<void>>` tail chaining — [runExclusive]
/// awaits the current tail, runs the action, replaces the tail; the map entry
/// is removed when the completed future is still the tail, so the map never
/// grows unbounded.
///
/// NOT reentrant: re-acquiring the same key inside `action` deadlocks.
/// Errors from `action` propagate to the caller but never poison the chain
/// (the internal tail always completes successfully).
class ChatLocks {
  final Map<String, Future<void>> _tails = <String, Future<void>>{};
  final Map<String, String> _aliases = <String, String>{};
  final Map<String, String> _bridgedSources = <String, String>{};

  /// Completes when the account-wide barrier now pending or running ends; null
  /// while there is none. See [runBarrier].
  Future<void>? _barrier;
  int _generation = 0;

  /// Marks the zone of an action that was admitted before a barrier started, so
  /// the locks it takes inside (a create's server-id lock, a crash-heal's local
  /// id lock) are not held back by the barrier that waits for it.
  final Object _holdKey = Object();

  /// Counts the account-wide barriers that have ended.
  ///
  /// A read that started before a barrier (a pull's list page or chat fetch)
  /// proves nothing about the account once the barrier has run: it may describe
  /// chats the barrier deleted. Capture this before the read and compare it
  /// inside the lock that stores the result; a difference means drop the read.
  int get generation => _generation;

  /// Whether a barrier is pending or running.
  bool get barrierActive => _barrier != null;

  bool get _isHolding {
    final hold = Zone.current[_holdKey];
    return hold is _Hold && hold.active;
  }

  /// Runs [action] with no per-chat action running or admitted, for work that
  /// has to treat the whole account as one unit (a server-wide delete).
  ///
  /// The barrier takes effect at once: any [runExclusive] that is not already
  /// running or queued waits until it ends, so no pull merge, push, send or
  /// drain write can enter between the check [action] makes and the change it
  /// commits. It then waits for every action already admitted to finish, runs
  /// [action], and releases the waiters in submission order. [generation] is
  /// bumped when it ends, whether or not [action] succeeded, because a request
  /// that failed in flight may still have changed the server.
  ///
  /// An action admitted before the barrier may take further locks while it
  /// runs; those are let through. Calling this from inside a lock would wait on
  /// itself, so it throws instead. [action] may take locks of its own.
  Future<T> runBarrier<T>(Future<T> Function() action) async {
    if (_isHolding) {
      throw StateError('runBarrier cannot be called while holding a chat lock');
    }
    while (_barrier != null) {
      await _barrier;
    }
    final release = Completer<void>();
    _barrier = release.future;
    try {
      while (_tails.isNotEmpty) {
        await Future.wait<void>(_tails.values.toList());
      }
      final hold = _Hold();
      try {
        return await Zone.current
            .fork(zoneValues: <Object?, Object?>{_holdKey: hold})
            .run(action);
      } finally {
        hold.active = false;
      }
    } finally {
      _generation++;
      _barrier = null;
      release.complete();
    }
  }

  /// Redirects future waiters for [fromId] to [toId]. If a waiter was already
  /// queued behind [fromId], it re-checks the alias after reaching the head of
  /// that queue and reroutes before running [action].
  void remapKeyInPlace({required String fromId, required String toId}) {
    final sourceKey = _canonicalKey(fromId);
    final targetKey = _canonicalKey(toId);
    if (sourceKey == targetKey) return;

    final sourceTail = _tails[sourceKey];
    final targetTail = _tails[targetKey];
    _aliases[sourceKey] = targetKey;

    if (sourceTail == null) return;
    _bridgedSources[sourceKey] = targetKey;
    final bridge = targetTail == null
        ? sourceTail
        : Future.wait<void>([targetTail, sourceTail]).then((_) {});
    _tails[targetKey] = bridge;
    unawaited(
      bridge.whenComplete(() {
        if (identical(_tails[targetKey], bridge)) {
          _tails.remove(targetKey);
        }
        if (_bridgedSources[sourceKey] == targetKey) {
          _bridgedSources.remove(sourceKey);
        }
      }),
    );
  }

  /// Runs [action] while holding the exclusive lock for [chatId].
  ///
  /// While a [runBarrier] is pending or running, a new call waits for it to end
  /// first, unless the caller is itself inside an action admitted before it.
  Future<T> runExclusive<T>(String chatId, Future<T> Function() action) {
    final barrier = _barrier;
    if (barrier != null && !_isHolding) {
      return barrier.then((_) => runExclusive(chatId, action));
    }
    return _runExclusive(chatId, _canonicalKey(chatId), action);
  }

  Future<T> _runExclusive<T>(
    String requestedId,
    String lockId,
    Future<T> Function() action,
  ) {
    final previous = _tails[lockId];
    if (previous != null) {
      DebugLogger.log(
        'contended',
        scope: 'sync/locks',
        data: {'chatId': lockId},
      );
    }
    final release = Completer<void>();
    final tail = release.future;
    _tails[lockId] = tail;

    void finish() {
      if (!release.isCompleted) {
        release.complete();
      }
      if (identical(_tails[lockId], tail)) {
        _tails.remove(lockId);
      }
    }

    Future<T> run() async {
      if (previous != null) {
        await previous;
      }
      final latestLockId = _canonicalKey(requestedId);
      if (latestLockId != lockId && _bridgedSources[lockId] != latestLockId) {
        finish();
        return _runExclusive(requestedId, latestLockId, action);
      }
      final hold = _Hold();
      try {
        return await Zone.current
            .fork(zoneValues: <Object?, Object?>{_holdKey: hold})
            .run(action);
      } finally {
        // Errors propagate through the returned future only; the tail
        // completes normally so queued waiters never see them.
        hold.active = false;
        finish();
      }
    }

    return run();
  }

  String _canonicalKey(String id) {
    var current = id;
    final seen = <String>{};
    while (seen.add(current)) {
      final next = _aliases[current];
      if (next == null || next == current) return current;
      current = next;
    }
    return current;
  }

  /// Whether no lock is currently held or queued (for tests).
  bool get isIdle => _tails.isEmpty;
}

/// Zone marker for an action that holds a lock. Work the action leaves running
/// after it returns sees [active] false and is held back like any new caller.
class _Hold {
  bool active = true;
}

/// Lock domain for chat/conversation rows.
///
/// Kept as a distinct type from [FolderLocks] and [NoteLocks] so constructor
/// injection catches accidental cross-domain wiring at compile time.
class ConversationLocks extends ChatLocks {}

/// Lock domain for folder rows.
class FolderLocks extends ChatLocks {}

/// Lock domain for note rows.
class NoteLocks extends ChatLocks {}

/// Lock domain for the writes of one chat's title, keyed by its server id.
class ChatTitleLocks extends ChatLocks {}

/// One set of locks per database instance, so locks never leak across
/// servers, and an account signed in to again while its database is still
/// leased (a request out across the switches) gets the locks that request
/// holds, not fresh ones its sync could write past.
final _chatLocksByDatabase = Expando<ConversationLocks>('chat-locks');
final _folderLocksByDatabase = Expando<FolderLocks>('folder-locks');
final _noteLocksByDatabase = Expando<NoteLocks>('note-locks');

T _locksOf<T extends ChatLocks>(
  Expando<T> byDatabase,
  AppDatabase? database,
  T Function() create,
) => database == null ? create() : byDatabase[database] ??= create();

/// The chat locks of [database], the same for every reader while it lives:
/// for work that keeps a database of its own past an account switch.
ConversationLocks chatLocksOf(AppDatabase database) =>
    _locksOf(_chatLocksByDatabase, database, ConversationLocks.new);

/// The folder locks of [database]; see [chatLocksOf].
FolderLocks folderLocksOf(AppDatabase database) =>
    _locksOf(_folderLocksByDatabase, database, FolderLocks.new);

/// The chat locks of the signed-in account's database; see
/// [_chatLocksByDatabase].
@Riverpod(keepAlive: true)
ConversationLocks chatLocks(Ref ref) => _locksOf(
  _chatLocksByDatabase,
  ref.watch(appDatabaseProvider),
  ConversationLocks.new,
);

/// Folder ops own a SEPARATE lock domain from chats (`OutboxDao.isFolderKind`):
/// [PushSync]/[OutboxDrainer] take this as their `folderLocks`. A distinct
/// instance from [chatLocksProvider] so a folder op never contends a chat op
/// (and vice versa). One set per database instance, as the chat locks.
@Riverpod(keepAlive: true)
FolderLocks folderLocks(Ref ref) => _locksOf(
  _folderLocksByDatabase,
  ref.watch(appDatabaseProvider),
  FolderLocks.new,
);

/// Note ops own a SEPARATE lock domain from chats and folders
/// (`OutboxDao.isNoteKind`): the Phase 5 notes write path + push take this as
/// their `noteLocks`. A distinct [ChatLocks] instance so a note op never
/// contends a chat/folder op (and vice versa). One set per database instance,
/// as the chat locks. The per-key id is the NOTE id.
@Riverpod(keepAlive: true)
NoteLocks noteLocks(Ref ref) => _locksOf(
  _noteLocksByDatabase,
  ref.watch(appDatabaseProvider),
  NoteLocks.new,
);

/// Orders a rename the user makes and a title generated for them, so neither
/// overwrites the other while the first is still reaching the server. A
/// distinct domain from [chatLocksProvider], which guards the chat's rows and
/// is not held across a server request. One instance for the app, keyed by
/// server chat ids: a lock taken before the database changes still orders
/// the writes made after it.
@Riverpod(keepAlive: true)
ChatTitleLocks chatTitleLocks(Ref ref) => ChatTitleLocks();
