/// Characterization tests for the conversation-mutation block of
/// `lib/features/chat/providers/chat_providers.dart`:
/// `renameDirectLocalConversation`, `deleteDirectLocalConversation`,
/// `deleteConversation`, `pinConversation`, `markConversationUnread`, `archiveConversation`,
/// `shareConversation`, `deleteSharedConversation` and `cloneConversation`.
///
/// These tests pin CURRENT OBSERVED behaviour so the block can be moved
/// verbatim into a `part` file and proven unchanged. Nothing here asserts
/// what the code *should* do; where behaviour looks wrong it is pinned with a
/// `BUG-SHAPED` comment instead of being fixed.
///
/// Not covered here: the block's private helpers `_saveConversationLocally`
/// and `_generateConversationTitle`. Both are private and their only call
/// sites are the reviewer-mode branches buried inside `sendMessage` and
/// `regenerateMessage`, which first demand a selected model, a direct-route
/// resolution, mutation/completion ownership tokens and a word-by-word
/// simulated stream. Reaching them would test that scaffolding rather than
/// the helpers, and `_generateConversationTitle` is unreachable from either
/// site (both require a non-null active conversation, which is exactly the
/// case where the title is never generated).
///
/// The harness deliberately uses the real `conversationsProvider`, real Drift
/// databases (one Open WebUI store, one direct-local store) and the real
/// per-chat `ChatLocks`, so the assertions cover the database writes as well
/// as the in-memory projections. Only the sync engine and `ApiService` are
/// faked. The mutators accept any provider reader, so the tests pass the
/// container directly.
library;

import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/database_manager.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/database/mappers/chat_blob_mapper.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/models/file_info.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/optimized_storage_service.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/sync/pull_sync.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/attached_files_provider.dart';
import 'package:conduit_core/features/chat/services/openwebui_session_request.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/utils/conversation_unread.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/tools/providers/tools_providers.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:drift/drift.dart'
    show
        ApplyInterceptor,
        QueryExecutor,
        QueryInterceptor,
        driftRuntimeOptions,
        Value;
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:riverpod/misc.dart';
import 'package:test/test.dart';

import 'package:conduit_core/testing.dart';

/// Fails the read marks' writes: every one, or only the first [fails].
final class _FailingReadMarks extends QueryInterceptor {
  _FailingReadMarks({this.fails});

  /// How many writes fail before the rest go through; null fails them all.
  int? fails;

  @override
  Future<int> runUpdate(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    if (statement.contains('last_read_at = max') && (fails ?? 1) > 0) {
      if (fails != null) fails = fails! - 1;
      throw StateError('database or disk is full');
    }
    return executor.runUpdate(statement, args);
  }
}

/// Holds the read marks' writes while [hold] is set; [reached] completes as
/// the first gets to the database. With [fails], each held write then fails.
final class _HeldReadMarks extends QueryInterceptor {
  Completer<void>? hold;
  final Completer<void> reached = Completer<void>();
  bool fails = false;

  @override
  Future<int> runUpdate(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    final held = hold;
    if (held != null && statement.contains('last_read_at = max')) {
      if (!reached.isCompleted) reached.complete();
      await held.future;
      if (fails) throw StateError('database or disk is full');
    }
    return executor.runUpdate(statement, args);
  }
}

/// Holds the chat list's query while [hold] is set, so the list goes on
/// showing the rows it last read from this database.
final class _HeldChatList extends QueryInterceptor {
  Completer<void>? hold;

  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    final held = hold;
    if (held != null && statement.contains('pinned_rows')) await held.future;
    return executor.runSelect(statement, args);
  }
}

final class _ActiveConversation extends ActiveConversationNotifier {
  @override
  Conversation? build() => null;
}

const _defaultModel = Model(id: 'default-model', name: 'Default');
const _shownModel = Model(id: 'shown-model', name: 'Shown');

/// The model list, held until [gate] completes; [asked] completes as it is
/// first built.
final class _GatedModels extends Models {
  final asked = Completer<void>();
  final gate = Completer<void>();

  @override
  Future<List<Model>> build() async {
    if (!asked.isCompleted) asked.complete();
    await gate.future;
    return const [_defaultModel, _shownModel];
  }
}

final class _Storage implements OptimizedStorageService {
  @override
  Future<Model?> getLocalDefaultModel() async => null;

  @override
  Future<void> saveLocalDefaultModel(Model? model) async {}

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError(invocation.memberName.toString());
}

final class _UnsetBackend extends PreferredBackendController {
  @override
  PreferredBackend build() => PreferredBackend.unset;
}

final class _NoHermes extends HermesConfigController {
  @override
  HermesConfig build() => const HermesConfig();
}

final class _RecordingSyncEngine extends SyncEngine {
  _RecordingSyncEngine(this.pulls, {this.pullFailure});

  final List<String> pulls;
  final Object? pullFailure;

  @override
  Future<PullResult?> requestPull({required String reason}) {
    pulls.add(reason);
    final failure = pullFailure;
    if (failure != null) return Future.error(failure);
    return Future<PullResult?>.value(null);
  }
}

final class _OpenDatabaseAccess extends OpenWebUiDatabaseAccessNotifier {
  @override
  OpenWebUiDatabaseAccessPhase build() => OpenWebUiDatabaseAccessPhase.open;
}

/// The Open WebUI database of the signed-in account, switchable mid-test.
final class _ActiveDatabase extends Notifier<AppDatabase> {
  _ActiveDatabase(this.initial);

  final AppDatabase initial;

  @override
  AppDatabase build() => initial;

  void set(AppDatabase database) => state = database;
}

final _activeDatabaseProvider =
    NotifierProvider<_ActiveDatabase, AppDatabase>(
      () => throw UnimplementedError('override per test'),
    );

typedef _ToggleCall = ({String id, bool value});

/// Records every conversation mutation the block sends to Open WebUI and can
/// be told to fail or to block mid-flight.
final class _MutationApi extends ApiService {
  _MutationApi()
    : super(
        serverConfig: const ServerConfig(
          id: 'server',
          name: 'Server',
          url: 'https://example.test',
        ),
        workerManager: WorkerManager(),
      );

  final List<_ToggleCall> pinCalls = <_ToggleCall>[];
  final List<_ToggleCall> archiveCalls = <_ToggleCall>[];
  final List<String> unreadCalls = <String>[];
  final List<String> shareCalls = <String>[];
  final List<String> deleteShareCalls = <String>[];
  final List<String> cloneCalls = <String>[];
  final List<String> deleteCalls = <String>[];

  /// Thrown by the next call when set.
  Object? failure;

  /// Completed by the test to release an in-flight call.
  Completer<void>? gate;

  /// Completes as soon as a gated call has started.
  Completer<void>? callStarted;

  String? shareIdResult = 'share-1';
  Conversation? cloneResult;

  Future<void> _admit() async {
    final started = callStarted;
    if (started != null && !started.isCompleted) started.complete();
    final pending = gate;
    if (pending != null) await pending.future;
    final thrown = failure;
    if (thrown != null) throw thrown;
  }

  @override
  Future<void> pinConversation(String id, bool pinned) async {
    pinCalls.add((id: id, value: pinned));
    await _admit();
  }

  @override
  Future<void> archiveConversation(String id, bool archived) async {
    archiveCalls.add((id: id, value: archived));
    await _admit();
  }

  @override
  Future<void> markConversationUnread(String id) async {
    // As the real client's closed Dio: refused before anything is sent.
    if (isDisposed) throw StateError('client closed');
    unreadCalls.add(id);
    serverWrites.add('unread $id');
    await _admit();
  }

  /// The read-state writes as they reached the server, in order.
  final List<String> serverWrites = <String>[];

  /// Holds Mark All as Read at the server until completed.
  Completer<void>? markAllGate;

  /// Completes when Mark All as Read reaches the server.
  final Completer<void> markAllArrived = Completer<void>();

  int markAllReadCalls = 0;

  @override
  Future<void> markAllConversationsRead() async {
    markAllReadCalls++;
    serverWrites.add('mark all');
    if (!markAllArrived.isCompleted) markAllArrived.complete();
    await markAllGate?.future;
    await _admit();
  }

  @override
  Future<String?> shareConversation(String id) async {
    shareCalls.add(id);
    await _admit();
    return shareIdResult;
  }

  @override
  Future<void> deleteConversation(String id) async {
    deleteCalls.add(id);
    await _admit();
  }

  @override
  Future<void> deleteSharedConversation(String id) async {
    deleteShareCalls.add(id);
    await _admit();
  }

  @override
  Future<Conversation> cloneConversation(String id) async {
    cloneCalls.add(id);
    await _admit();
    final clone = cloneResult;
    if (clone == null) throw StateError('no clone configured');
    return clone;
  }
}

ChatRows _rows(
  String id, {
  required String title,
  required int updatedAt,
  bool pinned = false,
  bool archived = false,
  String? folderId,
}) {
  return ChatBlobMapper.blobToRows(
    chatId: id,
    blob: {
      'title': title,
      'history': {
        'currentId': '$id-m1',
        'messages': {
          '$id-m1': {
            'id': '$id-m1',
            'parentId': null,
            'childrenIds': <String>[],
            'role': 'user',
            'content': 'hello from $id',
            'timestamp': updatedAt,
          },
        },
      },
    },
    title: title,
    folderId: folderId,
    pinned: pinned,
    archived: archived,
    createdAt: updatedAt,
    updatedAt: updatedAt,
  );
}

String _directScoped(String rawId) => ChatStorageIdentity(
  rawId: rawId,
  storage: ChatStorageKind.directLocal,
).scopedId;

String _openWebUiScoped(String rawId) => ChatStorageIdentity(
  rawId: rawId,
  storage: ChatStorageKind.openWebUi,
).scopedId;

Conversation _conversation(
  String id, {
  String title = 'Title',
  ChatStorageKind? storage,
  bool pinned = false,
  bool archived = false,
  String? shareId,
  String? folderId,
  List<ChatMessage> messages = const <ChatMessage>[],
}) {
  final now = DateTime.utc(2026, 3, 1);
  final conversation = Conversation(
    id: id,
    title: title,
    createdAt: now,
    updatedAt: now,
    pinned: pinned,
    archived: archived,
    shareId: shareId,
    folderId: folderId,
    messages: messages,
  );
  return storage == null
      ? conversation
      : withChatStorageProvenance(conversation, storage);
}

ChatMessage _message(String id, String content) => ChatMessage(
  id: id,
  role: 'assistant',
  content: content,
  timestamp: DateTime.utc(2026, 3, 1),
);

final _pdf = FileInfo(
  id: 'file-1',
  filename: 'week.pdf',
  originalFilename: 'week.pdf',
  size: 3,
  mimeType: 'application/pdf',
  createdAt: DateTime(2026),
  updatedAt: DateTime(2026),
);

