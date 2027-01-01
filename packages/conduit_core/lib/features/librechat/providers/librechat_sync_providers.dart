import 'dart:async';

import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/features/librechat/providers/librechat_model_providers.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/sync/outbox_wake.dart' show OutboxRetryGate;
import 'package:conduit_core/features/librechat/services/librechat_errors.dart';
import 'package:conduit_core/features/librechat/services/librechat_provenance.dart';
import 'package:conduit_core/features/librechat/services/librechat_sync_engine.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/mappers/conversation_assembler.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show activeConversationProvider, isLibreChatConversation;
import 'package:conduit_core/providers/backend_mode_providers.dart'
    show PrimaryAccountKind;
import 'package:conduit_core/providers/host_ports.dart'
    show hostChatChangeRefusedProvider;
import 'package:conduit_core/providers/primary_account_providers.dart'
    show primaryAccountProvider;
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/services/conversation_parsing.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/sync/outbox_drainer.dart';
import 'package:conduit_core/sync/primary_sync.dart';
import 'package:conduit_core/sync/chat_list_failed.dart';
import 'package:conduit_core/sync/chat_purges.dart';
import 'package:conduit_core/sync/clock.dart';
import 'package:conduit_core/sync/pull_sync.dart';
import 'package:conduit_core/utils/debug_logger.dart';

/// Conversations with a LibreChat reply generating right now. A pull never
/// overwrites one of these; the chat pipeline adds and removes ids as its
/// turns start and end.
final libreChatActiveGenerationsProvider =
    NotifierProvider<LibreChatActiveGenerations, Set<String>>(
      LibreChatActiveGenerations.new,
    );

class LibreChatActiveGenerations extends Notifier<Set<String>> {
  /// New chats a reply of this session is writing its first answer in, as
  /// the run named them.
  final Map<String, Conversation> _started = <String, Conversation>{};

  /// Per account: another LibreChat account in use starts with none, so a
  /// chat it holds under the same id never opens as one started here.
  /// The account the set is for. The notifier outlives an account change
  /// (a rebuild keeps it), so a late removal says which account it means.
  String? _accountId;

  @override
  Set<String> build() {
    _accountId = ref.watch(
      activeLibreChatAccountProvider.select((account) => account?.id),
    );
    _started.clear();
    return const <String>{};
  }

  void add(String conversationId) => state = {...state, conversationId};

  void remove(String conversationId) {
    _started.remove(conversationId);
    state = {...state}..remove(conversationId);
  }

  /// [remove], for a reply of account [accountId] only: one of an account
  /// left since leaves the next account's chat of the same id alone.
  void removeFor(String? accountId, String conversationId) {
    if (accountId != _accountId) return;
    remove(conversationId);
  }

  /// Notes [chat] as a new chat whose first reply is generating here.
  void noteStarted(Conversation chat) {
    if (state.contains(chat.id)) _started[chat.id] = chat;
  }

  /// The new chat [conversationId] while its first reply generates here:
  /// its saved copy has no messages yet, and is not pulled while the reply
  /// runs, so opening it starts from this. Null otherwise.
  Conversation? startedChat(String conversationId) =>
      state.contains(conversationId) ? _started[conversationId] : null;
}

/// The sends the LibreChat outbox drains, once the chat pipeline provides
/// them; null until then, and queued sends wait.
final libreChatCompletionRunnerProvider = Provider<RequestCompletionRunner?>(
  (ref) => null,
);

/// Keeps a LibreChat database open until the returned release is called,
/// so a write or pull that began under one account finishes even when the
/// account is left meanwhile; null when the database cannot be held.
final libreChatDatabaseHoldProvider =
    Provider<Future<void> Function()? Function(AppDatabase database)>(
      (ref) => (database) => ref
          .read(libreChatDatabaseManagerProvider)
          .tryAcquireLease(database)
          ?.release,
    );

/// Per-chat locks for the signed-in LibreChat account's database, shared by
/// its sync engine and every local write, so a pull and an edit never
/// interleave on one chat.
///
/// One set per database, not per account change: a quick return to an
/// account can hand back the database earlier work still holds open, and
/// that work and the new must share their locks.
final libreChatChatLocksProvider = Provider<ChatLocks>((ref) {
  final db = ref.watch(libreChatDatabaseProvider);
  if (db == null) return ChatLocks();
  return _libreChatLocksByDatabase[db] ??= ChatLocks();
});

final Expando<ChatLocks> _libreChatLocksByDatabase = Expando<ChatLocks>(
  'librechat-chat-locks',
);

