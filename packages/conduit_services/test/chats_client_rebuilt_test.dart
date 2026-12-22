@TestOn('vm')
library;

import 'dart:async';

import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart'
    show appDatabaseProvider, directLocalDatabaseProvider;
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart'
    show primaryAccountKindProvider, PrimaryAccountKind;
import 'package:conduit_core/sync/chat_locks.dart' show chatLocksProvider;
import 'package:conduit_core/sync/id_remapper.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import 'support/chats_service_fakes.dart';

/// A new route or new proxy cookies rebuild an account's client within its
/// session.
void main() {
  late PullCountingEngine engine;
  late NotingOwuiApi asked;
  late NotingOwuiApi rebuilt;
  late Object session;
  late ProviderContainer container;
  late ChatsService chats;
  late void Function() rebuild;

  // Holds a read of the account's configuration.
  late Completer<ServerConfig?> configRead;

  /// As a route change does until the configuration is read.
  late void Function() loseClient;

  late AppDatabase db;

  /// The chats the windows were told of by id.
  late List<Object?> told;

  late bool warned;
  setUpAll(() {
    warned = driftRuntimeOptions.dontWarnAboutMultipleDatabases;
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  });
  tearDownAll(
    () => driftRuntimeOptions.dontWarnAboutMultipleDatabases = warned,
  );

  setUp(() {
    db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    final direct = AppDatabase(NativeDatabase.memory());
    addTearDown(direct.close);
    engine = PullCountingEngine();
    asked = NotingOwuiApi();
    addTearDown(asked.dispose);
    rebuilt = NotingOwuiApi();
    addTearDown(rebuilt.dispose);
    session = Object();
    NotingOwuiApi? client = asked;
    configRead = Completer<ServerConfig?>()..complete(null);
    container = ProviderContainer(
      overrides: [
        syncEngineProvider.overrideWith(() => engine),
        conversationsProvider.overrideWith(ListedConversations.new),
        foldersProvider.overrideWith(NoFolders.new),
        modelsProvider.overrideWith(NoModels.new),
        currentUserProvider2.overrideWithValue(null),
        primaryAccountKindProvider.overrideWithValue(
          PrimaryAccountKind.openWebUi,
        ),
        // Gone with the client, as while the configuration is read.
        appDatabaseProvider.overrideWith(
          (ref) => ref.watch(apiServiceProvider) == null ? null : db,
        ),
        directLocalDatabaseProvider.overrideWithValue(direct),
        apiServiceProvider.overrideWith((ref) => client),
        activeServerProvider.overrideWith((ref) => configRead.future),
        openWebUiAuthSessionEpochProvider.overrideWith((ref) => session),
      ],
    );
    addTearDown(container.dispose);
    loseClient = () {
      client = null;
      configRead = Completer<ServerConfig?>();
      container
        ..invalidate(apiServiceProvider)
        ..invalidate(activeServerProvider);
    };
    rebuild = () {
      client = rebuilt;
      container.invalidate(apiServiceProvider);
    };
    told = [];
    final events = EventBus()
      ..tap((event, _, payload) {
        if (event == ConduitEventSpecs.chatsChanged.name &&
            payload['chatId'] != null) {
          told.add(payload['chatId']);
        }
      });
    chats = ChatsService(
      container,
      events: events,
      now: () => DateTime(2026, 11, 9, 12),
    );
  });

  for (final (name, change) in <(String, Future<void> Function())>[
    ('renamed', () => chats.rename('srv-chat', 'Seed swap')),
    ('given a generated title', () => chats.generateTitle('srv-chat')),
  ]) {
    test('a chat $name while its account\'s client was rebuilt is fetched '
        'again through the new client', () async {
      asked.whileTitling = rebuild;

      await change();

      expect(asked.toggles, ['rename srv-chat']);
      expect(engine.pulled, ['srv-chat']);
      expect(engine.clients, [same(rebuilt)]);
      expect(told, ['srv-chat']);
    });
  }

  test('the windows are told of a rename when the client is rebuilt during '
      'the fetch after it', () async {
    engine.whilePulling = rebuild;

    await chats.rename('srv-chat', 'Seed swap');

    expect(told, ['srv-chat']);
  });

  test('the windows are not told of a rename when the account changes during '
      'the fetch after it', () async {
    engine.whilePulling = () {
      session = Object();
      container.invalidate(openWebUiAuthSessionEpochProvider);
    };

    await chats.rename('srv-chat', 'Seed swap');

    expect(told, isEmpty);
  });

  for (final (name, change) in <(String, Future<void> Function())>[
    ('a rename', () => chats.rename('srv-chat', 'Seed swap')),
    ('a generated title', () => chats.generateTitle('srv-chat')),
  ]) {
    test('$name is never fetched again as another account, however soon after '
        'its save the account changed', () async {
      final afterChange = <int>[];
      // Each turn of the microtasks between the save and the fetch.
      for (var turns = 0; turns < 40; turns++) {
        final asking = session = Object();
        container.invalidate(openWebUiAuthSessionEpochProvider);
        asked.whileTitling = () {
          Future<void> later() async {
            for (var i = 0; i < turns; i++) {
              await null;
            }
            session = Object();
            container.invalidate(openWebUiAuthSessionEpochProvider);
          }

          unawaited(later());
        };
        engine.whilePulling = () {
          if (!identical(session, asking)) afterChange.add(turns);
        };

        await change();
        await pumpEventQueue();
      }

      expect(afterChange, isEmpty);
      // Some changed too late to matter.
      expect(engine.pulled, isNotEmpty);
    });
  }

  for (final (name, change) in <(String, Future<void> Function(String))>[
    ('rename', (id) => chats.rename(id, 'Seed swap')),
    (
      'move',
      (id) => chats.move(MoveChat(chatId: id, folderId: 'folder-seeds')),
    ),
    ('pin', (id) => chats.setPinned(id, value: true)),
    ('archive', (id) => chats.setArchived(id, value: true)),
    ('generated title', (id) => chats.generateTitle(id)),
  ]) {
    for (final (label, id) in [
      ('', 'srv-chat'),
      (', under the id the chat has by now', 'local:seeds'),
    ]) {
      test(
        'the $name started while a route change reads the configuration goes '
        'through the client it brings$label',
        () async {
          await db.chatsDao.upsertEnvelopeStub(
            id: 'local:seeds',
            title: 'Seeds',
            createdAt: 1,
            updatedAt: 1,
          );
          final remapper = IdRemapper(db);
          addTearDown(remapper.dispose);
          await remapper.remapChat(
            localId: 'local:seeds',
            serverId: 'srv-chat',
            serverCreatedAt: 1,
            serverUpdatedAt: 1,
          );
          loseClient();

          final changing = change(id);
          await pumpEventQueue();
          rebuild();
          configRead.complete(null);
          await changing;

          expect(asked.toggles, isEmpty);
          // A generated title goes to the server as a rename.
          final sent = name == 'generated title' ? 'rename' : name;
          expect(rebuilt.toggles, ['$sent srv-chat']);
          // A pin and an archive fetch nothing after.
          final fetched = name != 'pin' && name != 'archive';
          expect(told, [if (fetched) 'srv-chat']);
        },
      );
    }
  }

  for (final (name, change) in <(String, Future<void> Function())>[
    ('pin', () => chats.setPinned('srv-chat', value: true)),
    ('archive', () => chats.setArchived('srv-chat', value: true)),
  ]) {
    test('the $name of a chat that was busy goes through the client rebuilt '
        'meanwhile', () async {
      final busy = Completer<void>();
      final save = container
          .read(chatLocksProvider)
          .runExclusive('srv-chat', () => busy.future);

      final changing = change();
      rebuild();
      busy.complete();
      await save;
      await changing;

      expect(asked.toggles, isEmpty);
      expect(rebuilt.toggles, ['$name srv-chat']);
    });
  }

  Conversation openChat(String id, {bool archived = false}) {
    final chat = Conversation(
      id: id,
      title: 'Seeds',
      createdAt: DateTime(2026),
      updatedAt: DateTime(2026),
      archived: archived,
    );
    container.read(activeConversationProvider.notifier).set(chat);
    return chat;
  }

  Future<void> stored(String id) => db.chatsDao.upsertEnvelopeStub(
    id: id,
    title: 'Seeds',
    createdAt: 1,
    updatedAt: 1,
  );

  for (final (label, lost) in [
    ('was rebuilt', false),
    ('was away while the configuration was read', true),
  ]) {
    test('the open chat leaves the screen once archived though the client '
        '$label', () async {
      openChat('srv-chat');
      if (lost) loseClient();
      final busy = Completer<void>();
      final save = container
          .read(chatLocksProvider)
          .runExclusive('srv-chat', () => busy.future);

      final changing = chats.setArchived('srv-chat', value: true);
      await pumpEventQueue();
      rebuild();
      if (lost) configRead.complete(null);
      busy.complete();
      await save;
      await changing;

      expect(rebuilt.toggles, ['archive srv-chat']);
      expect(container.read(activeConversationProvider), isNull);
    });
  }

  test('the open chat is no longer archived once brought back under the id '
      'its server gave it meanwhile', () async {
    await stored('local:seeds');
    final remapper = IdRemapper(db);
    addTearDown(remapper.dispose);
    await remapper.remapChat(
      localId: 'local:seeds',
      serverId: 'srv-chat',
      serverCreatedAt: 1,
      serverUpdatedAt: 1,
    );
    openChat('local:seeds', archived: true);
    loseClient();

    final changing = chats.setArchived('local:seeds', value: false);
    await pumpEventQueue();
    openChat('srv-chat', archived: true);
    rebuild();
    configRead.complete(null);
    await changing;

    expect(rebuilt.toggles, ['archive srv-chat']);
    expect(container.read(activeConversationProvider)?.archived, isFalse);
  });

  test('a pin the server took is stored though the session changed as it '
      'did', () async {
    await stored('srv-chat');
    asked.whileWriting = (_) {
      session = Object();
      container.invalidate(openWebUiAuthSessionEpochProvider);
    };

    await chats.setPinned('srv-chat', value: true);

    expect((await db.chatsDao.getChat('srv-chat'))!.pinned, isTrue);
  });

  test('a pull that began before a pin whose answer was lost writes nothing '
      'over the chat', () async {
    await stored('srv-chat');
    final since = db.chatsDao.localEnvelopeClock;
    asked.pinRefused = TimeoutException('no answer');

    await expectLater(
      chats.setPinned('srv-chat', value: true),
      throwsA(isA<TimeoutException>()),
    );

    expect(db.chatsDao.envelopeChangedSince('srv-chat', since), isTrue);
    expect((await db.chatsDao.getChat('srv-chat'))!.pinned, isFalse);
  });

  test('a pin the server took but this device could not store is not '
      'answered as done', () async {
    await stored('srv-chat');
    await db.customStatement(
      'CREATE TRIGGER full BEFORE UPDATE ON chats '
      "BEGIN SELECT RAISE(ABORT, 'full'); END",
    );
    final since = db.chatsDao.localEnvelopeClock;

    await expectLater(
      chats.setPinned('srv-chat', value: true),
      throwsA(isA<Exception>()),
    );

    expect(asked.toggles, ['pin srv-chat']);
    expect(db.chatsDao.envelopeChangedSince('srv-chat', since), isTrue);
  });

  for (final (name, change) in <(String, Future<void> Function())>[
    ('rename', () => chats.rename('srv-chat', 'Seed swap')),
    (
      'move',
      () => chats.move(
        const MoveChat(chatId: 'srv-chat', folderId: 'folder-seeds'),
      ),
    ),
    ('pin', () => chats.setPinned('srv-chat', value: true)),
    ('archive', () => chats.setArchived('srv-chat', value: true)),
    ('generated title', () => chats.generateTitle('srv-chat')),
  ]) {
    test('the $name of an account whose client does not come back is refused '
        'as not connected', () async {
      loseClient();

      final refused = expectLater(
        change(),
        throwsA(
          isA<RpcError>().having(
            (e) => e.code,
            'code',
            ConduitErrorCodes.connectionFailed,
          ),
        ),
      );
      await pumpEventQueue();
      configRead.complete(asked.serverConfig);
      await refused;

      expect(asked.toggles, isEmpty);
    });
  }

  test('a batch moves nothing more once the account changed', () async {
    final busy = Completer<void>();
    final save = container
        .read(chatLocksProvider)
        .runExclusive('chat-a', () => busy.future);

    final refused = expectLater(
      chats.bulk(
        const BulkChats(
          chatIds: ['chat-a', 'chat-b'],
          action: BulkChatAction.move,
          folderId: 'folder-seeds',
        ),
      ),
      throwsA(
        isA<RpcError>()
            .having((e) => e.code, 'code', ConduitErrorCodes.sessionExpired)
            .having((e) => e.args, 'args', {'reason': 'account'}),
      ),
    );
    session = Object();
    container.invalidate(openWebUiAuthSessionEpochProvider);
    busy.complete();
    await save;
    await refused;

    expect(asked.toggles, isEmpty);
  });

  test('a title whose account changed while the model wrote it is refused '
      'as one that changed account', () async {
    asked.whileModelWrites = () {
      session = Object();
      container.invalidate(openWebUiAuthSessionEpochProvider);
    };

    await expectLater(
      chats.generateTitle('srv-chat'),
      throwsA(
        isA<RpcError>()
            .having((e) => e.code, 'code', ConduitErrorCodes.sessionExpired)
            .having((e) => e.args, 'args', {'reason': 'account'}),
      ),
    );
    expect(asked.toggles, isEmpty);
    expect(engine.pulled, isEmpty);
  });
}
