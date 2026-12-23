import 'dart:async';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/database/mappers/chat_blob_mapper.dart';
import 'package:conduit_core/database/mappers/conversation_assembler.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/services/chat_message_actions.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:dio/dio.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

class _Api extends ApiService {
  _Api()
    : super(
        serverConfig: const ServerConfig(
          id: 'heron',
          name: 'Heron',
          url: 'https://heron.example.test',
        ),
        workerManager: WorkerManager(),
      ) {
    dio.httpClientAdapter = _Unreachable();
  }

  @override
  Future<Map<String, dynamic>> getUserSettings({Object? authSnapshot}) async =>
      const {};

  @override
  Future<List<String>> getTaskIdsByChat(String chatId) async => const [];
}

class _Unreachable implements HttpClientAdapter {
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) => throw DioException.connectionError(
    requestOptions: options,
    reason: 'unreachable',
  );

  @override
  void close({bool force = false}) {}
}

/// The drain that follows the stored message fails.
class _NoDrain extends SyncEngine {
  @override
  SyncStatus build() => const SyncStatus();

  @override
  Future<void> drainNowForDatabase(AppDatabase expectedDatabase) async =>
      throw StateError('the drain failed');
}

/// The store of the account in charge.
final _store = NotifierProvider<_Store, AppDatabase?>(_Store.new);

class _Store extends Notifier<AppDatabase?> {
  @override
  AppDatabase? build() => null;

  void open(AppDatabase store) => state = store;
}

const _shown = ['Robin?', 'robin', 'Wren?', 'wren'];

/// Stores the chat [id] with the first [count] messages of [_shown].
Future<void> _storeChat(AppDatabase db, int count, {String id = 'c1'}) =>
    db.chatsDao.mergeServerChat(
      server: ChatBlobMapper.blobToRows(
        chatId: id,
        title: 'Birds',
        createdAt: 1,
        updatedAt: 10,
        blob: {
          'title': 'Birds',
          'history': {
            'currentId': 'm${count - 1}',
            'messages': {
              for (final (index, content) in _shown.take(count).indexed)
                'm$index': {
                  'id': 'm$index',
                  'parentId': index == 0 ? null : 'm${index - 1}',
                  'childrenIds': [if (index < count - 1) 'm${index + 1}'],
                  'role': index.isEven ? 'user' : 'assistant',
                  'content': content,
                  if (index.isOdd) 'done': true,
                  'timestamp': index + 1,
                },
            },
          },
        },
      ),
    );

Future<Conversation> _chat(AppDatabase db, {String id = 'c1'}) async =>
    withChatStorageProvenance(
      assembleConversation(
        (await db.chatsDao.getChat(id))!,
        await db.messagesDao.getForChat(id),
      ),
      ChatStorageKind.openWebUi,
    );

