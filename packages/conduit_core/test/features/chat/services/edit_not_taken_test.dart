import 'dart:async';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:clock/clock.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/database/mappers/chat_blob_mapper.dart';
import 'package:conduit_core/database/mappers/conversation_assembler.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/services/chat_message_actions.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart'
    show markNativeHermesConversation;
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/sync/chat_locks.dart' show chatLocksProvider;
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

/// The drain that follows the stored message fails, with [unreadable] after
/// taking the store's messages away.
class _NoDrain extends SyncEngine {
  static bool unreadable = false;

  /// Lets the drain do nothing instead.
  static bool quiet = false;

  @override
  SyncStatus build() => const SyncStatus();

  @override
  Future<void> drainNowForDatabase(AppDatabase expectedDatabase) async {
    if (quiet) return;
    if (unreadable) {
      await expectedDatabase.customStatement(
        'ALTER TABLE messages RENAME TO lost',
      );
    }
    throw StateError('the drain failed');
  }
}

/// The Hermes connection in use.
final _gateway = NotifierProvider<_Gateway, String?>(_Gateway.new);

class _Gateway extends Notifier<String?> {
  @override
  String? build() => 'first';

  void set(String id) => state = id;
}

/// Whether a Hermes turn fails right after its rows are committed.
bool _failAfterCommit = false;

/// Told that what the Hermes connection can do is asked, and holds the answer.
({Completer<void> asked, Completer<void> answer})? _capabilities;

/// The model the edit is sent with.
final _model = NotifierProvider<_Picked, Model>(_Picked.new);

class _Picked extends Notifier<Model> {
  @override
  Model build() => const Model(id: 'model-0', name: 'Model 0');

  void pick(Model model) => state = model;
}

class _Selected extends SelectedModel {
  @override
  Model? build() => ref.watch(_model);
}

const _hermesConfig = HermesConfig(
  enabled: true,
  baseUrl: 'https://hermes.example.test',
  apiKey: 'key',
  connectionId: 'first',
  sessionKey: 'session',
);

class _Hermes extends HermesConfigController {
  @override
  HermesConfig build() => _hermesConfig;

  @override
  Future<void> waitForSecretsHydration() async {}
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
        hermesActiveConnectionIdProvider.overrideWith(
          (ref) => ref.watch(_gateway),
        ),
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
        selectedModelProvider.overrideWith(_Selected.new),
        hermesConfigProvider.overrideWith(_Hermes.new),
        hermesTurnStartPostCommitHookProvider.overrideWithValue(() {
          if (_failAfterCommit) throw StateError('failed after the commit');
        }),
        hermesCapabilitiesProvider.overrideWith((ref) async {
          _capabilities?.asked.complete();
          await _capabilities?.answer.future;
          throw StateError('unreachable');
        }),
        hermesApiServiceProvider.overrideWith((ref) {
          ref.watch(_gateway);
          return HermesApiService(config: _hermesConfig);
        }),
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

  for (final (name, broken, model) in [
    (
      'cannot store',
      'CREATE TRIGGER full BEFORE INSERT ON messages '
          "BEGIN SELECT RAISE(ABORT, 'disk full'); END",
      null,
    ),
    (
      'cannot store for Hermes to answer',
      'CREATE TRIGGER full BEFORE INSERT ON messages '
          "BEGIN SELECT RAISE(ABORT, 'disk full'); END",
      hermesSyntheticModel(),
    ),
    (
      'can neither store nor look for',
      'ALTER TABLE messages RENAME TO lost',
      null,
    ),
  ]) {
    test('an edit the device $name is not taken, and the chat is shown as it '
        'was', () async {
      if (model != null) container.read(_model.notifier).pick(model);
      final before = container.read(chatMessagesProvider);
      final open = container.read(activeConversationProvider)!.messages;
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
      check(container.read(activeConversationProvider)!.messages)
          .deepEquals(open);
      check(taken).equals(0);
    });
  }

