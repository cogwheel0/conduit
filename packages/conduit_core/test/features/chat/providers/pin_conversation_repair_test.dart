import 'dart:async';
import 'dart:io';

import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/database_manager.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/database/mappers/chat_blob_mapper.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/sync/pull_sync.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:conduit_core/testing.dart';
import 'package:drift/drift.dart' show Value, driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:riverpod/misc.dart' show Override;
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

/// A pin made here when a queued update still holds a pin to put back: a
/// folder move cleared the server's pin, and the check that restores it
/// failed. The pin the server takes last is the one that update puts back.
void main() {
  late AppDatabase db;
  late _PinApi api;
  late ProviderContainer container;

  ProviderContainer signedIn(AppDatabase database, [Override? extra]) {
    final container = ProviderContainer(
      overrides: [
        ...openWebUiStorageOpenOverrides(database: database),
        ?extra,
        directLocalDatabaseProvider.overrideWithValue(
          AppDatabase(NativeDatabase.memory()),
        ),
        isAuthenticatedProvider2.overrideWithValue(true),
        socketServiceProvider.overrideWithValue(null),
        syncEngineProvider.overrideWith(_IdleSyncEngine.new),
        apiServiceProvider.overrideWithValue(api),
      ],
    );
    addTearDown(container.dispose);
    return container;
  }

  /// The chat, pinned, with the update that puts the pin back queued.
  Future<void> repairPending(AppDatabase db) async {
    // Not in the loaded list (an archived chat not shown, say): its row is
    // all there is to write.
    await db.chatsDao.upsertServerChat(
      rows: const ChatRows(
        chat: ChatRowData(
          id: 'chat-kite',
          title: 'Kite festival',
          createdAt: 1,
          updatedAt: 1,
        ),
        blobHadTitle: true,
        blobHadHistory: false,
      ),
    );
    await db.chatsDao.updateEnvelopeWithOutbox(
      'chat-kite',
      pinned: const Value(true),
      enqueue: true,
    );
  }

  setUp(() async {
    db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    api = _PinApi();
    addTearDown(api.dispose);
    container = signedIn(db);
    await repairPending(db);
  });

  final scoped = const ChatStorageIdentity(
    rawId: 'chat-kite',
    storage: ChatStorageKind.openWebUi,
  ).scopedId;

  test('an unpin the server takes is what the repair puts back', () async {
    await pinConversation(container, scoped, false);

    expect(api.pins, [false]);
    expect((await db.chatsDao.getChat('chat-kite'))!.pinned, isFalse);
    final queued = await db.outboxDao.pendingForChat('chat-kite');
    expect(queued.single.payload, contains('pinEdit'));
  });

  test('an unpin the server refuses leaves the repair as it was', () async {
    api.refused = StateError('Kite server away');

    await expectLater(
      pinConversation(container, scoped, false),
      throwsA(anything),
    );

    expect((await db.chatsDao.getChat('chat-kite'))!.pinned, isTrue);
    expect(await db.outboxDao.pendingForChat('chat-kite'), hasLength(1));
  });

  // The repair holds the chat's lock while it reads the stored pin and puts
  // it back on the server. An unpin that reached the server meanwhile would
  // be put back over, then stored as taken.
  test('an unpin made while the repair runs is what both the server and the '
      'chat keep', () async {
    final locks = _LockRequests(ConversationLocks());
    final repairing = signedIn(db, chatLocksProvider.overrideWithValue(locks));
    api.serverPinned = true;
    final unpinned = Completer<Future<void>>();

    await locks.runExclusive('chat-kite', () async {
      final restore = (await db.chatsDao.getChat('chat-kite'))!.pinned;
      final queued = locks.askedFor('chat-kite');
      unpinned.complete(pinConversation(repairing, scoped, false));
      // Whichever comes first: the unpin at the server, or at the lock.
      await Future.any([api.asked.future, queued]);
      api.serverPinned = restore;
    });
    await (await unpinned.future);

    final stored = (await db.chatsDao.getChat('chat-kite'))!.pinned;
    expect(api.serverPinned, isFalse);
    expect(stored, isFalse);
  });

  test('an unpin the server takes as another account is signed in to is '
      'stored with the chats it was made in', () async {
    final warned = driftRuntimeOptions.dontWarnAboutMultipleDatabases;
    // The account's database is opened again once it has closed.
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    addTearDown(
      () => driftRuntimeOptions.dontWarnAboutMultipleDatabases = warned,
    );
    final folder = Directory.systemTemp.createTempSync('conduit_pin');
    final databases = DatabaseManager(
      databaseDirectory: () async => folder,
      openDatabase: (name) =>
          AppDatabase(NativeDatabase(File('${folder.path}/$name.sqlite'))),
    );
    addTearDown(() async {
      await databases.closeAll();
      folder.deleteSync(recursive: true);
    });
    final accountA = databases.openForServerId('account-a');
    await repairPending(accountA);
    final switching = signedIn(
      accountA,
      databaseManagerProvider.overrideWithValue(databases),
    );
    final held = api.held = Completer<void>();

    final unpinning = pinConversation(switching, scoped, false);
    await api.asked.future;
    databases.openForServerId('account-b');
    // No milestone to wait for: room for a database closed under the
    // write, were it not leased, to finish closing first.
    await pumpEventQueue();
    held.complete();
    await unpinning;

    if (databases.openForServerIdIfReady('account-a') case DatabaseOpenDeferred(
      :final retryAfter,
    )) {
      await retryAfter;
    }
    final reopened = databases.openForServerId('account-a');
    expect((await reopened.chatsDao.getChat('chat-kite'))!.pinned, isFalse);
  });
}