/// The sync engine of the signed-in LibreChat account, or null when none is
/// signed in.
final libreChatSyncEngineProvider = Provider<LibreChatSyncEngine?>((ref) {
  final db = ref.watch(libreChatDatabaseProvider);
  final api = ref.watch(libreChatApiServiceProvider);
  if (db == null || api == null) return null;
  final engine = LibreChatSyncEngine(
    db: db,
    api: api,
    locks: ref.watch(libreChatChatLocksProvider),
    clock: ref.watch(syncClockProvider),
    isOnline: () => ref.mounted && ref.read(isOnlineProvider),
    retryGate: OutboxRetryGate(() => ref),
    isGenerating: (conversationId) =>
        ref.mounted &&
        ref.read(libreChatActiveGenerationsProvider).contains(conversationId),
    // Left, the account's database is no longer this provider's to hold: a
    // pull still running goes on unheld, as when no lease can be had.
    holdDatabase: () =>
        ref.mounted ? ref.read(libreChatDatabaseHoldProvider)(db) : null,
    completion: ref.watch(libreChatCompletionRunnerProvider),
    testGate: ref.read(outboxDrainGateProvider),
    onPurged: ref.read(chatPurgesProvider).report,
    onRefused: (refusal, chatId, title) {
      if (!ref.mounted || !identical(ref.read(libreChatDatabaseProvider), db)) {
        return;
      }
      _showOpenChatAsStored(ref, db, chatId).ignore();
      // Its chats have no settings of their own here.
      ref.read(hostChatChangeRefusedProvider)(refusal, null, title);
    },
    // Read now: a pull can end after another account is in use.
    serverTitle: ref.read(activeLibreChatAccountProvider)?.serverTitle,
  );
  // Nothing can wait on a dispose: a host that must know the engine's writes
  // have ended (conduitd shutting down) closes it first and waits on that
  // once the container, and with it the client, is gone.
  ref.onDispose(() => unawaited(engine.close()));
  return engine;
});

/// The list follows the database, the open chat doesn't: what the server refused of
/// [chatId] and was put back shows there too.
Future<void> _showOpenChatAsStored(
  Ref ref,
  AppDatabase db,
  String chatId,
) async {
  bool isShown() {
    final open = ref.read(activeConversationProvider);
    return open?.id == chatId && isLibreChatConversation(open);
  }

  if (!isShown()) return;
  final chat = await db.chatsDao.getChat(chatId);
  if (chat == null ||
      !ref.mounted ||
      !identical(ref.read(libreChatDatabaseProvider), db) ||
      !isShown()) {
    return;
  }
  ref
      .read(activeConversationProvider.notifier)
      .set(
        ref.read(activeConversationProvider)!.copyWith(
          title: chat.title,
          pinned: chat.pinned,
          archived: chat.archived,
        ),
      );
}

/// The LibreChat account in use has no chat of that id: it was deleted, or
/// is another person's.
final class LibreChatChatUnavailableException extends StateError {
  LibreChatChatUnavailableException()
    : super('LibreChat conversation is unavailable');
}

/// The LibreChat account in use changed while one of its chats was being
/// read; the result belongs to the account that left and is dropped.
final class LibreChatAccountChangedException implements Exception {
  const LibreChatAccountChangedException();

  @override
  String toString() =>
      'LibreChatAccountChangedException: the LibreChat account changed '
      'while a chat was loading';
}

/// How many pulls of the LibreChat chat list have run, whoever asked for
/// them (the sync triggers, a refresh, a list read over the protocol).
final libreChatListPullsProvider =
    NotifierProvider<LibreChatListPulls, int>(LibreChatListPulls.new);

/// How many times that list began to be pulled: told before it is read, which can
/// take a slow server seconds, for what is to be known sooner. Pulls asked for
/// together are one; one asked for later is told although it joins another, which
/// can hang since before the app was away.
final libreChatListPullsBegunProvider =
    NotifierProvider<LibreChatListPulls, int>(LibreChatListPulls.new);

class LibreChatListPulls extends Notifier<int> {
  @override
  int build() => 0;

  void _ran() => state++;
}

/// Whether the LibreChat account in use pulls its chat list now, as its
/// [LibreChatPrimarySync] tells: watching this makes no engine.
final libreChatPullingProvider = NotifierProvider<LibreChatPulling, bool>(
  LibreChatPulling.new,
);

class LibreChatPulling extends Notifier<bool> {
  /// Of one account, it is no word on the next. The account can be back before
  /// a pull it was left with has ended.
  @override
  bool build() {
    ref.watch(primaryAccountProvider);
    return ref.read(libreChatSyncEngineProvider.exists) && _pulls;
  }

  bool get _pulls =>
      ref.read(primaryAccountProvider).kind == PrimaryAccountKind.libreChat &&
      (ref.read(libreChatSyncEngineProvider)?.pulling ?? false);

  void _look() => state = _pulls;
}

/// The [PrimarySync] of a LibreChat account that owns the Chats tab.
final libreChatPrimarySyncProvider = Provider<PrimarySync>(
  (ref) {
    final sync = LibreChatPrimarySync(ref);
    // What was asked as the connection went may have had no answer.
    final online = ref.container.listen<bool>(isOnlineProvider, (_, online) {
      if (!online) sync._begunAt = null;
    });
    ref.onDispose(online.close);
    return sync;
  },
);

/// Drives the signed-in LibreChat account's [LibreChatSyncEngine] from the
/// app-wide sync triggers and refreshes.
final class LibreChatPrimarySync implements PrimarySync {
  LibreChatPrimarySync(this._ref);

  final Ref _ref;

  /// When [libreChatListPullsBegunProvider] last told of a pull.
  int? _begunAt;