  for (final another in [false, true]) {
    test('an edit that waits to be stored is not stored by the app going to the '
        'background${another ? ', though another is sent then' : ''}', () async {
    // The messages could be written, the request beside them not.
    await db.customStatement(
      'CREATE TRIGGER full BEFORE INSERT ON outbox_ops '
      "BEGIN SELECT RAISE(ABORT, 'disk full'); END",
    );
    Future<void>? paused;
    container.listen(chatMessagesProvider, (_, messages) {
      if (paused != null || !messages.any((m) => m.content == 'Rook?')) return;
      paused = Future<void>.microtask(
        () {
          final notifier = container.read(chatMessagesProvider.notifier);
          // The chat is busy: the write waits.
          final busy = Completer<void>();
          unawaited(
            container
                .read(chatLocksProvider)
                .runExclusive('c1', () => busy.future),
          );
          final writing = notifier.persistPauseCheckpoint();
          if (another) {
            notifier.storeOnlyOnceAccepted(
              chatSendPlaceholderHandleForTest(
                ref: container,
                assistantMessageId: 'another',
                owner: null,
              ),
            );
          }
          busy.complete();
          return writing;
        },
      );
    });
    await check(
      resendEditedUserMessage(container, messageId: 'm2', newText: 'Rook?'),
    ).throws<SqliteException>();
    check(paused).isNotNull();
    await paused;
    check(page()).deepEquals(_shown);
    check((await _chat(db)).messages.map((m) => m.content)).deepEquals(_shown);
  });
  }

  test('an edit stopped while it waits to be stored is stored with its answer '
      'ended', () async {
    _NoDrain.quiet = true;
    addTearDown(() => _NoDrain.quiet = false);
    final locks = container.read(chatLocksProvider);
    final busy = Completer<void>();
    unawaited(locks.runExclusive('c1', () => busy.future));
    final shown = Completer<void>();
    container.listen(chatMessagesProvider, (_, messages) {
      if (!shown.isCompleted && messages.any((m) => m.content == 'Rook?')) {
        shown.complete();
      }
    });
    final edit = resendEditedUserMessage(
      container,
      messageId: 'm2',
      newText: 'Rook?',
    ).then<void>((_) {}, onError: (Object _) {});
    await shown.future;
    await pumpEventQueue();
    // Its end asks for the chat behind the edit itself.
    container.read(chatMessagesProvider.notifier).finishStreaming();
    busy.complete();
    await edit;
    await pumpEventQueue();
    final stored = await _chat(db);
    check(stored.messages.map((m) => m.content)).contains('Rook?');
    check(stored.messages.last.isStreaming).isFalse();
  });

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

  test('an edit in a stored chat with no server id yet is taken once it is '
      'stored, and waits to be sent', () async {
    const id = 'local:c2';
    await _storeChat(db, 4, id: id);
    container
        .read(activeConversationProvider.notifier)
        .set(await _chat(db, id: id));
    await pumpEventQueue();
    var taken = 0;
    // Only the drain that follows fails.
    await check(
      resendEditedUserMessage(
        container,
        messageId: 'm2',
        newText: 'Rook?',
        onTaken: () => taken += 1,
      ),
    ).throws<StateError>();
    check(taken).equals(1);
    check(page()).deepEquals(['Robin?', 'robin', 'Rook?', '']);
    check((await db.messagesDao.getForChat(id)).map((row) => row.content))
        .contains('Rook?');
    check((await db.outboxDao.pendingForChat(id)).map((op) => op.kind))
        .contains('requestCompletion');
  });

  test('a failed edit in a chat Hermes does not keep is taken back, though '
      'the Hermes connection changed meanwhile', () async {
    await db.customStatement(
      'CREATE TRIGGER full BEFORE INSERT ON messages '
      "BEGIN SELECT RAISE(ABORT, 'disk full'); END",
    );
    var changed = false;
    container.listen(chatMessagesProvider, (_, messages) {
      if (changed || !messages.any((m) => m.content == 'Rook?')) return;
      changed = true;
      scheduleMicrotask(() => container.read(_gateway.notifier).set('other'));
    });
    await check(
      resendEditedUserMessage(container, messageId: 'm2', newText: 'Rook?'),
    ).throws<SqliteException>();
    check(changed).isTrue();
    check(page()).deepEquals(_shown);
  });