void main() {
  late AppDatabase serverDb;
  late AppDatabase directDb;
  late bool previousDontWarnAboutMultipleDatabases;

  setUpAll(() {
    previousDontWarnAboutMultipleDatabases =
        driftRuntimeOptions.dontWarnAboutMultipleDatabases;
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  });

  tearDownAll(() {
    driftRuntimeOptions.dontWarnAboutMultipleDatabases =
        previousDontWarnAboutMultipleDatabases;
  });

  setUp(() {
    serverDb = AppDatabase(NativeDatabase.memory());
    directDb = AppDatabase(NativeDatabase.memory());
  });

  tearDown(() async {
    await serverDb.close();
    await directDb.close();
  });

  ProviderContainer containerWith({
    required List<String> pulls,
    Override? apiOverride,
    List<Override>? storageOverrides,
    List<Override> extraOverrides = const [],
    bool signedIn = true,
    bool reviewer = false,
    Object? pullFailure,
  }) {
    final container = ProviderContainer(
      overrides: [
        ...extraOverrides,
        ...storageOverrides ??
            openWebUiStorageOpenOverrides(database: serverDb),
        directLocalDatabaseProvider.overrideWithValue(directDb),
        activeConversationProvider.overrideWith(_ActiveConversation.new),
        isAuthenticatedProvider2.overrideWithValue(signedIn),
        reviewerModeProvider.overrideWithValue(reviewer),
        socketServiceProvider.overrideWithValue(null),
        syncEngineProvider.overrideWith(
          () => _RecordingSyncEngine(pulls, pullFailure: pullFailure),
        ),
        legacyConversationCachePurgerProvider.overrideWith(
          (ref) => () async {},
        ),
        apiOverride ?? apiServiceProvider.overrideWithValue(null),
      ],
    );
    addTearDown(container.dispose);
    return container;
  }

  // The suite used to run under the widget binding's fake clock and step
  // out through `tester.runAsync`; on the plain VM everything is real async
  // already, so this only keeps the test bodies unchanged.
  Future<T> runAsync<T>(Future<T> Function() body) => body();

  Future<void> seedDirect(
    String id, {
    required String title,
    int updatedAt = 100,
    bool pinned = false,
    bool archived = false,
  }) {
    return directDb.chatsDao.upsertLocalOnlyChat(
      rows: _rows(
        id,
        title: title,
        updatedAt: updatedAt,
        pinned: pinned,
        archived: archived,
      ),
    );
  }

  Future<void> seedServer(
    String id, {
    required String title,
    int updatedAt = 100,
    bool pinned = false,
    bool archived = false,
    String? owner,
  }) async {
    await serverDb.chatsDao.upsertServerChat(
      rows: _rows(
        id,
        title: title,
        updatedAt: updatedAt,
        pinned: pinned,
        archived: archived,
      ),
    );
    if (owner == null) return;
    await (serverDb.update(serverDb.chats)..where((t) => t.id.equals(id)))
        .write(ChatsCompanion(userId: Value(owner)));
  }

  List<Conversation> listed(ProviderContainer container) =>
      container.read(conversationsProvider).requireValue;

  Conversation listedFor(ProviderContainer container, String scopedId) =>
      listed(container).firstWhere(
        (conversation) => conversationMatchesScopedId(conversation, scopedId),
      );

  Future<void> waitUntil(
    FutureOr<bool> Function() condition, {
    Duration timeout = const Duration(seconds: 5),
  }) async {
    final deadline = DateTime.now().add(timeout);
    while (!(await condition())) {
      if (DateTime.now().isAfter(deadline)) fail('waitUntil timed out');
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }

  /// Completes once the chat list [container] shows passes [shows], now or
  /// in a later state.
  Future<void> listShows(
    ProviderContainer container,
    bool Function(List<Conversation> list) shows,
  ) {
    final shown = Completer<void>();
    final listening = container.listen<AsyncValue<List<Conversation>>>(
      conversationsProvider,
      (_, next) {
        final list = next.asData?.value;
        if (list != null && shows(list) && !shown.isCompleted) {
          shown.complete();
        }
      },
      fireImmediately: true,
    );
    return shown.future.whenComplete(listening.close);
  }

  group('renameDirectLocalConversation', () {
    test('writes the row, the list entry and the active chat', () async {
      final pulls = <String>[];
      final container = containerWith(pulls: pulls);
      final ref = container;

      await runAsync(() async {
        await seedDirect('chat-a', title: 'Old title');
        final projection = await container.read(conversationsProvider.future);
        expect(projection.single.title, 'Old title');
        expect(isDirectLocalConversation(projection.single), isTrue);
        container
            .read(activeConversationProvider.notifier)
            .set(
              _conversation(
                'chat-a',
                title: 'Old title',
                storage: ChatStorageKind.directLocal,
              ),
            );

        await renameDirectLocalConversation(
          ref,
          _directScoped('chat-a'),
          'New title',
        );

        final row = await directDb.chatsDao.getChat('chat-a');
        expect(row!.title, 'New title');
        // A new title adds nothing to read: the chat keeps its date.
        expect(row.updatedAt, 100);
        // Local-only envelope writes never dirty the row or enqueue sync work.
        expect(row.dirty, isFalse);
        expect(await directDb.outboxDao.pendingForChat('chat-a'), isEmpty);
        expect(listed(container).single.title, 'New title');
        expect(container.read(activeConversationProvider)!.title, 'New title');
        // The direct-local branch never asks the sync engine for a pull.
        expect(pulls, isEmpty);
      });
    });

    test('rejects a selection scoped to Open WebUI storage', () async {
      final container = containerWith(pulls: <String>[]);
      final ref = container;

      await runAsync(() async {
        await seedDirect('chat-a', title: 'Old title');
        await container.read(conversationsProvider.future);

        await expectLater(
          renameDirectLocalConversation(
            ref,
            _openWebUiScoped('chat-a'),
            'Never applied',
          ),
          throwsA(
            isA<StateError>().having(
              (error) => error.message,
              'message',
              'The selected chat is not stored on this device.',
            ),
          ),
        );

        final row = await directDb.chatsDao.getChat('chat-a');
        expect(row!.title, 'Old title');
      });
    });

    test('an unscoped id is promoted to the direct-local store only', () async {
      final container = containerWith(pulls: <String>[]);
      final ref = container;

      await runAsync(() async {
        // Same raw id in both stores: the promotion must not reach the server
        // row or the Open WebUI active chat.
        await seedDirect('collision', title: 'Direct old', updatedAt: 200);
        await seedServer('collision', title: 'Server old', updatedAt: 100);
        await container.read(conversationsProvider.future);
        container
            .read(activeConversationProvider.notifier)
            .set(
              _conversation(
                'collision',
                title: 'Server old',
                storage: ChatStorageKind.openWebUi,
              ),
            );

        await renameDirectLocalConversation(ref, 'collision', 'Direct new');

        expect(
          (await directDb.chatsDao.getChat('collision'))!.title,
          'Direct new',
        );
        expect(
          (await serverDb.chatsDao.getChat('collision'))!.title,
          'Server old',
        );
        expect(
          listedFor(container, _directScoped('collision')).title,
          'Direct new',
        );
        expect(
          listedFor(container, _openWebUiScoped('collision')).title,
          'Server old',
        );
        expect(container.read(activeConversationProvider)!.title, 'Server old');
      });
    });
  });

  group('deleteDirectLocalConversation', () {
    test('drops the on-device row and leaves a colliding server row', () async {
      final container = containerWith(pulls: <String>[]);
      final ref = container;

      await runAsync(() async {
        await seedDirect('collision', title: 'Direct', updatedAt: 200);
        await seedServer('collision', title: 'Server', updatedAt: 100);
        expect(
          await container.read(conversationsProvider.future),
          hasLength(2),
        );

        await deleteDirectLocalConversation(ref, _directScoped('collision'));

        expect(await directDb.chatsDao.getChat('collision'), isNull);
        expect((await serverDb.chatsDao.getChat('collision'))!.title, 'Server');
        final remaining = listed(container);
        expect(remaining, hasLength(1));
        expect(isDirectLocalConversation(remaining.single), isFalse);
      });
    });

    test('rejects a selection scoped to Open WebUI storage', () async {
      final container = containerWith(pulls: <String>[]);
      final ref = container;

      await runAsync(() async {
        await seedDirect('chat-a', title: 'Direct');
        await container.read(conversationsProvider.future);

        await expectLater(
          deleteDirectLocalConversation(ref, _openWebUiScoped('chat-a')),
          throwsA(isA<StateError>()),
        );

        expect(await directDb.chatsDao.getChat('chat-a'), isNotNull);
        expect(listed(container), hasLength(1));
      });
    });

    test('deleting the open chat leaves it selected and rendered', () async {
      // Pinned as-is: unlike archiveConversation, the delete mutator never
      // clears activeConversationProvider or the transcript, so the deleted
      // chat stays on screen until the caller navigates away.
      final container = containerWith(pulls: <String>[]);
      final ref = container;

      await runAsync(() async {
        await seedDirect('chat-a', title: 'Direct');
        await container.read(conversationsProvider.future);
        final active = _conversation(
          'chat-a',
          title: 'Direct',
          storage: ChatStorageKind.directLocal,
          messages: [_message('m1', 'hello')],
        );
        container.read(activeConversationProvider.notifier).set(active);
        container
            .read(chatMessagesProvider.notifier)
            .setMessages(active.messages);

        await deleteDirectLocalConversation(ref, _directScoped('chat-a'));

        expect(await directDb.chatsDao.getChat('chat-a'), isNull);
        expect(listed(container), isEmpty);
        expect(container.read(activeConversationProvider)!.id, 'chat-a');
        expect(container.read(chatMessagesProvider), isNotEmpty);
      });
    });
  });

  group('deleteConversation', () {
    // A list names an on-device chat by this bare id, so a native screen over
    // Flutter deletes the open one with it. A server chat that shares the
    // raw id is another chat and stays open.
    for (final (open, closes) in [
      (ChatStorageKind.directLocal, true),
      (ChatStorageKind.openWebUi, false),
    ]) {
      final outcome = closes ? 'closes' : 'stays';
      test('an unscoped on-device id is deleted here and never sent, and '
          'the open chat (${open.name}) $outcome', () async {
        final api = _MutationApi();
        final container = containerWith(
          pulls: <String>[],
          apiOverride: apiServiceProvider.overrideWithValue(api),
        );

        await runAsync(() async {
          await seedDirect('direct-local:chat-d', title: 'Direct');
          await container.read(conversationsProvider.future);
          final shown = _conversation(
            'direct-local:chat-d',
            title: 'Open',
            storage: open,
            messages: [_message('m1', 'hello')],
          );
          container.read(activeConversationProvider.notifier).set(shown);
          container
              .read(chatMessagesProvider.notifier)
              .setMessages(shown.messages);

          await deleteConversation(container, 'direct-local:chat-d');

          expect(
            await directDb.chatsDao.getChat('direct-local:chat-d'),
            isNull,
          );
          expect(listed(container), isEmpty);
          expect(api.deleteCalls, isEmpty);
          expect(
            container.read(activeConversationProvider)?.title,
            closes ? isNull : 'Open',
          );
          expect(
            container.read(chatMessagesProvider),
            closes ? isEmpty : hasLength(1),
          );
        });
      });
    }

    // Whoever asks: the sidebar's menu by the scoped id, or a native screen
    // over Flutter through the protocol, which names the chat by its bare id.
    for (final selection in <String>['chat-s', _openWebUiScoped('chat-s')]) {
      test('an Open WebUI chat ($selection) is deleted on the server by its '
          'raw id, leaves the list, and closes when it is the open '
          'one', () async {
        final api = _MutationApi();
        final container = containerWith(
          pulls: <String>[],
          apiOverride: apiServiceProvider.overrideWithValue(api),
        );

        await runAsync(() async {
          await seedServer('chat-s', title: 'Server');
          await container.read(conversationsProvider.future);
          final open = _conversation(
            'chat-s',
            title: 'Server',
            storage: ChatStorageKind.openWebUi,
            messages: [_message('m1', 'hello')],
          );
          container.read(activeConversationProvider.notifier).set(open);
          container
              .read(chatMessagesProvider.notifier)
              .setMessages(open.messages);
          final box = container.read(attachedFilesProvider.notifier)
            ..addRemoteFile(_pdf);

          await deleteConversation(container, selection);

          expect(box.everywhere, isEmpty);
          expect(api.deleteCalls, ['chat-s']);
          expect(listed(container), isEmpty);
          await waitUntil(
            () async => await serverDb.chatsDao.getChat('chat-s') == null,
          );
          expect(container.read(activeConversationProvider), isNull);
          expect(container.read(chatMessagesProvider), isEmpty);
        });
      });
    }

    test('another chat opened while the delete ran stays open', () async {
      final api = _MutationApi()
        ..gate = Completer<void>()
        ..callStarted = Completer<void>();
      final container = containerWith(
        pulls: <String>[],
        apiOverride: apiServiceProvider.overrideWithValue(api),
      );

      await runAsync(() async {
        await seedServer('chat-s', title: 'Server');
        await container.read(conversationsProvider.future);
        container
            .read(activeConversationProvider.notifier)
            .set(_conversation('chat-s', storage: ChatStorageKind.openWebUi));
        final box = container.read(attachedFilesProvider.notifier)
          ..addRemoteFile(_pdf);

        final deleting = deleteConversation(container, 'chat-s');
        await api.callStarted!.future;
        final other = _conversation(
          'chat-t',
          storage: ChatStorageKind.openWebUi,
          messages: [_message('m2', 'still here')],
        );
        container.read(activeConversationProvider.notifier).set(other);
        container
            .read(chatMessagesProvider.notifier)
            .setMessages(other.messages);
        api.gate!.complete();
        await deleting;

        // The files left in the deleted one are gone with it.
        expect(box.everywhere, isEmpty);
        expect(container.read(activeConversationProvider)?.id, 'chat-t');
        expect(container.read(chatMessagesProvider), hasLength(1));
      });
    });

    for (final (shape, signedIn, reviewer) in [
      ('no account', false, false),
      ('reviewer demo', true, true),
    ]) {
      test('another chat opened while the default resolved keeps its model '
          '($shape)', () async {
        final models = _GatedModels();
        final container = containerWith(
          pulls: <String>[],
          signedIn: signedIn,
          reviewer: reviewer,
          extraOverrides: [
            modelsProvider.overrideWith(() => models),
            optimizedStorageServiceProvider.overrideWithValue(_Storage()),
            appSettingsProvider.overrideWithValue(
              const AppSettings(defaultModel: ''),
            ),
            preferredBackendProvider.overrideWith(_UnsetBackend.new),
            hermesConfigProvider.overrideWith(_NoHermes.new),
            isAuthLoadingProvider2.overrideWithValue(false),
            authStatusProvider.overrideWithValue(
              signedIn ? AuthStatus.authenticated : AuthStatus.unauthenticated,
            ),
          ],
        );
        final restoring = Completer<void>();
        container.listen(defaultModelRestoreGuardProvider, (_, next) {
          if (next != null && !restoring.isCompleted) restoring.complete();
        });

        await runAsync(() async {
          await seedDirect('chat-a', title: 'Direct');
          await container.read(conversationsProvider.future);
          container.read(selectedModelProvider.notifier).set(_shownModel);
          container
              .read(activeConversationProvider.notifier)
              .set(
                _conversation('chat-a', storage: ChatStorageKind.directLocal),
              );

          await deleteConversation(container, _directScoped('chat-a'));
          await restoring.future;
          await models.asked.future;
          container
              .read(activeConversationProvider.notifier)
              .set(
                _conversation('chat-b', storage: ChatStorageKind.directLocal),
              );
          models.gate.complete();
          await container.read(defaultModelProvider.future);

          expect(container.read(activeConversationProvider)?.id, 'chat-b');
          expect(container.read(selectedModelProvider)?.id, _shownModel.id);
        });
      });
    }

    test('a refused server delete keeps the chat listed', () async {
      final api = _MutationApi()..failure = Exception('offline');
      final container = containerWith(
        pulls: <String>[],
        apiOverride: apiServiceProvider.overrideWithValue(api),
      );

      await runAsync(() async {
        await seedServer('chat-s', title: 'Server');
        await container.read(conversationsProvider.future);

        await expectLater(
          deleteConversation(container, 'chat-s'),
          throwsA(isA<Exception>()),
        );

        expect(listed(container), hasLength(1));
        expect(await serverDb.chatsDao.getChat('chat-s'), isNotNull);
      });
    });
  });

  group('pinConversation', () {
    test('pins an on-device chat locally and never calls the API', () async {
      final pulls = <String>[];
      final api = _MutationApi();
      final container = containerWith(
        pulls: pulls,
        apiOverride: apiServiceProvider.overrideWithValue(api),
      );
      final ref = container;

      await runAsync(() async {
        await seedDirect('chat-a', title: 'Direct');
        await container.read(conversationsProvider.future);
        container
            .read(activeConversationProvider.notifier)
            .set(
              _conversation(
                'chat-a',
                title: 'Direct',
                storage: ChatStorageKind.directLocal,
              ),
            );

        await pinConversation(ref, _directScoped('chat-a'), true);

        expect((await directDb.chatsDao.getChat('chat-a'))!.pinned, isTrue);
        expect(await directDb.outboxDao.pendingForChat('chat-a'), isEmpty);
        expect(listed(container).single.pinned, isTrue);
        expect(container.read(activeConversationProvider)!.pinned, isTrue);
        expect(api.pinCalls, isEmpty);
        // The direct-local branch returns before refreshConversationsCache.
        expect(pulls, isEmpty);
      });
    });

    test('an unscoped id still takes the local branch when the only '
        'listed row is on-device', () async {
      final api = _MutationApi();
      final container = containerWith(
        pulls: <String>[],
        apiOverride: apiServiceProvider.overrideWithValue(api),
      );
      final ref = container;

      await runAsync(() async {
        await seedDirect('chat-a', title: 'Direct');
        await container.read(conversationsProvider.future);

        // Storage is inferred from the listed conversation, not the id.
        await pinConversation(ref, 'chat-a', true);

        expect((await directDb.chatsDao.getChat('chat-a'))!.pinned, isTrue);
        expect(listed(container).single.pinned, isTrue);
        expect(api.pinCalls, isEmpty);
      });
    });

    test('pins an Open WebUI chat at once, and queues it for the server', () async {
      final pulls = <String>[];
      final api = _MutationApi();
      final container = containerWith(
        pulls: pulls,
        apiOverride: apiServiceProvider.overrideWithValue(api),
      );
      final ref = container;

      await runAsync(() async {
        await seedServer('chat-s', title: 'Server');
        await container.read(conversationsProvider.future);
        container
            .read(activeConversationProvider.notifier)
            .set(
              _conversation(
                'chat-s',
                title: 'Server',
                storage: ChatStorageKind.openWebUi,
              ),
            );

        await pinConversation(ref, _openWebUiScoped('chat-s'), true);

        expect(api.pinCalls, isEmpty);
        expect(
          (await serverDb.outboxDao.pendingChatEdits('chat-s')).pin,
          isTrue,
        );
        expect(listed(container).single.pinned, isTrue);
        expect(container.read(activeConversationProvider)!.pinned, isTrue);
        expect(pulls, isEmpty);
        expect((await serverDb.chatsDao.getChat('chat-s'))!.pinned, isTrue);
      });
    });

    test('throws when no API service is available', () async {
      final container = containerWith(pulls: <String>[]);
      final ref = container;

      await runAsync(() async {
        await seedServer('chat-s', title: 'Server');
        await container.read(conversationsProvider.future);

        await expectLater(
          pinConversation(ref, _openWebUiScoped('chat-s'), true),
          throwsA(isA<OpenWebUiNotConnectedException>()),
        );
        expect(listed(container).single.pinned, isFalse);
      });
    });
  });

  group('markConversationRead', () {
    final readAt = DateTime.fromMillisecondsSinceEpoch(500 * 1000);

    /// A container whose Open WebUI chats are kept in [store], holding the
    /// read chat `chat-s`.
    Future<ProviderContainer> readingFrom(AppDatabase store) async {
      addTearDown(store.close);
      await store.chatsDao.upsertServerChat(
        rows: _rows('chat-s', title: 'Server', updatedAt: 100),
      );
      final container = containerWith(
        pulls: <String>[],
        storageOverrides: openWebUiStorageOpenOverrides(database: store),
      );
      await container.read(conversationsProvider.future);
      return container;
    }

    test('a repeated read completes only once the read before it is '
        'stored', () async {
      final marks = _HeldReadMarks();
      final container = await readingFrom(
        AppDatabase(NativeDatabase.memory().interceptWith(marks)),
      );
      final held = marks.hold = Completer<void>();
      final notifier = container.read(conversationsProvider.notifier);

      final first = notifier.markConversationRead(
        _openWebUiScoped('chat-s'),
        readAt,
      );
      var repeatedDone = false;
      final repeated = notifier
          .markConversationRead(_openWebUiScoped('chat-s'), readAt)
          .whenComplete(() => repeatedDone = true);
      await marks.reached.future;
      expect(repeatedDone, isFalse);

      held.complete();
      await first;
      await repeated;
      expect(repeatedDone, isTrue);
    });

    test('a repeated read waits only for its own database\'s write, never '
        'that of another holding the same chat id', () async {
      await seedDirect('chat-s', title: 'On this device');
      final container = await readingFrom(
        AppDatabase(NativeDatabase.memory().interceptWith(_FailingReadMarks())),
      );
      expect(
        await markConversationRead(
          container,
          _directScoped('chat-s'),
          readAt: readAt,
        ),
        isTrue,
      );

      // The server chat's write fails while the on-device chat is read
      // again: that read is its own, stored already.
      final server = markConversationRead(
        container,
        _openWebUiScoped('chat-s'),
        readAt: readAt,
      );
      final device = markConversationRead(
        container,
        _directScoped('chat-s'),
        readAt: readAt,
      );
      expect(await server, isFalse);
      expect(await device, isTrue);
    });

    test('a read whose write failed is written again when it is asked '
        'again, and the list goes back to the read last stored', () async {
      final marks = _FailingReadMarks(fails: 0);
      final store = AppDatabase(NativeDatabase.memory().interceptWith(marks));
      final container = await readingFrom(store);
      final chat = _openWebUiScoped('chat-s');
      DateTime at(int seconds) =>
          DateTime.fromMillisecondsSinceEpoch(seconds * 1000);
      expect(
        await markConversationRead(container, chat, readAt: at(300)),
        isTrue,
      );

      // Two reads overlap, and neither is stored.
      marks.fails = 2;
      final first = markConversationRead(container, chat, readAt: at(400));
      final second = markConversationRead(container, chat, readAt: at(500));
      expect(await first, isFalse);
      expect(await second, isFalse);
      expect(listedFor(container, chat).lastReadAt, at(300));

      expect(
        await markConversationRead(container, chat, readAt: at(400)),
        isTrue,
      );
      expect((await store.chatsDao.getChat('chat-s'))!.lastReadAt, 400);
    });

    test('a failed write goes back to the newest read the database holds, '
        'one stored while it was being written included', () async {
      final marks = _HeldReadMarks()..fails = true;
      final store = AppDatabase(NativeDatabase.memory().interceptWith(marks));
      final container = await readingFrom(store);
      final chat = _openWebUiScoped('chat-s');
      DateTime at(int seconds) =>
          DateTime.fromMillisecondsSinceEpoch(seconds * 1000);
      expect(
        await markConversationRead(container, chat, readAt: at(300)),
        isTrue,
      );
      final held = marks.hold = Completer<void>();

      final first = markConversationRead(container, chat, readAt: at(400));
      await marks.reached.future;
      // Meanwhile the database stores a newer read (an own push landing),
      // and the list shows it.
      final shown = Completer<void>();
      final listening = container.listen(conversationsProvider, (_, next) {
        final listed = next.asData?.value.where((c) => c.id == 'chat-s');
        if (listed?.single.lastReadAt == at(600) && !shown.isCompleted) {
          shown.complete();
        }
      });
      addTearDown(listening.close);
      await store.chatsDao.keepReadThroughOwnPush('chat-s', 600);
      await shown.future;
      final second = markConversationRead(container, chat, readAt: at(700));
      held.complete();

      expect(await first, isFalse);
      expect(await second, isFalse);
      expect(listedFor(container, chat).lastReadAt, at(600));
    });

    test('a failed write goes back only in its own account\'s list, never '
        'in that of an account switched to that holds the same chat, read '
        'at the same time', () async {
      final marks = _HeldReadMarks()..fails = true;
      final store = AppDatabase(NativeDatabase.memory().interceptWith(marks));
      addTearDown(store.close);
      await store.chatsDao.upsertServerChat(
        rows: _rows('chat-s', title: 'Server', updatedAt: 100),
      );
      final otherDb = AppDatabase(NativeDatabase.memory());
      addTearDown(otherDb.close);
      await otherDb.chatsDao.upsertServerChat(
        rows: _rows('chat-s', title: 'Other account', updatedAt: 100),
        listLastReadAt: 500,
      );
      final container = containerWith(
        pulls: <String>[],
        storageOverrides: [
          openWebUiDatabaseAccessProvider.overrideWith(_OpenDatabaseAccess.new),
          _activeDatabaseProvider.overrideWith(() => _ActiveDatabase(store)),
          appDatabaseProvider.overrideWith(
            (ref) => ref.watch(_activeDatabaseProvider),
          ),
        ],
      );
      await container.read(conversationsProvider.future);
      final chat = _openWebUiScoped('chat-s');
      final held = marks.hold = Completer<void>();

      final reading = markConversationRead(container, chat, readAt: readAt);
      await marks.reached.future;
      container.read(_activeDatabaseProvider.notifier).set(otherDb);
      await container.read(conversationsProvider.future);
      expect(listedFor(container, chat).title, 'Other account');
      held.complete();

      expect(await reading, isFalse);
      expect(listedFor(container, chat).lastReadAt, readAt);
    });

    // A push of this device's left the server's copy of `chat-s`, read here
    // at 100, dated 160 and holding text not stored here.
    for (final (clock, seconds) in [
      ('', 500),
      (' by a clock behind the server\'s', 99),
    ]) {
      test('the user\'s own Mark as Read$clock ends the hold on a chat held '
          'unread for the server\'s text, which a read made on leaving it '
          'keeps; that text stored later leaves the chat read', () async {
        final store = AppDatabase(NativeDatabase.memory());
        final container = await readingFrom(store);
        final chat = _openWebUiScoped('chat-s');
        final at = DateTime.fromMillisecondsSinceEpoch(seconds * 1000);
        final held = Completer<void>();
        final listening = container.listen(conversationsProvider, (_, next) {
          final listed = next.asData?.value.where((c) => c.id == 'chat-s');
          if (listed?.single.lastReadAt ==
                  DateTime.fromMillisecondsSinceEpoch(99 * 1000) &&
              !held.isCompleted) {
            held.complete();
          }
        });
        addTearDown(listening.close);
        await store.chatsDao.setLastReadAt('chat-s', 100);
        await store.chatsDao.holdUnreadUntilPulled('chat-s', 160);
        await held.future;

        expect(await markConversationRead(container, chat, readAt: at), isTrue);
        expect((await store.chatsDao.getChat('chat-s'))!.heldUnread, isTrue);
        // The list shows the hold again, not the read it showed at once.
        await listShows(
          container,
          (_) =>
              listedFor(container, chat).lastReadAt ==
              DateTime.fromMillisecondsSinceEpoch(99 * 1000),
        );

        expect(
          await markConversationRead(
            container,
            chat,
            readAt: at,
            explicit: true,
          ),
          isTrue,
        );
        expect((await store.chatsDao.getChat('chat-s'))!.heldUnread, isFalse);
        expect(
          (await store.chatsDao.getChatMeta('chat-s'))!.heldTextUnstored,
          isFalse,
        );

        await store.chatsDao.upsertServerChat(
          rows: _rows('chat-s', title: 'Server', updatedAt: 160),
        );
        final stored = (await store.chatsDao.getChat('chat-s'))!;
        expect(stored.updatedAt, 160);
        expect(stored.heldUnread, isFalse);
        expect(stored.lastReadAt, greaterThanOrEqualTo(160));
      });
    }

    test('a read stays listed while the list next shows rows read before it '
        'was stored', () async {
      final marks = _HeldReadMarks();
      final container = await readingFrom(
        AppDatabase(NativeDatabase.memory().interceptWith(marks)),
      );
      final chat = _openWebUiScoped('chat-s');
      final held = marks.hold = Completer<void>();
      addTearDown(() => held.isCompleted ? null : held.complete());

      final reading = markConversationRead(container, chat, readAt: readAt);
      await marks.reached.future;
      // An on-device chat changes: the list shows both stores again, the
      // account's rows as last read, before this read.
      await seedDirect('chat-d', title: 'On this device');
      await listShows(container, (list) => list.any((c) => c.id == 'chat-d'));
      expect(listedFor(container, chat).lastReadAt, readAt);

      held.complete();
      expect(await reading, isTrue);
      expect(listedFor(container, chat).lastReadAt, readAt);
    });

    test('a read stays listed when a later read of the chat fails, while '
        'the list next shows rows read before both', () async {
      final list = _HeldChatList();
      final marks = _HeldReadMarks();
      final container = await readingFrom(
        AppDatabase(
          NativeDatabase.memory().interceptWith(list).interceptWith(marks),
        ),
      );
      final chat = _openWebUiScoped('chat-s');
      DateTime at(int seconds) =>
          DateTime.fromMillisecondsSinceEpoch(seconds * 1000);
      final listHeld = list.hold = Completer<void>();
      addTearDown(() => listHeld.isCompleted ? null : listHeld.complete());

      expect(
        await markConversationRead(container, chat, readAt: at(300)),
        isTrue,
      );
      final failing = marks.hold = Completer<void>();
      marks.fails = true;
      final later = markConversationRead(container, chat, readAt: at(400));
      await marks.reached.future;
      failing.complete();
      expect(await later, isFalse);
      // An on-device chat changes: the list shows both stores again, the
      // account's rows as last read, before either read.
      await seedDirect('chat-d', title: 'On this device');
      await listShows(container, (list) => list.any((c) => c.id == 'chat-d'));
      expect(listedFor(container, chat).lastReadAt, at(300));
    });

    test('a read no later than the one shown reports the write that stores '
        'that one, not a Mark as Read made since that left the list as it '
        'was', () async {
      final marks = _FailingReadMarks(fails: 0);
      final store = AppDatabase(NativeDatabase.memory().interceptWith(marks));
      final container = await readingFrom(store);
      final chat = _openWebUiScoped('chat-s');
      DateTime at(int seconds) =>
          DateTime.fromMillisecondsSinceEpoch(seconds * 1000);
      expect(
        await markConversationRead(container, chat, readAt: at(100)),
        isTrue,
      );

      marks.fails = 1;
      final shown = markConversationRead(container, chat, readAt: at(500));
      final marked = markConversationRead(
        container,
        chat,
        readAt: at(99),
        explicit: true,
      );
      final skipped = markConversationRead(container, chat, readAt: at(500));
      expect(await shown, isFalse);
      expect(await marked, isTrue);
      expect(await skipped, isFalse);
    });

    test('a read with no database to store it in is not stored', () async {
      final container = containerWith(
        pulls: <String>[],
        storageOverrides: [appDatabaseProvider.overrideWith((ref) => null)],
      );

      expect(
        await markConversationRead(container, _openWebUiScoped('chat-s')),
        isFalse,
      );
    });

    test('a read whose database cannot be read never escapes as an error, '
        'so a caller may leave it unawaited', () async {
      final container = containerWith(
        pulls: <String>[],
        storageOverrides: [
          appDatabaseProvider.overrideWith(
            (ref) => throw StateError('the chats are locked'),
          ),
        ],
      );

      await expectLater(
        markConversationRead(container, _openWebUiScoped('chat-s')),
        completion(isFalse),
      );
    });
  });

  group('markConversationUnread', () {
    int? listedReadSeconds(ProviderContainer container, String scopedId) {
      final readAt = listedFor(container, scopedId).lastReadAt;
      return readAt == null ? null : readAt.millisecondsSinceEpoch ~/ 1000;
    }

    Future<int?> storedReadAt(String id) async =>
        (await serverDb.chatsDao.getChat(id))!.lastReadAt;

    Future<ProviderContainer> readServerChat(_MutationApi api) async {
      final container = containerWith(
        pulls: <String>[],
        apiOverride: apiServiceProvider.overrideWithValue(api),
      );
      await seedServer('chat-s', title: 'Server');
      await serverDb.chatsDao.setLastReadAt('chat-s', 200);
      await container.read(conversationsProvider.future);
      await waitUntil(
        () => listedReadSeconds(container, _openWebUiScoped('chat-s')) == 200,
      );
      return container;
    }

    test('shows the chat unread and stores the server unread', () async {
      final api = _MutationApi();
      final container = await readServerChat(api);

      await markConversationUnread(container, _openWebUiScoped('chat-s'));

      expect(api.unreadCalls, ['chat-s']);
      expect(await storedReadAt('chat-s'), 0);
      expect(listedReadSeconds(container, _openWebUiScoped('chat-s')), 0);
    });

    test('stays unread while the list next shows rows read before the '
        'mark', () async {
      final list = _HeldChatList();
      final store = AppDatabase(NativeDatabase.memory().interceptWith(list));
      addTearDown(store.close);
      await store.chatsDao.upsertServerChat(
        rows: _rows('chat-s', title: 'Server', updatedAt: 100),
      );
      await store.chatsDao.setLastReadAt('chat-s', 200);
      final container = containerWith(
        pulls: <String>[],
        apiOverride: apiServiceProvider.overrideWithValue(_MutationApi()),
        storageOverrides: openWebUiStorageOpenOverrides(database: store),
      );
      await container.read(conversationsProvider.future);
      final chat = _openWebUiScoped('chat-s');
      await listShows(
        container,
        (_) => listedReadSeconds(container, chat) == 200,
      );
      final held = list.hold = Completer<void>();
      addTearDown(() => held.isCompleted ? null : held.complete());

      await markConversationUnread(container, chat);
      // On-device chats change, twice: each time the list shows both stores
      // again, the account's rows as last read, before the mark.
      await seedDirect('chat-d', title: 'On this device');
      await listShows(container, (list) => list.any((c) => c.id == 'chat-d'));
      expect(listedReadSeconds(container, chat), 0);
      await seedDirect('chat-e', title: 'Also on this device');
      await listShows(container, (list) => list.any((c) => c.id == 'chat-e'));
      expect(listedReadSeconds(container, chat), 0);

      held.complete();
      expect((await store.chatsDao.getChat('chat-s'))!.lastReadAt, 0);
    });

    test('shows an unread from elsewhere stored after a read here, once the '
        'list reads them both', () async {
      final list = _HeldChatList();
      final store = AppDatabase(NativeDatabase.memory().interceptWith(list));
      addTearDown(store.close);
      await store.chatsDao.upsertServerChat(
        rows: _rows('chat-s', title: 'Server', updatedAt: 100),
      );
      final container = containerWith(
        pulls: <String>[],
        apiOverride: apiServiceProvider.overrideWithValue(_MutationApi()),
        storageOverrides: openWebUiStorageOpenOverrides(database: store),
      );
      await container.read(conversationsProvider.future);
      final chat = _openWebUiScoped('chat-s');
      await listShows(container, (list) => list.any((c) => c.id == 'chat-s'));
      final held = list.hold = Completer<void>();
      addTearDown(() => held.isCompleted ? null : held.complete());

      expect(
        await markConversationRead(
          container,
          chat,
          readAt: DateTime.fromMillisecondsSinceEpoch(300 * 1000),
        ),
        isTrue,
      );
      // Another device marks the chat unread, and a pull stores that before
      // the list reads the chats again.
      expect(
        await store.chatsDao.applyListedLastReadAt(
          'chat-s',
          0,
          since: store.chatsDao.localReadStateClock,
        ),
        isTrue,
      );
      held.complete();
      await listShows(
        container,
        (_) => listedReadSeconds(container, chat) == 0,
      );
    });

    test('a refused Mark as Unread leaves a read made while it was sent '
        'listed', () async {
      final list = _HeldChatList();
      final store = AppDatabase(NativeDatabase.memory().interceptWith(list));
      addTearDown(store.close);
      await store.chatsDao.upsertServerChat(
        rows: _rows('chat-s', title: 'Server', updatedAt: 100),
      );
      await store.chatsDao.setLastReadAt('chat-s', 200);
      final api = _MutationApi()
        ..gate = Completer<void>()
        ..callStarted = Completer<void>()
        ..failure = Exception('refused');
      final container = containerWith(
        pulls: <String>[],
        apiOverride: apiServiceProvider.overrideWithValue(api),
        storageOverrides: openWebUiStorageOpenOverrides(database: store),
      );
      await container.read(conversationsProvider.future);
      final chat = _openWebUiScoped('chat-s');
      await listShows(
        container,
        (_) => listedReadSeconds(container, chat) == 200,
      );

      final marking = markConversationUnread(container, chat);
      await api.callStarted!.future;
      await listShows(
        container,
        (_) => listedReadSeconds(container, chat) == 0,
      );
      final held = list.hold = Completer<void>();
      addTearDown(() => held.isCompleted ? null : held.complete());
      // The chat is read again while the mark is on its way; then the server
      // refuses the mark.
      expect(
        await markConversationRead(
          container,
          chat,
          readAt: DateTime.fromMillisecondsSinceEpoch(300 * 1000),
        ),
        isTrue,
      );
      api.gate!.complete();
      await expectLater(marking, throwsA(isA<Exception>()));
      // An on-device chat changes: the list shows both stores again, the
      // account's rows as last read, while the mark was shown.
      await seedDirect('chat-d', title: 'On this device');
      await listShows(container, (list) => list.any((c) => c.id == 'chat-d'));
      expect(listedReadSeconds(container, chat), 300);

      held.complete();
      expect((await store.chatsDao.getChat('chat-s'))!.lastReadAt, 300);
    });

    test('a refused Mark as Unread stays gone when a read made while it was '
        'sent fails too', () async {
      final list = _HeldChatList();
      final marks = _HeldReadMarks();
      final store = AppDatabase(
        NativeDatabase.memory().interceptWith(list).interceptWith(marks),
      );
      addTearDown(store.close);
      await store.chatsDao.upsertServerChat(
        rows: _rows('chat-s', title: 'Server', updatedAt: 100),
      );
      await store.chatsDao.setLastReadAt('chat-s', 200);
      final api = _MutationApi()
        ..gate = Completer<void>()
        ..callStarted = Completer<void>()
        ..failure = Exception('refused');
      final container = containerWith(
        pulls: <String>[],
        apiOverride: apiServiceProvider.overrideWithValue(api),
        storageOverrides: openWebUiStorageOpenOverrides(database: store),
      );
      await container.read(conversationsProvider.future);
      final chat = _openWebUiScoped('chat-s');
      await listShows(
        container,
        (_) => listedReadSeconds(container, chat) == 200,
      );
      final listHeld = list.hold = Completer<void>();
      addTearDown(() => listHeld.isCompleted ? null : listHeld.complete());

      final marking = markConversationUnread(container, chat);
      await api.callStarted!.future;
      // The chat is read again while the mark is on its way; that read's
      // write waits, then fails after the server refuses the mark.
      final failing = marks.hold = Completer<void>();
      marks.fails = true;
      final reading = markConversationRead(
        container,
        chat,
        readAt: DateTime.fromMillisecondsSinceEpoch(300 * 1000),
      );
      await marks.reached.future;
      api.gate!.complete();
      await expectLater(marking, throwsA(isA<Exception>()));
      failing.complete();
      expect(await reading, isFalse);
      // An on-device chat changes: the list shows both stores again, the
      // account's rows as last read, before the mark.
      await seedDirect('chat-d', title: 'On this device');
      await listShows(container, (list) => list.any((c) => c.id == 'chat-d'));
      expect(listedReadSeconds(container, chat), 200);
      expect((await store.chatsDao.getChat('chat-s'))!.lastReadAt, 200);
    });

    test('a read stays listed when a Mark as Unread after it is refused, '
        'while the list next shows rows read before both', () async {
      final list = _HeldChatList();
      final store = AppDatabase(NativeDatabase.memory().interceptWith(list));
      addTearDown(store.close);
      await store.chatsDao.upsertServerChat(
        rows: _rows('chat-s', title: 'Server', updatedAt: 100),
      );
      await store.chatsDao.setLastReadAt('chat-s', 200);
      final api = _MutationApi()..failure = Exception('refused');
      final container = containerWith(
        pulls: <String>[],
        apiOverride: apiServiceProvider.overrideWithValue(api),
        storageOverrides: openWebUiStorageOpenOverrides(database: store),
      );
      await container.read(conversationsProvider.future);
      final chat = _openWebUiScoped('chat-s');
      await listShows(
        container,
        (_) => listedReadSeconds(container, chat) == 200,
      );
      final listHeld = list.hold = Completer<void>();
      addTearDown(() => listHeld.isCompleted ? null : listHeld.complete());

      expect(
        await markConversationRead(
          container,
          chat,
          readAt: DateTime.fromMillisecondsSinceEpoch(300 * 1000),
        ),
        isTrue,
      );
      await expectLater(
        markConversationUnread(container, chat),
        throwsA(isA<Exception>()),
      );
      expect((await store.chatsDao.getChat('chat-s'))!.lastReadAt, 300);
      // An on-device chat changes: the list shows both stores again, the
      // account's rows as last read, before the read.
      await seedDirect('chat-d', title: 'On this device');
      await listShows(container, (list) => list.any((c) => c.id == 'chat-d'));
      expect(listedReadSeconds(container, chat), 300);
    });

    test('a refused request restores the earlier read time', () async {
      final api = _MutationApi()..failure = Exception('offline');
      final container = await readServerChat(api);

      await expectLater(
        markConversationUnread(container, _openWebUiScoped('chat-s')),
        throwsException,
      );

      expect(await storedReadAt('chat-s'), 200);
      await waitUntil(
        () => listedReadSeconds(container, _openWebUiScoped('chat-s')) == 200,
      );
    });

    test('a late refusal settles the account it was marked in', () async {
      // The same chat id, already unread in the account switched to.
      final otherDb = AppDatabase(NativeDatabase.memory());
      addTearDown(otherDb.close);
      await otherDb.chatsDao.upsertServerChat(
        rows: _rows('chat-s', title: 'Other account', updatedAt: 100),
        listLastReadAt: 0,
      );
      final api = _MutationApi()
        ..gate = Completer<void>()
        ..callStarted = Completer<void>();
      final container = containerWith(
        pulls: <String>[],
        apiOverride: apiServiceProvider.overrideWithValue(api),
        storageOverrides: [
          openWebUiDatabaseAccessProvider.overrideWith(_OpenDatabaseAccess.new),
          _activeDatabaseProvider.overrideWith(() => _ActiveDatabase(serverDb)),
          appDatabaseProvider.overrideWith(
            (ref) => ref.watch(_activeDatabaseProvider),
          ),
        ],
      );
      await seedServer('chat-s', title: 'Server');
      await serverDb.chatsDao.setLastReadAt('chat-s', 200);
      await container.read(conversationsProvider.future);

      final marking = markConversationUnread(
        container,
        _openWebUiScoped('chat-s'),
      );
      await api.callStarted!.future;
      container.read(_activeDatabaseProvider.notifier).set(otherDb);
      api.failure = Exception('offline');
      api.gate!.complete();

      await expectLater(marking, throwsException);
      expect(await storedReadAt('chat-s'), 200);
      expect((await otherDb.chatsDao.getChat('chat-s'))!.lastReadAt, 0);
    });

    test('a refusal after switching accounts still reaches the account '
        'the chat was marked in', () async {
      final tempDir = Directory.systemTemp.createTempSync('conduit_unread');
      final manager = DatabaseManager(
        databaseDirectory: () async => tempDir,
        openDatabase: (fileName) => AppDatabase(
          NativeDatabase(File('${tempDir.path}/$fileName.sqlite')),
        ),
      );
      addTearDown(() async {
        await manager.closeActive();
        tempDir.deleteSync(recursive: true);
      });
      final accountA = manager.openForServerId('account-a');
      await accountA.chatsDao.upsertServerChat(
        rows: _rows('chat-s', title: 'Server', updatedAt: 100),
        listLastReadAt: 200,
      );
      final api = _MutationApi()
        ..gate = Completer<void>()
        ..callStarted = Completer<void>();
      final container = containerWith(
        pulls: <String>[],
        apiOverride: apiServiceProvider.overrideWithValue(api),
        storageOverrides: [
          openWebUiDatabaseAccessProvider.overrideWith(_OpenDatabaseAccess.new),
          appDatabaseProvider.overrideWithValue(accountA),
          databaseManagerProvider.overrideWithValue(manager),
        ],
      );
      await container.read(conversationsProvider.future);

      final marking = markConversationUnread(
        container,
        _openWebUiScoped('chat-s'),
      );
      await api.callStarted!.future;
      // Signing in to another account retires account A's database.
      manager.openForServerId('account-b');
      api.failure = Exception('offline');
      api.gate!.complete();
      await expectLater(marking, throwsException);

      late AppDatabase reopened;
      await waitUntil(() {
        try {
          reopened = manager.openForServerId('account-a');
          return true;
        } on StateError {
          return false;
        }
      });
      expect((await reopened.chatsDao.getChat('chat-s'))!.lastReadAt, 200);
    });

    test('settles the mark once the server took it', () async {
      final api = _MutationApi();
      final container = await readServerChat(api);

      await markConversationUnread(container, _openWebUiScoped('chat-s'));

      expect(api.unreadCalls, ['chat-s']);
      expect(await storedReadAt('chat-s'), 0);
      // Settled, so a list requested from now on applies again.
      final since = serverDb.chatsDao.localReadStateClock;
      expect(
        await serverDb.chatsDao.applyListedLastReadAt(
          'chat-s',
          500,
          since: since,
        ),
        isTrue,
      );
    });

    test('updates the drawer listing of the chat\'s folder', () async {
      final api = _MutationApi();
      final container = containerWith(
        pulls: <String>[],
        apiOverride: apiServiceProvider.overrideWithValue(api),
      );
      await serverDb.chatsDao.upsertServerChat(
        rows: _rows('chat-f', title: 'Filed', updatedAt: 100, folderId: 'f-1'),
        listLastReadAt: 200,
      );
      await container.read(conversationsProvider.future);
      final folder = folderConversationSummariesProvider('f-1');
      final subscription = container.listen(folder, (_, _) {});
      addTearDown(subscription.close);
      // Every other input of the listing settles first, so only the unread
      // write can make it read the database again.
      final foldersSubscription = container.listen(foldersProvider, (_, _) {});
      addTearDown(foldersSubscription.close);
      await container.read(foldersProvider.future);
      await pumpEventQueue();
      Future<int?> folderReadMs() async => (await container.read(
        folder.future,
      )).single.lastReadAt?.millisecondsSinceEpoch;
      expect(await folderReadMs(), 200 * 1000);

      await markConversationUnread(container, _openWebUiScoped('chat-f'));

      await waitUntil(() async => await folderReadMs() == 0);
    });

    test('a refused request keeps a read made while it was in flight', () async {
      final api = _MutationApi()
        ..gate = Completer<void>()
        ..callStarted = Completer<void>();
      final container = await readServerChat(api);

      final marking = markConversationUnread(
        container,
        _openWebUiScoped('chat-s'),
      );
      await api.callStarted!.future;
      expect(await storedReadAt('chat-s'), 0);
      await serverDb.chatsDao.setLastReadAt('chat-s', 300);
      api.failure = Exception('offline');
      api.gate!.complete();

      await expectLater(marking, throwsException);
      expect(await storedReadAt('chat-s'), 300);
    });

    test('rejects an on-device chat without calling the API', () async {
      final api = _MutationApi();
      final container = containerWith(
        pulls: <String>[],
        apiOverride: apiServiceProvider.overrideWithValue(api),
      );
      await seedDirect('chat-a', title: 'Direct');
      await container.read(conversationsProvider.future);

      await expectLater(
        markConversationUnread(container, _directScoped('chat-a')),
        throwsStateError,
      );
      expect(api.unreadCalls, isEmpty);
    });
  });

  group('markAllConversationsRead', () {
    Future<int?> storedReadAt(AppDatabase db, String id) async =>
        (await db.chatsDao.getChat(id))!.lastReadAt;

    final signedIn = currentUserProvider2.overrideWithValue(
      const User(
        id: 'me',
        username: 'me',
        email: 'me@example.test',
        role: 'user',
      ),
    );

    test('with no signed-in user known yet, nothing is sent and nothing is '
        'marked', () async {
      final api = _MutationApi();
      final container = containerWith(
        pulls: <String>[],
        apiOverride: apiServiceProvider.overrideWithValue(api),
      );
      await seedServer('dated', title: 'Dated', updatedAt: 100);

      await check(markAllConversationsRead(container)).throws<StateError>();
      check(api.markAllReadCalls).equals(0);
      check(await storedReadAt(serverDb, 'dated')).isNull();
    });

    test("with LibreChat in charge, its chats here alone, and nothing sent "
        'to Open WebUI', () async {
      final api = _MutationApi();
      final libreChat = AppDatabase(NativeDatabase.memory());
      addTearDown(libreChat.close);
      await libreChat.chatsDao.upsertServerChat(
        rows: _rows('lc', title: 'LibreChat', updatedAt: 80),
      );
      final container = containerWith(
        pulls: <String>[],
        apiOverride: apiServiceProvider.overrideWithValue(api),
        extraOverrides: [
          primaryAccountKindProvider.overrideWithValue(
            PrimaryAccountKind.libreChat,
          ),
          libreChatDatabaseProvider.overrideWithValue(libreChat),
        ],
      );
      await seedServer('dated', title: 'Dated', updatedAt: 100);

      await markAllConversationsRead(container);

      check(api.markAllReadCalls).equals(0);
      check(await storedReadAt(libreChat, 'lc')).equals(80);
      check(await storedReadAt(serverDb, 'dated')).isNull();
    });
    test("reads the account's active chats after the server has, as the "
        'server reads them', () async {
      final api = _MutationApi();
      final container = containerWith(
        pulls: <String>[],
        apiOverride: apiServiceProvider.overrideWithValue(api),
        extraOverrides: [signedIn],
      );
      await seedServer('dated', title: 'Dated', updatedAt: 100);
      await seedServer('old', title: 'Old', updatedAt: 90, archived: true);
      await seedDirect('device', title: 'On this device');

      await listShows(container, (l) => l.any((c) => c.id == 'dated'));
      final all = container.read(unansweredAllReadsProvider.notifier);
      final dots = <bool>[];
      container.listen(unansweredAllReadsProvider, (_, _) {
        final list = container.read(conversationsProvider).requireValue;
        final chat = list.singleWhere((chat) => chat.id == 'dated');
        dots.add(isConversationUnread(chat) && !all.reads(chat));
      });

      await markAllConversationsRead(container);

      // At the press, and as it ends.
      check(dots).deepEquals([false, false]);

      check(api.markAllReadCalls).equals(1);
      check(await storedReadAt(serverDb, 'dated')).equals(100);
      // Open WebUI's own leaves archived chats as they were.
      check(await storedReadAt(serverDb, 'old')).isNull();
      // Only the account in charge: the on-device chats are another store.
      check(await storedReadAt(directDb, 'device')).isNull();
    });

    test('a Mark as Unread pressed while it is out reaches the server after '
        'it, so the server keeps it unread', () async {
      final api = _MutationApi()..markAllGate = Completer<void>();
      final container = containerWith(
        pulls: <String>[],
        apiOverride: apiServiceProvider.overrideWithValue(api),
        extraOverrides: [signedIn],
      );
      await seedServer('dated', title: 'Dated', updatedAt: 100);
      await listShows(container, (l) => l.any((c) => c.id == 'dated'));

      final all = markAllConversationsRead(container);
      await api.markAllArrived.future;
      final unread = markConversationUnread(
        container,
        _openWebUiScoped('dated'),
      );
      await pumpEventQueue();
      // Behind the bulk read, still out.
      check(api.serverWrites).deepEquals(['mark all']);

      api.markAllGate!.complete();
      await all;
      await unread;
      check(api.serverWrites).deepEquals(['mark all', 'unread dated']);
    });

    test("the account's client replaced while it is out: a Mark as Unread "
        'sent on the new one still reaches the server after it', () async {
      final before = _MutationApi()..markAllGate = Completer<void>();
      final after = _MutationApi();
      // As the app's provider: a renewed token builds another client.
      final container = containerWith(
        pulls: <String>[],
        apiOverride: apiServiceProvider.overrideWith(
          (ref) => ref.watch(apiAuthTokenMirrorProvider) == 'renewed'
              ? after
              : before,
        ),
        extraOverrides: [signedIn],
      );
      await seedServer('dated', title: 'Dated', updatedAt: 100);
      await listShows(container, (l) => l.any((c) => c.id == 'dated'));

      final all = markAllConversationsRead(container);
      await before.markAllArrived.future;
      container.read(apiAuthTokenMirrorProvider.notifier).set('renewed', account: null);
      check(container.read(apiServiceProvider)).identicalTo(after);
      final unread = markConversationUnread(
        container,
        _openWebUiScoped('dated'),
      );
      await pumpEventQueue();
      check(after.serverWrites, because: 'behind the bulk read').isEmpty();

      before.markAllGate!.complete();
      await all;
      await unread;
      check(after.serverWrites).deepEquals(['unread dated']);
    });

    test("the account's client retired while a Mark as Unread waits: it "
        'is sent on the client the account has when its turn comes', () async {
      final before = _MutationApi()..markAllGate = Completer<void>();
      final after = _MutationApi();
      // As the app's provider: a renewed token builds another client and
      // closes the old one to new requests.
      final container = containerWith(
        pulls: <String>[],
        apiOverride: apiServiceProvider.overrideWith((ref) {
          final api = ref.watch(apiAuthTokenMirrorProvider) == 'renewed'
              ? after
              : before;
          ref.onDispose(api.dispose);
          return api;
        }),
        extraOverrides: [signedIn],
      );
      await seedServer('dated', title: 'Dated', updatedAt: 100);
      await listShows(container, (l) => l.any((c) => c.id == 'dated'));

      final all = markAllConversationsRead(container);
      await before.markAllArrived.future;
      final unread = markConversationUnread(
        container,
        _openWebUiScoped('dated'),
      );
      await pumpEventQueue();
      container.read(apiAuthTokenMirrorProvider.notifier).set('renewed', account: null);
      check(container.read(apiServiceProvider)).identicalTo(after);
      check(before.isDisposed).isTrue();

      before.markAllGate!.complete();
      await all;
      await unread;
      check(before.serverWrites).deepEquals(['mark all']);
      check(after.serverWrites).deepEquals(['unread dated']);
    });

    test('a chat shows as read until the server has refused, with nothing '
        'stored', () async {
      final api = _MutationApi()
        ..markAllGate = Completer<void>()
        ..failure = StateError('refused');
      final container = containerWith(
        pulls: <String>[],
        apiOverride: apiServiceProvider.overrideWithValue(api),
        extraOverrides: [signedIn],
      );
      await seedServer('dated', title: 'Dated', updatedAt: 100);
      bool shownRead() => container
          .read(unansweredAllReadsProvider.notifier)
          .reads(_conversation('dated').copyWith(updatedAt: DateTime(1970)));

      final all = check(markAllConversationsRead(container)).throws<StateError>();
      await api.markAllArrived.future;
      check(shownRead()).isTrue();
      check(await storedReadAt(serverDb, 'dated')).isNull();
      api.markAllGate!.complete();
      await all;
      check(shownRead()).isFalse();
      check(await storedReadAt(serverDb, 'dated')).isNull();
    });

    test('on-device chats, with no server, are read here', () async {
      final container = containerWith(
        pulls: <String>[],
        extraOverrides: [activeServerProvider.overrideWith((ref) => null)],
      );
      await container.read(activeServerProvider.future);
      await seedDirect('device', title: 'On this device', updatedAt: 120);

      check(markAllConversationsReadOffered(container)).isTrue();
      await markAllConversationsRead(container);

      check(await storedReadAt(directDb, 'device')).equals(120);
    });
  });

  group('archiveConversation', () {
    test('archiving an on-device chat clears the active selection, '
        'its messages and the selected filters', () async {
      final pulls = <String>[];
      final api = _MutationApi();
      final container = containerWith(
        pulls: pulls,
        apiOverride: apiServiceProvider.overrideWithValue(api),
      );
      final ref = container;

      await runAsync(() async {
        await seedDirect('chat-a', title: 'Direct');
        await container.read(conversationsProvider.future);
        final active = _conversation(
          'chat-a',
          title: 'Direct',
          storage: ChatStorageKind.directLocal,
          messages: [_message('m1', 'hello')],
        );
        container.read(activeConversationProvider.notifier).set(active);
        container
            .read(chatMessagesProvider.notifier)
            .setMessages(active.messages);
        container.read(selectedFilterIdsProvider.notifier).set(['filter-a']);
        expect(container.read(chatMessagesProvider), isNotEmpty);

        await archiveConversation(ref, _directScoped('chat-a'), true);

        expect((await directDb.chatsDao.getChat('chat-a'))!.archived, isTrue);
        expect(listed(container).single.archived, isTrue);
        expect(container.read(activeConversationProvider), isNull);
        expect(container.read(chatMessagesProvider), isEmpty);
        expect(container.read(selectedFilterIdsProvider), isEmpty);
        expect(api.archiveCalls, isEmpty);
        expect(pulls, isEmpty);
      });
    });

    test('unarchiving an on-device chat keeps the active selection', () async {
      final container = containerWith(pulls: <String>[]);
      final ref = container;

      await runAsync(() async {
        await seedDirect('chat-a', title: 'Direct', archived: true);
        await container.read(conversationsProvider.future);
        final active = _conversation(
          'chat-a',
          title: 'Direct',
          storage: ChatStorageKind.directLocal,
          archived: true,
          messages: [_message('m1', 'hello')],
        );
        container.read(activeConversationProvider.notifier).set(active);
        container
            .read(chatMessagesProvider.notifier)
            .setMessages(active.messages);
        container.read(selectedFilterIdsProvider.notifier).set(['filter-a']);

        await archiveConversation(ref, _directScoped('chat-a'), false);

        expect((await directDb.chatsDao.getChat('chat-a'))!.archived, isFalse);
        expect(container.read(activeConversationProvider)!.archived, isFalse);
        expect(container.read(chatMessagesProvider), isNotEmpty);
        // Filters are only cleared when the conversation is left behind.
        expect(container.read(selectedFilterIdsProvider), ['filter-a']);
      });
    });

    test('an Open WebUI chat leaves the screen at once, and is queued for the '
        'server', () async {
      final api = _MutationApi();
      final container = containerWith(
        pulls: <String>[],
        apiOverride: apiServiceProvider.overrideWithValue(api),
      );
      await seedServer('chat-s', title: 'Server');
      await container.read(conversationsProvider.future);
      final open = _conversation(
        'chat-s',
        title: 'Server',
        storage: ChatStorageKind.openWebUi,
        messages: [_message('m1', 'hello')],
      );
      container.read(activeConversationProvider.notifier).set(open);
      container.read(chatMessagesProvider.notifier).setMessages(open.messages);
      container.read(selectedFilterIdsProvider.notifier).set(['filter-a']);

      await archiveConversation(container, _openWebUiScoped('chat-s'), true);

      expect(container.read(activeConversationProvider), isNull);
      expect(container.read(chatMessagesProvider), isEmpty);
      expect(container.read(selectedFilterIdsProvider), isEmpty);
      expect(listed(container).single.archived, isTrue);
      expect((await serverDb.chatsDao.getChat('chat-s'))!.archived, isTrue);
      expect(
        (await serverDb.outboxDao.pendingChatEdits('chat-s')).archive,
        isTrue,
      );
      expect(api.archiveCalls, isEmpty);
    });

    test('somebody else\'s chat is taken off screen once the server '
        'takes it, and refreshes', () async {
      final pulls = <String>[];
      final api = _MutationApi();
      final container = containerWith(
        pulls: pulls,
        apiOverride: apiServiceProvider.overrideWithValue(api),
      );
      final ref = container;

      await runAsync(() async {
        await seedServer('chat-s', title: 'Server', owner: 'mara');
        await container.read(conversationsProvider.future);
        final active = _conversation(
          'chat-s',
          title: 'Server',
          storage: ChatStorageKind.openWebUi,
          messages: [_message('m1', 'hello')],
        );
        container.read(activeConversationProvider.notifier).set(active);
        container
            .read(chatMessagesProvider.notifier)
            .setMessages(active.messages);
        container.read(selectedFilterIdsProvider.notifier).set(['filter-a']);
        api
          ..gate = Completer<void>()
          ..callStarted = Completer<void>();

        final pending = archiveConversation(
          ref,
          _openWebUiScoped('chat-s'),
          true,
        );
        await api.callStarted!.future.timeout(const Duration(seconds: 2));

        // Until the server answers the chat stays, picks and all: a refusal
        // has nothing to put back.
        expect(container.read(activeConversationProvider)?.id, 'chat-s');
        expect(container.read(selectedFilterIdsProvider), ['filter-a']);
        expect(listed(container).single.archived, isFalse);

        api.gate!.complete();
        await pending;

        expect(container.read(activeConversationProvider), isNull);
        expect(container.read(chatMessagesProvider), isEmpty);
        expect(container.read(selectedFilterIdsProvider), isEmpty);
        expect(api.archiveCalls, [(id: 'chat-s', value: true)]);
        expect(listed(container).single.archived, isTrue);
        expect(pulls, ['cache-refresh']);
      });
    });

    test('is left out of its folder\'s listing at once, also when the '
        'pull after it fails', () async {
      final container = containerWith(
        pulls: <String>[],
        apiOverride: apiServiceProvider.overrideWithValue(_MutationApi()),
        pullFailure: StateError('offline'),
      );
      await serverDb.chatsDao.upsertServerChat(
        rows: _rows('chat-f', title: 'Filed', updatedAt: 100, folderId: 'f-1'),
      );
      await container.read(conversationsProvider.future);
      final folder = folderConversationSummariesProvider('f-1');
      final subscription = container.listen(folder, (_, _) {});
      addTearDown(subscription.close);
      // Every other input of the listing settles first, so only the archive
      // can make it read the database again.
      final foldersSubscription = container.listen(foldersProvider, (_, _) {});
      addTearDown(foldersSubscription.close);
      await container.read(foldersProvider.future);
      await pumpEventQueue();
      expect(await container.read(folder.future), hasLength(1));

      await archiveConversation(container, _openWebUiScoped('chat-f'), true);
      await pumpEventQueue();

      expect(await container.read(folder.future), isEmpty);
    });

    test('a failing archive of somebody else\'s chat restores the active chat and '
        'the previous filters', () async {
      final pulls = <String>[];
      final api = _MutationApi()..failure = Exception('archive failed');
      final container = containerWith(
        pulls: pulls,
        apiOverride: apiServiceProvider.overrideWithValue(api),
      );
      final ref = container;

      await runAsync(() async {
        await seedServer('chat-s', title: 'Server', owner: 'mara');
        await container.read(conversationsProvider.future);
        final active = _conversation(
          'chat-s',
          title: 'Server',
          storage: ChatStorageKind.openWebUi,
          messages: [_message('m1', 'hello')],
        );
        container.read(activeConversationProvider.notifier).set(active);
        container
            .read(chatMessagesProvider.notifier)
            .setMessages(active.messages);
        container.read(selectedFilterIdsProvider.notifier).set(['filter-a']);
        // The chat's own picks, which the archive would start again.
        container.read(selectedToolIdsProvider.notifier).set(['tool-a']);
        container.read(selectedTerminalIdProvider.notifier).set('term-1');
        container.read(webSearchEnabledProvider.notifier).set(true);
        container.read(imageGenerationEnabledProvider.notifier).set(true);

        await expectLater(
          archiveConversation(ref, _openWebUiScoped('chat-s'), true),
          throwsA(isA<Exception>()),
        );

        expect(container.read(activeConversationProvider)!.id, 'chat-s');
        expect(container.read(selectedFilterIdsProvider), ['filter-a']);
        // The archive did not happen: the chat keeps them.
        expect(container.read(selectedToolIdsProvider), ['tool-a']);
        expect(container.read(selectedTerminalIdProvider), 'term-1');
        expect(container.read(webSearchEnabledProvider), isTrue);
        expect(container.read(imageGenerationEnabledProvider), isTrue);
        expect(listed(container).single.archived, isFalse);
        expect(pulls, isEmpty);
        // Restoring the selection also re-projects its transcript, which is
        // what the source comment means by "restored through the listener".
        expect(container.read(chatMessagesProvider).single.content, 'hello');
      });
    });

    test('an archive the server takes leaves the same chat opened under '
        'another sign-in meanwhile', () async {
      final pulls = <String>[];
      final api = _MutationApi();
      final epoch = NotifierProvider<_Epoch, Object>(_Epoch.new);
      final container = containerWith(
        pulls: pulls,
        apiOverride: apiServiceProvider.overrideWithValue(api),
        extraOverrides: [
          openWebUiAuthSessionEpochProvider.overrideWith(
            (ref) => ref.watch(epoch),
          ),
        ],
      );
      final ref = container;

      await runAsync(() async {
        await seedServer('chat-s', title: 'Server', owner: 'mara');
        await container.read(conversationsProvider.future);
        final shown = _conversation(
          'chat-s',
          title: 'Server',
          storage: ChatStorageKind.openWebUi,
          messages: [_message('m1', 'hello')],
        );
        container.read(activeConversationProvider.notifier).set(shown);
        api
          ..gate = Completer<void>()
          ..callStarted = Completer<void>();

        final pending = archiveConversation(
          ref,
          _openWebUiScoped('chat-s'),
          true,
        );
        await api.callStarted!.future.timeout(const Duration(seconds: 2));
        // Another sign-in begins, and the same chat is opened under it.
        container.read(epoch.notifier).rotate();
        container.read(activeConversationProvider.notifier).set(shown);
        container
            .read(chatMessagesProvider.notifier)
            .setMessages(shown.messages);
        container.read(selectedFilterIdsProvider.notifier).set(['filter-b']);

        api.gate!.complete();
        await pending;

        expect(container.read(activeConversationProvider)?.id, 'chat-s');
        expect(container.read(selectedFilterIdsProvider), ['filter-b']);
        expect(container.read(chatMessagesProvider), isNotEmpty);
      });
    });

    test('a refused archive leaves another chat opened meanwhile, and its '
        'picks, as they are', () async {
      final pulls = <String>[];
      final api = _MutationApi()..failure = Exception('archive failed');
      final container = containerWith(
        pulls: pulls,
        apiOverride: apiServiceProvider.overrideWithValue(api),
      );
      final ref = container;

      await runAsync(() async {
        await seedServer('chat-s', title: 'Server', owner: 'mara');
        await seedServer('chat-t', title: 'Other');
        await container.read(conversationsProvider.future);
        final archived = _conversation(
          'chat-s',
          title: 'Server',
          storage: ChatStorageKind.openWebUi,
          messages: [_message('m1', 'hello')],
        );
        container.read(activeConversationProvider.notifier).set(archived);
        api
          ..gate = Completer<void>()
          ..callStarted = Completer<void>();

        final pending = archiveConversation(
          ref,
          _openWebUiScoped('chat-s'),
          true,
        );
        await api.callStarted!.future.timeout(const Duration(seconds: 2));
        // The user opens another chat and picks a tool there.
        final other = _conversation(
          'chat-t',
          title: 'Other',
          storage: ChatStorageKind.openWebUi,
          messages: [_message('m2', 'there')],
        );
        clearSelectedFiltersForConversationBoundary(container);
        container.read(activeConversationProvider.notifier).set(other);
        container.read(selectedToolIdsProvider.notifier).set(['tool-t']);

        api.gate!.complete();
        await expectLater(pending, throwsA(isA<Exception>()));

        expect(container.read(activeConversationProvider)!.id, 'chat-t');
        expect(container.read(selectedToolIdsProvider), ['tool-t']);
      });
    });

    test('an archive the server takes leaves the picks of a new chat started '
        'meanwhile', () async {
      final pulls = <String>[];
      final api = _MutationApi();
      final container = containerWith(
        pulls: pulls,
        apiOverride: apiServiceProvider.overrideWithValue(api),
      );
      final ref = container;

      await runAsync(() async {
        await seedServer('chat-s', title: 'Server', owner: 'mara');
        await container.read(conversationsProvider.future);
        container
            .read(activeConversationProvider.notifier)
            .set(
              _conversation(
                'chat-s',
                title: 'Server',
                storage: ChatStorageKind.openWebUi,
                messages: [_message('m1', 'hello')],
              ),
            );
        api
          ..gate = Completer<void>()
          ..callStarted = Completer<void>();

        final pending = archiveConversation(
          ref,
          _openWebUiScoped('chat-s'),
          true,
        );
        await api.callStarted!.future.timeout(const Duration(seconds: 2));
        // The user starts a new chat, which leaves none open, and picks a
        // filter and web search for it.
        clearSelectedFiltersForConversationBoundary(container);
        container.read(activeConversationProvider.notifier).clear();
        container.read(selectedFilterIdsProvider.notifier).set(['filter-new']);
        container.read(webSearchEnabledProvider.notifier).set(true);

        api.gate!.complete();
        await pending;

        expect(container.read(activeConversationProvider), isNull);
        expect(container.read(selectedFilterIdsProvider), ['filter-new']);
        expect(container.read(webSearchEnabledProvider), isTrue);
      });
    });
  });

  group('shareConversation', () {
    test('stores the returned share id on the list row and the active '
        'chat', () async {
      final pulls = <String>[];
      final api = _MutationApi()..shareIdResult = 'share-abc';
      final container = containerWith(
        pulls: pulls,
        apiOverride: apiServiceProvider.overrideWithValue(api),
      );
      final ref = container;

      await runAsync(() async {
        await seedServer('chat-s', title: 'Server');
        await container.read(conversationsProvider.future);
        container
            .read(activeConversationProvider.notifier)
            .set(
              _conversation(
                'chat-s',
                title: 'Server',
                storage: ChatStorageKind.openWebUi,
              ),
            );

        final (:shareId, url: _) = await shareConversation(
          ref,
          _openWebUiScoped('chat-s'),
        );

        expect(shareId, 'share-abc');
        expect(api.shareCalls, ['chat-s']);
        expect(listed(container).single.shareId, 'share-abc');
        expect(
          container.read(activeConversationProvider)!.shareId,
          'share-abc',
        );
        expect(pulls, ['cache-refresh']);
      });
    });

    test('an unscoped id shares the Open WebUI chat, not a colliding '
        'on-device active one', () async {
      final api = _MutationApi()..shareIdResult = 'share-xyz';
      final container = containerWith(
        pulls: <String>[],
        apiOverride: apiServiceProvider.overrideWithValue(api),
      );
      final ref = container;

      await runAsync(() async {
        await seedDirect('collision', title: 'Direct', updatedAt: 200);
        await seedServer('collision', title: 'Server', updatedAt: 100);
        await container.read(conversationsProvider.future);
        container
            .read(activeConversationProvider.notifier)
            .set(
              _conversation(
                'collision',
                title: 'Direct',
                storage: ChatStorageKind.directLocal,
              ),
            );

        final (:shareId, url: _) = await shareConversation(ref, 'collision');

        expect(shareId, 'share-xyz');
        expect(api.shareCalls, ['collision']);
        final active = container.read(activeConversationProvider)!;
        expect(isDirectLocalConversation(active), isTrue);
        expect(active.shareId, isNull);
        expect(
          listedFor(container, _openWebUiScoped('collision')).shareId,
          'share-xyz',
        );
        expect(
          listedFor(container, _directScoped('collision')).shareId,
          isNull,
        );
      });
    });

    test('rethrows and leaves the share id unset when the API fails', () async {
      final pulls = <String>[];
      final api = _MutationApi()..failure = Exception('share failed');
      final container = containerWith(
        pulls: pulls,
        apiOverride: apiServiceProvider.overrideWithValue(api),
      );
      final ref = container;

      await runAsync(() async {
        await seedServer('chat-s', title: 'Server');
        await container.read(conversationsProvider.future);

        await expectLater(
          shareConversation(ref, _openWebUiScoped('chat-s')),
          throwsA(isA<Exception>()),
        );

        expect(listed(container).single.shareId, isNull);
        expect(pulls, isEmpty);
      });
    });
  });

  group('deleteSharedConversation', () {
    test('clears the share id from the list row and the active chat', () async {
      final pulls = <String>[];
      final api = _MutationApi();
      final container = containerWith(
        pulls: pulls,
        apiOverride: apiServiceProvider.overrideWithValue(api),
      );
      final ref = container;

      await runAsync(() async {
        await seedServer('chat-s', title: 'Server');
        await serverDb.customStatement(
          "UPDATE chats SET share_id = 'share-abc'",
        );
        await container.read(conversationsProvider.future);
        container
            .read(activeConversationProvider.notifier)
            .set(
              _conversation(
                'chat-s',
                title: 'Server',
                storage: ChatStorageKind.openWebUi,
                shareId: 'share-abc',
              ),
            );
        expect(listed(container).single.shareId, 'share-abc');

        await deleteSharedConversation(ref, _openWebUiScoped('chat-s'));

        expect(api.deleteShareCalls, ['chat-s']);
        expect(listed(container).single.shareId, isNull);
        expect(container.read(activeConversationProvider)!.shareId, isNull);
        expect(pulls, ['cache-refresh']);
      });
    });

    test('rethrows and keeps the share id when the API fails', () async {
      final pulls = <String>[];
      final api = _MutationApi()..failure = Exception('unshare failed');
      final container = containerWith(
        pulls: pulls,
        apiOverride: apiServiceProvider.overrideWithValue(api),
      );
      final ref = container;

      await runAsync(() async {
        await seedServer('chat-s', title: 'Server');
        await container.read(conversationsProvider.future);
        container
            .read(activeConversationProvider.notifier)
            .set(
              _conversation(
                'chat-s',
                title: 'Server',
                storage: ChatStorageKind.openWebUi,
                shareId: 'share-abc',
              ),
            );

        await expectLater(
          deleteSharedConversation(ref, _openWebUiScoped('chat-s')),
          throwsA(isA<Exception>()),
        );

        expect(
          container.read(activeConversationProvider)!.shareId,
          'share-abc',
        );
        expect(pulls, isEmpty);
      });
    });
  });

  group('cloneConversation', () {
    test('selects the clone, adds it to the list and refreshes', () async {
      final pulls = <String>[];
      final api = _MutationApi()
        ..cloneResult = _conversation('chat-clone', title: 'Copy of Server');
      final container = containerWith(
        pulls: pulls,
        apiOverride: apiServiceProvider.overrideWithValue(api),
      );
      final ref = container;

      await runAsync(() async {
        await seedServer('chat-s', title: 'Server');
        await container.read(conversationsProvider.future);
        container.read(selectedFilterIdsProvider.notifier).set(['filter-a']);

        await cloneConversation(ref, 'chat-s');

        expect(api.cloneCalls, ['chat-s']);
        expect(container.read(activeConversationProvider)!.id, 'chat-clone');
        expect(container.read(selectedFilterIdsProvider), isEmpty);
        expect(
          listed(container).map((conversation) => conversation.id),
          containsAll(<String>['chat-s', 'chat-clone']),
        );
        expect(pulls, ['cache-refresh']);
        // upsertConversation also materializes the clone's envelope row.
        await waitUntil(
          () async => await serverDb.chatsDao.getChat('chat-clone') != null,
        );
      });
    });

    test('sends the selection id to the API verbatim', () async {
      // BUG-SHAPED: every sibling mutator decodes ChatStorageIdentity first,
      // but cloneConversation forwards its argument unchanged. A scoped
      // selection (what the chat list hands out) reaches the network as the
      // internal transport string rather than the chat id.
      final api = _MutationApi()
        ..cloneResult = _conversation('chat-clone', title: 'Copy');
      final container = containerWith(
        pulls: <String>[],
        apiOverride: apiServiceProvider.overrideWithValue(api),
      );
      final ref = container;

      await runAsync(() async {
        await seedServer('chat-s', title: 'Server');
        await container.read(conversationsProvider.future);

        await cloneConversation(ref, _openWebUiScoped('chat-s'));

        expect(api.cloneCalls.single, _openWebUiScoped('chat-s'));
        expect(api.cloneCalls.single, isNot('chat-s'));
        expect(api.cloneCalls.single, startsWith('conduit-chat://scoped/'));
      });
    });

    test('rethrows and leaves the selection untouched when the API '
        'fails', () async {
      final pulls = <String>[];
      final api = _MutationApi()..failure = Exception('clone failed');
      final container = containerWith(
        pulls: pulls,
        apiOverride: apiServiceProvider.overrideWithValue(api),
      );
      final ref = container;

      await runAsync(() async {
        await seedServer('chat-s', title: 'Server');
        await container.read(conversationsProvider.future);
        final active = _conversation(
          'chat-s',
          title: 'Server',
          storage: ChatStorageKind.openWebUi,
        );
        container.read(activeConversationProvider.notifier).set(active);
        container.read(selectedFilterIdsProvider.notifier).set(['filter-a']);

        await expectLater(
          cloneConversation(ref, 'chat-s'),
          throwsA(isA<Exception>()),
        );

        expect(container.read(activeConversationProvider)!.id, 'chat-s');
        // The conversation-boundary reset only runs after a successful clone.
        expect(container.read(selectedFilterIdsProvider), ['filter-a']);
        expect(listed(container), hasLength(1));
        expect(pulls, isEmpty);
      });
    });
  });
}

final class _Epoch extends Notifier<Object> {
  @override
  Object build() => Object();

  void rotate() => state = Object();
}