  LibreChatSyncEngine? get _engine => _ref.read(libreChatSyncEngineProvider);

  void _notePulled(LibreChatSyncEngine engine, PullResult result) {
    if (!_ref.mounted || !identical(engine, _engine)) return;
    _ref.read(libreChatListPullsProvider.notifier)._ran();
    _ref.read(chatListPullEndProvider.notifier).libreChatPulled(result);
    if (!result.success) return;

    // This server can come back without the device ever going offline.
    // Retry only failed reads, never start discovery for an unused feature.
    void retry<T>(FutureProvider<T> provider) {
      if (!_ref.read(provider.exists)) return;
      final state = _ref.read(provider);
      final error = state.error;
      if (state.isLoading ||
          error is! LibreChatApiException ||
          error is LibreChatSessionExpiredException ||
          error is LibreChatIllegalRequestException) {
        return;
      }
      final status = error.statusCode;
      // 401 and 403 can be a proxy's, from before it let the app through.
      if (status == null || status == 401 || status == 403 || status >= 500) {
        _ref.invalidate(provider);
      }
    }

    retry(libreChatModelCatalogProvider);
    retry(libreChatCapabilitiesProvider);
  }

  /// [LibreChatSyncEngine.pull], told of as it begins and ends.
  Future<PullResult> _pull(
    LibreChatSyncEngine engine, {
    bool forceReconcile = false,
  }) async {
    void look() {
      if (_ref.mounted) _ref.read(libreChatPullingProvider.notifier)._look();
    }

    final joins = engine.pulling;
    void begun() {
      look();
      if (!_ref.mounted ||
          !identical(engine, _engine) ||
          !_ref.read(isOnlineProvider)) {
        return;
      }
      final now = _ref.read(syncClockProvider).nowEpochSeconds();
      final since = now - (_begunAt ?? 0);
      // The clock counts whole seconds: together can be across one's end.
      if (joins && since >= 0 && since < 2) return;
      _begunAt = now;
      _ref.read(libreChatListPullsBegunProvider.notifier)._ran();
    }

    try {
      final pulled = engine.pull(forceReconcile: forceReconcile);
      // A provider that asks for the pull as it builds may change no other.
      scheduleMicrotask(begun);
      final result = await pulled;
      _notePulled(engine, result);
      return result;
    } catch (_) {
      if (_ref.mounted && identical(engine, _engine)) {
        _ref
            .read(chatListPullEndProvider.notifier)
            .broke(PrimaryAccountKind.libreChat);
      }
      rethrow;
    } finally {
      look();
    }
  }

  @override
  bool get canSync => _engine != null;

  @override
  Future<PullResult?> requestPull({required String reason}) async {
    final engine = _engine;
    if (engine == null) return null;
    DebugLogger.log(
      'request',
      scope: 'librechat/sync',
      data: {'reason': reason},
    );
    try {
      final result = await _pull(engine);
      // A sync cycle also retries changes still queued from an earlier
      // attempt, as Open WebUI's does.
      await engine.drain();
      return result;
    } catch (error, stackTrace) {
      DebugLogger.error(
        'pull-failed',
        scope: 'librechat/sync',
        error: error,
        stackTrace: stackTrace,
      );
      return const PullResult(success: false, watermarkAdvanced: false);
    }
  }

  /// Connectivity is back: queued changes waiting out a retry delay run now.
  @override
  Future<void> drainNow() async => _engine?.drainNow();

  @override
  Future<void> drainOutbox() async => _engine?.drain();

  @override
  Future<void> reconcileNow() async {
    final engine = _engine;
    if (engine == null) return;
    try {
      await _pull(engine, forceReconcile: true);
    } catch (error, stackTrace) {
      DebugLogger.error(
        'reconcile-failed',
        scope: 'librechat/sync',
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  @override
  Future<Conversation?> pullChatNow(String chatId) async {
    final engine = _engine;
    if (engine == null) return null;
    // The reads after the fetch use the same database, held open meanwhile.
    final release = _ref.read(libreChatDatabaseHoldProvider)(engine.db);
    try {
      return await _pullChatNow(engine, chatId);
    } finally {
      await release?.call();
    }
  }

  Future<Conversation?> _pullChatNow(
    LibreChatSyncEngine engine,
    String chatId,
  ) async {
    if (!await engine.pullChat(chatId)) return null;
    final chat = await engine.db.chatsDao.getChat(chatId);
    if (chat == null || chat.deleted || !chat.bodySynced) return null;
    final messages = await engine.db.messagesDao.getCompleteActiveBranchRows(
      chatId,
    );
    // A long history is read on a worker, as a stored chat's is, so opening
    // it does not freeze the screen.
    final conversation = await assembleConversationGuarded(
      chat,
      messages,
      offload: (envelope) => _ref
          .read(workerManagerProvider)
          .schedule(
            parseFullConversationModelWorker,
            envelope,
            debugLabel: 'librechat.assembleConversation',
          ),
    );
    return stampLibreChatProvenance(
      annotateConversationStorage(conversation, ChatStorageKind.libreChat),
    );
  }
}