  for (final cancelled in [true, false]) {
    test('an edit in a chat Hermes keeps shows at once, and '
        '${cancelled ? 'cancelled' : 'stopped'} before its run is not sent', () async {
      final held = _capabilities = (
        asked: Completer<void>(),
        answer: Completer<void>(),
      );
      addTearDown(() => _capabilities = null);
      container.read(_model.notifier).pick(hermesSyntheticModel());
      final chat = await _chat(db);
      container
          .read(activeConversationProvider.notifier)
          .set(
            markNativeHermesConversation(
              chat.copyWith(
                id: 'local:hermes_s1',
                metadata: const {'backend': 'hermes', 'hermesSessionId': 's1'},
              ),
            ),
          );
      await pumpEventQueue();
      check(page()).deepEquals(_shown);
      var given = false;
      final before = container.read(chatMessagesProvider)[2].timestamp;
      final pressed = DateTime(2026, 11, 7, 9);
      final edit = withClock(
        Clock.fixed(pressed),
        () => resendEditedUserMessage(
          container,
          messageId: 'm2',
          newText: 'Heron?',
          isCancelled: () => given,
        ),
      );
      final over = cancelled
          ? check(edit).throws<ChatEditCancelledException>()
          : edit;
      await held.asked.future;
      const edited = ['Robin?', 'robin', 'Heron?', ''];
      check(page()).deepEquals(edited);
      final [_, _, asked, answer] = container.read(chatMessagesProvider);
      check(answer.isStreaming).isTrue();
      check(answer.timestamp).equals(pressed);
      // The time Hermes will store it with.
      check(asked.timestamp).equals(pressed);
      check(asked.timeUnknown).isFalse();

      if (cancelled) {
        given = true;
      } else {
        await container.read(stopGenerationSettledProvider)();
      }
      held.answer.complete();
      await over;
      await pumpEventQueue();

      check(page()).deepEquals(cancelled ? _shown : edited);
      check(container.read(chatMessagesProvider)[2].timestamp).equals(
        cancelled ? before : asked.timestamp,
      );
      check(container.read(chatMessagesProvider).last)
        ..has((it) => it.isStreaming, 'isStreaming').isFalse()
        ..has((it) => it.error, 'error').isNull();
      check(container.read(hermesRunRegistryProvider).hasActiveRuns).isFalse();
    });
  }

  for (final linked in [true, false]) {
    test('a failed edit leaves what changed meanwhile, and no link to it'
        '${linked ? '' : ', where there was none before'}', () async {
      await db.customStatement(
        'CREATE TRIGGER full BEFORE INSERT ON messages '
        "BEGIN SELECT RAISE(ABORT, 'disk full'); END",
      );
      Object? childrenOf(int index) =>
          container.read(chatMessagesProvider)[index].metadata?['childrenIds'];
      if (!linked) {
        container
            .read(chatMessagesProvider.notifier)
            .updateMessageById(
              'm1',
              (m) => m.copyWith(metadata: const {'draft': true}),
            );
      }
      final children = childrenOf(1);
      var changed = false;
      container.listen(chatMessagesProvider, (_, messages) {
        if (changed || !messages.any((m) => m.content == 'Rook?')) return;
        changed = true;
        scheduleMicrotask(() {
          container.read(chatMessagesProvider.notifier)
            ..updateMessageById(
              'm0',
              (m) => m.copyWith(metadata: {...?m.metadata, 'seen': true}),
            )
            ..updateMessageById(
              'm1',
              (m) => m.copyWith(
                content: 'robin!',
                metadata: {...?m.metadata}..remove('draft'),
              ),
            );
        });
      });
      await check(
        resendEditedUserMessage(container, messageId: 'm2', newText: 'Rook?'),
      ).throws<SqliteException>();
      check(page()).deepEquals(['Robin?', 'robin!', 'Wren?', 'wren']);
      check(container.read(chatMessagesProvider).first.metadata?['seen'])
          .equals(true);
      check(childrenOf(1).toString()).equals(children.toString());
      check(container.read(chatMessagesProvider)[1].metadata?['draft'])
          .isNull();
    });
  }

  for (final unreadable in [false, true]) {
    test('an edit that is stored is taken once, whatever fails after'
        '${unreadable ? ', the store too' : ''}', () async {
      _NoDrain.unreadable = unreadable;
      addTearDown(() => _NoDrain.unreadable = false);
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

  test('an edit for Hermes that is stored is taken, though its run never '
      'starts', () async {
    container.read(_model.notifier).pick(hermesSyntheticModel());
    _failAfterCommit = true;
    addTearDown(() => _failAfterCommit = false);
    var taken = 0;
    await check(
      resendEditedUserMessage(
        container,
        messageId: 'm2',
        newText: 'Rook?',
        onTaken: () => taken += 1,
      ),
    ).throws<StateError>();
    check(taken).equals(1);
    check(page().take(3)).deepEquals(['Robin?', 'robin', 'Rook?']);
  });

  test('an edit whose Hermes run never starts is not taken', () async {
    container.read(_model.notifier).pick(hermesSyntheticModel());
    final before = container.read(chatMessagesProvider);
    var left = false;
    container.listen(chatMessagesProvider, (_, messages) {
      if (left || !messages.any((m) => m.content == 'Rook?')) return;
      left = true;
      container.read(_gateway.notifier).set('other');
    });
    var taken = 0;
    await check(
      resendEditedUserMessage(
        container,
        messageId: 'm2',
        newText: 'Rook?',
        onTaken: () => taken += 1,
      ),
    ).throws<Object>();
    check(left).isTrue();
    check(taken).equals(0);
    check(container.read(chatMessagesProvider)).deepEquals(before);
  });
}