final class _PinApi extends ApiService {
  _PinApi()
    : super(
        serverConfig: const ServerConfig(
          id: 'server-kite',
          name: 'Kite server',
          url: 'https://kite.example.test',
        ),
        workerManager: WorkerManager(),
      );

  final List<bool> pins = <bool>[];

  /// Thrown by the next pin when set.
  Object? refused;

  /// Completes once the server has taken a pin, whose answer then waits
  /// for [held].
  final Completer<void> asked = Completer<void>();
  Completer<void>? held;

  /// The server's pin, as the pins it took left it.
  bool? serverPinned;

  @override
  Future<void> pinConversation(String id, bool pinned) async {
    if (refused case final error?) throw error;
    serverPinned = pinned;
    pins.add(pinned);
    if (!asked.isCompleted) asked.complete();
    await held?.future;
  }
}

final class _IdleSyncEngine extends SyncEngine {
  @override
  Future<PullResult?> requestPull({required String reason}) async => null;
}

/// [inner], noting when a chat's lock is asked for: a test waits for the
/// moment a writer queues on a chat, not for turns of the event loop.
final class _LockRequests implements ConversationLocks {
  _LockRequests(this.inner);

  final ConversationLocks inner;
  final _asked = <String, Completer<void>>{};

  /// Completes once the lock of [chatId] is next asked for.
  Future<void> askedFor(String chatId) =>
      (_asked[chatId] ??= Completer<void>()).future;

  @override
  Future<T> runExclusive<T>(String chatId, Future<T> Function() action) =>
      _noted(chatId, inner.runExclusive(chatId, action));

  @override
  Future<T> runTurnWrite<T>(String chatId, Future<T> Function() action) =>
      _noted(chatId, inner.runTurnWrite(chatId, action));

  @override
  Future<T> runInBackground<T>(String chatId, Future<T> Function() action) =>
      _noted(chatId, inner.runInBackground(chatId, action));

  @override
  Future<T> lend<T>(String chatId, Future<T> request) =>
      inner.lend(chatId, request);

  Future<T> _noted<T>(String chatId, Future<T> queued) {
    _asked.remove(chatId)?.complete();
    return queued;
  }

  @override
  int get generation => inner.generation;

  @override
  bool get barrierActive => inner.barrierActive;

  @override
  bool get isIdle => inner.isIdle;

  @override
  Future<T> runBarrier<T>(Future<T> Function() action) =>
      inner.runBarrier(action);

  @override
  void remapKeyInPlace({required String fromId, required String toId}) =>
      inner.remapKeyInPlace(fromId: fromId, toId: toId);
}