void main() {
  late AppDatabase db;
  late AppDatabase otherDb;
  late AppDatabase direct;
  late ProviderContainer container;

  late bool previousDontWarn;
  setUpAll(() {
    previousDontWarn = driftRuntimeOptions.dontWarnAboutMultipleDatabases;
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  });
  tearDownAll(
    () => driftRuntimeOptions.dontWarnAboutMultipleDatabases = previousDontWarn,
  );

  setUp(() async {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    db = AppDatabase(NativeDatabase.memory());
    direct = AppDatabase(NativeDatabase.memory());
    otherDb = AppDatabase(NativeDatabase.memory());
    await _storeChat(db, 4);
    await _storeChat(otherDb, 2);
    container = ProviderContainer(
      overrides: [
        directLocalDatabaseProvider.overrideWithValue(direct),
        appDatabaseProvider.overrideWith((ref) => ref.watch(_store) ?? db),
        openWebUiAuthSessionEpochProvider.overrideWith(
          (ref) => ref.watch(_store) ?? const Object(),
        ),
        isAuthenticatedProvider2.overrideWithValue(true),
        reviewerModeProvider.overrideWithValue(false),
        currentUserProvider2.overrideWithValue(
          const User(id: 'me', username: 'ada', email: 'a@b.c', role: 'user'),
        ),
        apiServiceProvider.overrideWithValue(_Api()),
        socketServiceProvider.overrideWithValue(null),
        syncEngineProvider.overrideWith(_NoDrain.new),
        selectedModelProvider.overrideWithValue(
          const Model(id: 'model-0', name: 'Model 0'),
        ),
      ],
    );
    container.read(openWebUiDatabaseAccessProvider.notifier).open();
    container.listen(chatMessagesProvider, (_, _) {});
    container.read(activeConversationProvider.notifier).set(await _chat(db));
    await pumpEventQueue();
  });

  tearDown(() async {
    container.dispose();
    await db.close();
    await otherDb.close();
    await direct.close();
    PreferencesStore.debugReset();
  });

  Iterable<String> page() =>
      container.read(chatMessagesProvider).map((message) => message.content);

  for (final (name, broken) in [
    (
      'cannot store',
      'CREATE TRIGGER full BEFORE INSERT ON messages '
          "BEGIN SELECT RAISE(ABORT, 'disk full'); END",
    ),
    ('can neither store nor look for', 'ALTER TABLE messages RENAME TO lost'),
  ]) {
    test('an edit the device $name is not taken, and the chat is shown as it '
        'was', () async {
      final before = container.read(chatMessagesProvider);
      await db.customStatement(broken);
      var taken = 0;
      await check(
        resendEditedUserMessage(
          container,
          messageId: 'm2',
          newText: 'Rook?',
          onTaken: () => taken += 1,
        ),
      ).throws<SqliteException>();
      check(container.read(chatMessagesProvider)).deepEquals(before);
      check(taken).equals(0);
    });
  }

  test('an edit that fails leaves another account\'s chat of the same id '
      'alone', () async {
    await db.customStatement(
      'CREATE TRIGGER full BEFORE INSERT ON messages '
      "BEGIN SELECT RAISE(ABORT, 'disk full'); END",
    );
    final theirs = await _chat(otherDb);
    var switched = false;
    container.listen(chatMessagesProvider, (_, messages) {
      if (switched || !messages.any((m) => m.content == 'Rook?')) return;
      switched = true;
      scheduleMicrotask(() {
        container.read(_store.notifier).open(otherDb);
        container.read(activeConversationProvider.notifier).set(theirs);
      });
    });
    await check(
      resendEditedUserMessage(container, messageId: 'm2', newText: 'Rook?'),
    ).throws<Object>();
    check(switched).isTrue();
    check(page()).deepEquals(['Robin?', 'robin']);
  });

  test('an edit whose send ends in its answer\'s error is not taken, in a '
      'stored chat with no server id yet', () async {
    await _storeChat(db, 4, id: 'local:c2');
    container
        .read(activeConversationProvider.notifier)
        .set(await _chat(db, id: 'local:c2'));
    await pumpEventQueue();
    final before = container.read(chatMessagesProvider);
    var taken = 0;
    await check(
      resendEditedUserMessage(
        container,
        messageId: 'm2',
        newText: 'Rook?',
        onTaken: () => taken += 1,
      ),
    ).throws<Object>();
    check(taken).equals(0);
    check(container.read(chatMessagesProvider)).deepEquals(before);
  });

  test('a failed edit leaves what changed meanwhile', () async {
    await db.customStatement(
      'CREATE TRIGGER full BEFORE INSERT ON messages '
      "BEGIN SELECT RAISE(ABORT, 'disk full'); END",
    );
    var changed = false;
    container.listen(chatMessagesProvider, (_, messages) {
      if (changed || !messages.any((m) => m.content == 'Rook?')) return;
      changed = true;
      scheduleMicrotask(
        () => container
            .read(chatMessagesProvider.notifier)
            .updateMessageById('m1', (m) => m.copyWith(content: 'robin!')),
      );
    });
    await check(
      resendEditedUserMessage(container, messageId: 'm2', newText: 'Rook?'),
    ).throws<SqliteException>();
    check(page()).deepEquals(['Robin?', 'robin!', 'Wren?', 'wren']);
  });

  test('an edit that is stored is taken once, whatever fails after', () async {
    var taken = 0;
    await check(
      resendEditedUserMessage(
        container,
        messageId: 'm2',
        newText: 'Rook?',
        onTaken: () => taken += 1,
      ),
    ).throws<StateError>();
    check(page()).deepEquals(['Robin?', 'robin', 'Rook?', '']);
    check(container.read(chatMessagesProvider).last.error).isNotNull();
    check(taken).equals(1);
  });
}
