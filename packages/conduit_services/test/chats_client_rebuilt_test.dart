@TestOn('vm')
library;

import 'dart:async';

import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart'
    show appDatabaseProvider, directLocalDatabaseProvider;
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/services/chat_branch_service.dart'
    show ChatBranchException, ChatBranchFailure;
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart'
    show primaryAccountKindProvider, PrimaryAccountKind;
import 'package:conduit_core/sync/chat_locks.dart' show chatLocksProvider;
import 'package:conduit_core/sync/id_remapper.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:dio/dio.dart';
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
        foldersAvailableProvider.overrideWith(
          (ref) => ref.watch(apiServiceProvider) != null,
        ),
        selectedModelProvider.overrideWithValue(
          const Model(id: 'picked', name: 'Picked'),
        ),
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

  test('a copy the server was not asked for or did not answer is no '
      'connection, one it refused is not', () {
    ({String code, String? reason}) told(ChatBranchException error) {
      final refusal = ChatsService.branchError(error);
      return (code: refusal.code, reason: refusal.args['reason']);
    }

    expect(
      told(const ChatBranchException(
        ChatBranchFailure.forkFailed,
        notReached: true,
      )),
      (code: ConduitErrorCodes.connectionFailed, reason: 'forkFailed'),
    );
    expect(
      told(const ChatBranchException(ChatBranchFailure.forkFailed)),
      (code: ConduitErrorCodes.serverError, reason: 'forkFailed'),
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

  test('tags are changed one at a time in the order asked for, and not in the '
      'account that comes meanwhile', () async {
    const garden = ChatTagEdit(chatId: 'srv-chat', name: 'garden');
    var held = asked.whileTagging = Completer<void>();
    final adding = chats.addTag(garden);
    final removing = chats.removeTag(garden);
    await pumpEventQueue();
    expect(asked.toggles, ['tag srv-chat']);
    held.complete();
    expect((await adding).tags.single.name, 'garden');
    expect((await removing).tags, isEmpty);
    expect(asked.toggles, ['tag srv-chat', 'untag srv-chat']);

    held = asked.whileTagging = Completer<void>();
    final first = chats.addTag(garden);
    final late = chats.removeTag(garden);
    await pumpEventQueue();
    session = Object();
    container.invalidate(openWebUiAuthSessionEpochProvider);
    first.ignore();
    held.complete();
    await expectLater(late, throwsA(isA<RpcError>()));
    expect(asked.toggles.where((it) => it == 'untag srv-chat').length, 1);
  });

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
    ('generated title', (id) => chats.generateTitle(id)),
    ('tag', (id) => chats.addTag(ChatTagEdit(chatId: id, name: 'garden'))),
    ('untag', (id) => chats.removeTag(ChatTagEdit(chatId: id, name: 'garden'))),
    ('read tags', (id) => chats.chatTags(id)),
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
          // These fetch nothing after.
          final fetched = name != 'read tags';
          expect(told, [if (fetched) 'srv-chat']);
        },
      );
    }
  }

  for (final (name, change, flag)
      in <(String, Future<void> Function(String), String?)>[
        ('pin', (id) => chats.setPinned(id, value: true), 'pinEdit'),
        ('rename', (id) => chats.rename(id, 'Seed swap'), 'titleEdit'),
        (
          'move',
          (id) => chats.move(MoveChat(chatId: id, folderId: 'folder-seeds')),
          'folderEdit',
        ),
        ('archive', (id) => chats.setArchived(id, value: true), 'archiveEdit'),
        ('delete', (id) => chats.delete(id), null),
      ]) {
    for (final (label, id) in [
      ('', 'srv-chat'),
      (', under the id the chat has by now', 'local:seeds'),
    ]) {
      test('the $name asked for while a route change reads the configuration '
          'is kept here, for the client it brings$label', () async {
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

        expect([...asked.toggles, ...rebuilt.toggles], isEmpty);
        expect((await db.outboxDao.pendingChatEdits('srv-chat')).flags, {
          ?flag,
        });
        expect(
          (await db.chatsDao.getChat('srv-chat'))!.deleted,
          name == 'delete',
        );
      });
    }
  }

  test('a Mark as Unread asked for while a route change reads the '
      'configuration goes through the client it brings', () async {
    loseClient();

    final marking = chats.markUnread(
      const MarkUnread(chatId: 'srv-chat', unread: true),
    );
    await pumpEventQueue();
    rebuild();
    configRead.complete(null);
    await marking;

    expect(asked.toggles, isEmpty);
    expect(rebuilt.toggles, ['unread srv-chat']);
    expect(told, ['srv-chat']);
  });

  test('a new folder asked for while a route change reads the configuration '
      'is made through the client it brings', () async {
    loseClient();

    final making = chats.createFolder(const CreateFolder(name: 'Beds'));
    await pumpEventQueue();
    rebuild();
    configRead.complete(null);
    final made = await making;

    expect(asked.toggles, isEmpty);
    expect(rebuilt.toggles, ['new folder Beds']);
    expect(made.folder.name, 'Beds');
  });

  test('the account\'s tags asked for while a route change reads the '
      'configuration are read through the client it brings', () async {
    loseClient();

    final reading = chats.allTags();
    await pumpEventQueue();
    rebuild();
    configRead.complete(null);
    await reading;

    expect(asked.toggles, isEmpty);
    expect(rebuilt.toggles, ['read all tags']);
  });

  for (final (name, read) in <(String, Future<void> Function())>[
    ('a chat\'s tags', () => chats.chatTags('srv-chat')),
    ('the account\'s tags', () => chats.allTags()),
  ]) {
    test('$name read from a server whose address changes meanwhile are not '
        'shown', () async {
      asked.whileReadingTags = rebuild;

      await expectLater(
        read(),
        throwsA(
          isA<RpcError>().having(
            (e) => e.code,
            'code',
            ConduitErrorCodes.sessionExpired,
          ),
        ),
      );
    });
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
      // It isn't on this device, so it is fetched as it is now.
      expect(engine.pulled, ['srv-chat']);
    });
  }

  test('a pin the server gave no answer to is refused as that, and one it '
      'refused is not', () async {
    final request = RequestOptions(path: '/api/v1/chats/srv-chat/pin');
    Future<Object?> pinFailing(Object error) async {
      asked.pinRefused = error;
      try {
        await chats.setPinned('srv-chat', value: true);
        return null;
      } on Object catch (error) {
        return error;
      }
    }

    expect(
      await pinFailing(
        DioException.connectionError(requestOptions: request, reason: 'away'),
      ),
      isA<RpcError>().having(
        (e) => e.code,
        'code',
        ConduitErrorCodes.connectionFailed,
      ),
    );
    expect(
      await pinFailing(
        DioException.badResponse(
          statusCode: 401,
          requestOptions: request,
          response: Response(requestOptions: request, statusCode: 401),
        ),
      ),
      isA<DioException>(),
    );
  });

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

  for (final (label, change, flag, listed, open, windows)
      in <
        (
          String,
          Future<void> Function(),
          String,
          (String, String?, bool, bool),
          bool?,
          List<String>,
        )
      >[
        (
          'renamed',
          () => chats.rename('local:seeds', 'Seed swap'),
          'titleEdit',
          ('Seed swap', null, false, false),
          false,
          ['local:seeds'],
        ),
        (
          'moved',
          () => chats.move(
            const MoveChat(chatId: 'local:seeds', folderId: 'folder-seeds'),
          ),
          'folderEdit',
          ('Seeds', 'folder-seeds', false, false),
          false,
          ['local:seeds'],
        ),
        (
          'pinned',
          () => chats.setPinned('local:seeds', value: true),
          'pinEdit',
          ('Seeds', null, true, false),
          true,
          [],
        ),
        (
          'archived',
          () => chats.setArchived('local:seeds', value: true),
          'archiveEdit',
          ('Seeds', null, false, true),
          null,
          [],
        ),
        (
          'archived with others',
          () => chats.bulk(
            const BulkChats(
              chatIds: ['local:seeds'],
              action: BulkChatAction.archive,
            ),
          ),
          'archiveEdit',
          ('Seeds', null, false, true),
          null,
          [],
        ),
      ]) {
    test('a chat its server does not have yet is $label here, and the server '
        'is not waited for', () async {
      await stored('local:seeds');
      openChat('local:seeds');

      await change();

      final row = (await db.chatsDao.getChat('local:seeds'))!;
      expect((row.title, row.folderId, row.pinned, row.archived), listed);
      expect(
        (await db.outboxDao.pendingChatEdits('local:seeds')).flags,
        {flag},
      );
      expect(container.read(activeConversationProvider)?.pinned, open);
      expect(asked.toggles, isEmpty);
      expect(engine.pulled, isEmpty);
      expect(engine.reasons, isNot(contains('chats.mutation')));
      expect(told, windows);
    });
  }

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

  // A chat made here gets its server's id, which only the account's database
  // tells, and that is away with the client.
  for (final (where, moved, opened) in [
    ('is open under its new id already', 'srv-chat', null),
    ('moves to its new id on screen meanwhile', 'local:seeds', 'srv-chat'),
    ('made way for another meanwhile', 'local:seeds', 'srv-other'),
  ]) {
    for (final (name, change, shown)
        in <
          (
            String,
            Future<void> Function(),
            Object? Function(Conversation? open),
          )
        >[
          (
            'renamed',
            () => chats.rename('local:seeds', 'Seed swap'),
            (open) => open?.title == 'Seed swap',
          ),
          (
            'given a generated title',
            () => chats.generateTitle('local:seeds'),
            (open) => open?.title == 'Seed swap',
          ),
          (
            'moved',
            () => chats.move(
              const MoveChat(chatId: 'local:seeds', folderId: 'folder-seeds'),
            ),
            (open) => open?.folderId == 'folder-seeds',
          ),
          (
            'pinned',
            () => chats.setPinned('local:seeds', value: true),
            (open) => open?.pinned,
          ),
          (
            'archived',
            () => chats.setArchived('local:seeds', value: true),
            (open) => open == null,
          ),
          (
            'brought back',
            () => chats.setArchived('local:seeds', value: false),
            (open) => open?.archived == false,
          ),
        ]) {
      test('a chat $name by its old id without a client, which $where, is '
          'followed on screen, and no other is', () async {
        await stored('local:seeds');
        final remapper = IdRemapper(db);
        addTearDown(remapper.dispose);
        await remapper.remapChat(
          localId: 'local:seeds',
          serverId: 'srv-chat',
          serverCreatedAt: 1,
          serverUpdatedAt: 1,
        );
        final archived = name == 'brought back';
        openChat(moved, archived: archived);
        loseClient();

        final changing = change();
        await pumpEventQueue();
        if (opened != null) openChat(opened, archived: archived);
        rebuild();
        configRead.complete(null);
        await changing;

        final open = container.read(activeConversationProvider);
        final other = opened == 'srv-other';
        expect(shown(open), !other);
        if (other) expect(open?.id, 'srv-other');
        if (name == 'given a generated title') {
          // The model picked in the chat, when it is the open one.
          expect(rebuilt.titledBy, other ? 'llama3' : 'picked');
        }
      });
    }
  }

  test('a pull that began before a pin writes nothing over the chat', () async {
    await stored('srv-chat');
    final since = db.chatsDao.localEnvelopeClock;

    await chats.setPinned('srv-chat', value: true);

    expect(db.chatsDao.envelopeChangedSince('srv-chat', since), isTrue);
  });

  test('a pin this device could not store is not answered as done, nor '
      'sent', () async {
    await stored('srv-chat');
    await db.customStatement(
      'CREATE TRIGGER full BEFORE UPDATE ON chats '
      "BEGIN SELECT RAISE(ABORT, 'full'); END",
    );

    await expectLater(
      chats.setPinned('srv-chat', value: true),
      throwsA(isA<Exception>()),
    );

    expect(asked.toggles, isEmpty);
  });

  /// Every change of an Open WebUI chat made on its server, and the reads
  /// its Tags sheet opens with.
  final changes = <(String, Future<void> Function(String id))>[
    ('rename', (id) => chats.rename(id, 'Seed swap')),
    (
      'move',
      (id) => chats.move(MoveChat(chatId: id, folderId: 'folder-seeds')),
    ),
    ('pin', (id) => chats.setPinned(id, value: true)),
    ('archive', (id) => chats.setArchived(id, value: true)),
    ('generated title', (id) => chats.generateTitle(id)),
    ('tag', (id) => chats.addTag(ChatTagEdit(chatId: id, name: 'garden'))),
    ('delete', (id) => chats.delete(id)),
    ('tags of a chat', (id) => chats.chatTags(id)),
    ('tags', (_) => chats.allTags()),
    ('new folder', (_) => chats.createFolder(const CreateFolder(name: 'Beds'))),
  ];

  test('a tag of a chat kept on this device never reaches the server chat of '
      'its id', () async {
    for (final change in [chats.addTag, chats.removeTag]) {
      await expectLater(
        change(
          const ChatTagEdit(chatId: 'direct-local:srv-chat', name: 'garden'),
        ),
        throwsA(
          isA<RpcError>().having(
            (error) => error.code,
            'code',
            ConduitErrorCodes.unsupported,
          ),
        ),
      );
    }
    expect(asked.toggles, isEmpty);
  });

  // Without a client the account may be out of reach or signed out of.
  for (final (state, before, after, code)
      in <(String, void Function(), void Function(), String)>[
        (
          'while its configuration, read again, brings no client',
          () {},
          () => configRead.complete(asked.serverConfig),
          ConduitErrorCodes.connectionFailed,
        ),
        (
          'once its configuration could not be read',
          () => configRead.completeError(StateError('locked')),
          () {},
          ConduitErrorCodes.connectionFailed,
        ),
        (
          'once it is signed out of',
          () => configRead.complete(null),
          () {},
          ConduitErrorCodes.unauthenticated,
        ),
      ]) {
    for (final (name, change) in changes) {
      test('the $name of an account without a client is refused as $code '
          '$state', () async {
        loseClient();
        container.listen(activeServerProvider, (_, _) {});
        before();
        await pumpEventQueue();

        final refused = expectLater(
          change('srv-chat'),
          throwsA(isA<RpcError>().having((e) => e.code, 'code', code)),
        );
        await pumpEventQueue();
        after();
        await refused;

        expect(asked.toggles, isEmpty);
      });
    }
  }

  test('a Mark All as Read whose connection does not come back is refused, to '
      'be tried again', () async {
    loseClient();
    final refused = expectLater(
      chats.markAllRead(),
      throwsA(
        isA<RpcError>()
            .having((e) => e.code, 'code', ConduitErrorCodes.connectionFailed)
            .having((e) => e.retryable, 'retryable', isTrue),
      ),
    );
    await pumpEventQueue();
    configRead.complete(asked.serverConfig);
    await refused;

    expect(asked.toggles, isEmpty);
  });

  for (final (name, change) in changes) {
    test('the $name waiting for a client is not sent as an account that takes '
        'over meanwhile', () async {
      loseClient();
      final refused = expectLater(
        change('srv-chat'),
        throwsA(
          isA<RpcError>()
              .having((e) => e.code, 'code', ConduitErrorCodes.sessionExpired)
              .having((e) => e.args, 'args', {'reason': 'account'}),
        ),
      );
      await pumpEventQueue();
      session = Object();
      container.invalidate(openWebUiAuthSessionEpochProvider);
      rebuild();
      configRead.complete(null);
      await refused;

      expect(asked.toggles, isEmpty);
      expect(rebuilt.toggles, isEmpty);
    });
  }

  for (final chatIds in [
    ['chat-a', 'chat-b'],
    // The change comes during the last one.
    ['chat-a'],
  ]) {
    test('a batch of ${chatIds.length} is refused once the account changed, '
        'and moves nothing more', () async {
      final busy = Completer<void>();
      final save = container
          .read(chatLocksProvider)
          .runExclusive('chat-a', () => busy.future);

      final refused = expectLater(
        chats.bulk(
          BulkChats(
            chatIds: chatIds,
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
  }

  test('a batch whose account changes while the list is read again is refused, '
      'not answered with the other account\'s chats', () async {
    engine.whileCycling = () {
      session = Object();
      container.invalidate(openWebUiAuthSessionEpochProvider);
    };
    await expectLater(
      chats.bulk(
        const BulkChats(chatIds: ['chat-a'], action: BulkChatAction.archive),
      ),
      throwsA(
        isA<RpcError>()
            .having((e) => e.code, 'code', ConduitErrorCodes.sessionExpired)
            .having((e) => e.args, 'args', {'reason': 'account'}),
      ),
    );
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
