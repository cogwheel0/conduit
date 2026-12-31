@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:conduit_core/database/app_database.dart' show AppDatabase;
import 'package:conduit_core/database/database_provider.dart'
    show
        appDatabaseProvider,
        databaseManagerProvider,
        openWebUiDatabasePurgeProvider;
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show chatMessagesProvider, startNewChat;
import 'package:conduit_core/features/chat/voice_mode/chat_voice_send.dart'
    show chatVoiceSendProvider;
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/sync/sync_triggers.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_owui_auth_server.dart';

/// A sign-in clears what another account may have left before it opens the
/// account's store. The models can be there first, and a message sent then.
void main() {
  late CoreRuntime runtime;
  late ProviderContainer app;
  late FakeOwuiAuthServer owui;
  late EventBus events;
  late TurnsService turns;
  late ChatsService chats;
  late AuthService auth;
  late Completer<void> cleared;
  late Future<void> clearing;

  setUp(() async {
    final temporary = Directory.systemTemp.createTempSync('first-send');
    addTearDown(() => temporary.deleteSync(recursive: true));
    cleared = Completer<void>();
    final began = Completer<void>();
    clearing = began.future;
    runtime = await startTestCore(
      temporary,
      overrides: [
        openWebUiDatabasePurgeProvider.overrideWith(
          (ref) => (serverId) async {
            if (!began.isCompleted) began.complete();
            await cleared.future;
            await ref.read(databaseManagerProvider).deleteFor(serverId);
          },
        ),
      ],
    );
    addTearDown(runtime.dispose);
    addTearDown(() {
      if (!cleared.isCompleted) cleared.complete();
    });
    app = runtime.container;
    owui =
        await FakeOwuiAuthServer.start(
            users: const {
              'ada@example.com': (
                id: 'user-ada',
                name: 'Ada',
                password: 'pw-ada',
              ),
              'bo@example.com': (id: 'user-bo', name: 'Bo', password: 'pw-bo'),
            },
          )
          ..models = const ['gpt-5', 'gpt-6'];
    addTearDown(owui.close);
    events = EventBus();
    final accounts = AccountsService(app, events: events);
    addTearDown(accounts.dispose);
    auth = AuthService(app);
    addTearDown(auth.dispose);
    await accounts.add(
      AddAccount(
        server: ServerDraft(name: 'Marsh', url: owui.url),
        force: true,
      ),
    );
    await auth.loginWithPassword(
      const PasswordLogin(username: 'ada@example.com', password: 'pw-ada'),
    );
    await app.read(activeServerProvider.future);
    holdAppChat(runtime);
    app.listen(syncTriggersProvider, (_, _) {});
    final services = ProtocolServices(
      events: events,
      system: SystemService(
        paths: testDaemonPaths,
        platform: 'ios',
        daemonVersion: '0.0.0-test',
        requestStop: (_) {},
      ),
      ports: ProtocolHostPorts(
        window: await WindowPorts.open(),
        sharesAppContainer: true,
      ),
    );
    addTearDown(services.dispose);
    addTearDown(services.closeTransports);
    services.attach(app);
    turns = services.turns;
    chats = services.chats;
    app
        .read(selectedModelProvider.notifier)
        .set(
          (await app.read(modelsProvider.future)).firstWhere(
            (model) => model.id == 'gpt-5',
          ),
        );
    await clearing;
  });

  Future<SendTurnAccepted> send() {
    expect(app.read(appDatabaseProvider), isNull);
    final sent = turns.send(
      const SendTurn(text: 'Herons?', model: 'gpt-5', openChat: true),
    );
    sent.ignore();
    return sent;
  }

  test('a message waits for the account\'s store, and goes to one chat '
      'there', () async {
    final asked = owui.chats.admissionAsked = Completer<void>();
    final sent = send();
    await pumpEventQueue();
    expect(asked.isCompleted, isFalse);

    cleared.complete();
    final accepted = await sent;
    await asked.future.timeout(const Duration(seconds: 8));

    final open = app.read(activeConversationProvider)!;
    expect(
      open.messages.map((m) => m.id),
      contains(accepted.assistantMessageId),
    );
    expect(owui.chats.stored.keys, [open.id]);
    expect(owui.chats.completions, hasLength(1));
  });

  // Until the account is certified, a chat of its is cleared as one that may be
  // another account's.
  test('a temporary one waits too, and is stored nowhere', () async {
    final asked = owui.chats.admissionAsked = Completer<void>();
    final sent = turns.send(
      const SendTurn(text: 'Herons?', model: 'gpt-5', temporary: true),
    );
    sent.ignore();
    await pumpEventQueue();
    cleared.complete();
    await sent;
    await asked.future.timeout(const Duration(seconds: 8));
    expect(owui.chats.stored, isEmpty);
  });

  // The folder goes with the request, not with what the app shows.
  for (final temporary in [true, false]) {
    test('a ${temporary ? 'temporary' : 'stored'} one sent in a folder is in '
        'it on the server', () async {
      owui.folders = const [
        {'id': 'folder-kiln', 'name': 'Kiln'},
      ];
      final opened = Completer<AppDatabase>();
      app.listen(appDatabaseProvider, (_, store) {
        if (store != null && !opened.isCompleted) opened.complete(store);
      });
      cleared.complete();
      final store = await opened.future;
      await store.foldersDao.watchFolders().firstWhere((all) => all.isNotEmpty);
      // A temporary chat is kept once its turn has ended.
      final kept = Completer<void>();
      final untap = events.tap((_, _, _) {
        if (!kept.isCompleted && turns.temporary.ids.isNotEmpty) {
          kept.complete();
        }
      });
      addTearDown(untap);
      final stored = owui.chats.nextNewChat;
      final sent = await turns.send(
        SendTurn(
          text: 'Herons?',
          model: 'gpt-5',
          temporary: temporary,
          openChat: !temporary,
          shownTray: temporary ? null : const [],
          folderId: 'folder-kiln',
        ),
      );
      if (temporary) {
        expect(owui.chats.completions.single['folder_id'], 'folder-kiln');
        expect(owui.chats.stored, isEmpty);
        await kept.future;
        final shown = await chats.get(sent.chatId);
        expect(shown?.summary.folderId, 'folder-kiln');
        await turns.saveTemporary(sent.chatId);
      }
      expect((await stored)['folder_id'], 'folder-kiln');
    });
  }

  // The page that asks can have known the folder before it was deleted, or
  // became read-only.
  test('one sent in a folder that takes no new chat is sent without a folder, '
      'and so is a call', () async {
    owui.folders = const [
      {'id': 'folder-kiln', 'name': 'Kiln'},
      {
        'id': 'folder-glaze',
        'name': 'Glaze',
        'shared': true,
        'permission': 'read',
      },
    ];
    final opened = Completer<AppDatabase>();
    app.listen(appDatabaseProvider, (_, store) {
      if (store != null && !opened.isCompleted) opened.complete(store);
    });
    cleared.complete();
    final store = await opened.future;
    await store.foldersDao.watchFolders().firstWhere((all) => all.length == 2);

    for (final (folder, goesTo) in const [
      ('folder-gone', null),
      ('folder-glaze', null),
      ('folder-kiln', 'folder-kiln'),
    ]) {
      final stored = owui.chats.nextNewChat;
      await turns.send(
        SendTurn(text: 'Herons?', model: 'gpt-5', folderId: folder),
      );
      expect((await stored)['folder_id'], goesTo, reason: folder);

      // The app's own new chat, whose page can still show that folder.
      for (final named in [folder, null]) {
        app.read(activeConversationProvider.notifier).clear();
        app.read(pendingFolderIdProvider.notifier).set(folder);
        final stored = owui.chats.nextNewChat;
        await turns.send(
          SendTurn(
            text: 'Herons?',
            model: 'gpt-5',
            openChat: true,
            shownTray: const [],
            folderId: named,
          ),
        );
        expect(
          (await stored)['folder_id'],
          goesTo,
          reason: '$folder, named: $named',
        );
      }

      final hold = await turns.holdForCall(model: 'gpt-5', folderId: folder);
      addTearDown(hold.release);
      final scope = hold.scope.container;
      expect(scope.read(pendingFolderIdProvider), goesTo, reason: folder);
    }
  });

  // Its chat is made with its first words, which can be long after its start.
  for (final deleted in [true, false]) {
    test('a call whose folder ${deleted ? 'is gone' : 'became read-only'} '
        'before its first words makes its chat in none', () async {
      const kiln = {'id': 'folder-kiln', 'name': 'Kiln'};
      owui.folders = const [kiln];
      final opened = Completer<AppDatabase>();
      app.listen(appDatabaseProvider, (_, store) {
        if (store != null && !opened.isCompleted) opened.complete(store);
      });
      cleared.complete();
      final folders = (await opened.future).foldersDao;
      await folders.watchFolders().firstWhere((all) => all.isNotEmpty);
      final hold = await turns.holdForCall(
        model: 'gpt-5',
        folderId: 'folder-kiln',
      );
      addTearDown(hold.release);
      await folders.replaceServerFolders([
        if (!deleted) {...kiln, 'shared': true, 'permission': 'read'},
      ]);
      await pumpEventQueue();
      final say = hold.scope.container.read(chatVoiceSendProvider);
      final stored = owui.chats.nextNewChat;
      await say(null, 'Herons?');
      expect((await stored)['folder_id'], isNull);
    });
  }

  test('one that names no model goes to the one it was sent to, whichever is '
      'picked meanwhile', () async {
    expect(app.read(appDatabaseProvider), isNull);
    final sent = turns.send(const SendTurn(text: 'Herons?', openChat: true));
    sent.ignore();
    await pumpEventQueue();
    app.read(isManualModelSelectionProvider.notifier).set(true);
    app
        .read(selectedModelProvider.notifier)
        .set(const Model(id: 'gpt-6', name: 'gpt-6'));
    final asked = owui.chats.admissionAsked = Completer<void>();
    cleared.complete();

    await sent;
    await asked.future.timeout(const Duration(seconds: 8));
    expect(owui.chats.completions.single['model'], 'gpt-5');
    expect(app.read(selectedModelProvider)?.id, 'gpt-6');
  });

  // A page can still name the chat by the id it had before the server's.
  for (final edits in [true, false]) {
    test('${edits ? 'an edit' : 'Regenerate'} that names the chat by its first '
        'id goes to the model of that moment', () async {
      final first = Completer<String>();
      final ended = Completer<void>();
      final untap = events.tap((event, _, payload) {
        if (event == ConduitEvents.routeRemap && !first.isCompleted) {
          first.complete('${payload['fromId']}');
        }
        if (event == ConduitEvents.turnFinished && !ended.isCompleted) {
          ended.complete();
        }
      });
      addTearDown(untap);
      cleared.complete();
      final sent = await turns.send(
        const SendTurn(text: 'Herons?', openChat: true),
      );
      final before = await first.future;
      await ended.future;
      await turns.settled(app.read(activeConversationProvider)!.id);

      final offered = await app.read(modelsProvider.future);
      final asked = owui.chats.completions.length;
      final going = edits
          ? turns.edit(
              EditTurn(
                chatId: before,
                messageId: sent.userMessageId,
                text: 'Egrets?',
              ),
            )
          : turns.regenerate(
              RegenerateTurn(
                chatId: before,
                messageId: sent.assistantMessageId,
              ),
            );
      app
          .read(selectedModelProvider.notifier)
          .set(offered.firstWhere((model) => model.id == 'gpt-6'));
      app.read(isManualModelSelectionProvider.notifier).set(true);
      await going;
      while (owui.chats.completions.length == asked) {
        await pumpEventQueue();
      }
      expect(owui.chats.completions.last['model'], 'gpt-5');
    });
  }

  // `closed`, as wherever the app has another chat open: what sent it lets go
  // of the message's row with the chat.
  test('a message goes nowhere once the app opens another chat', () async {
    final sent = send();
    await pumpEventQueue();
    app
        .read(activeConversationProvider.notifier)
        .set(
          withChatStorageProvenance(
            Conversation(
              id: 'local:chat-egret',
              title: 'Egrets',
              createdAt: DateTime(2026),
              updatedAt: DateTime(2026),
            ),
            ChatStorageKind.directLocal,
          ),
        );
    cleared.complete();

    await expectLater(
      sent,
      throwsA(
        isA<RpcError>()
            .having((e) => e.code, 'code', ConduitErrorCodes.conflict)
            .having((e) => e.args['reason'], 'reason', 'closed'),
      ),
    );
    expect(owui.chats.completions, isEmpty);
  });

  // Two empty drafts of one folder and model differ in nothing else.
  test('a message goes nowhere once New Chat is pressed', () async {
    final sent = send();
    await pumpEventQueue();
    startNewChat(app, modelForNewConversation: app.read(selectedModelProvider));
    await pumpEventQueue();
    expect(app.read(selectedModelProvider)?.id, 'gpt-5');
    cleared.complete();

    // Not `closed`: the native page then gives the words back.
    await expectLater(
      sent,
      throwsA(
        isA<RpcError>()
            .having((e) => e.code, 'code', ConduitErrorCodes.conflict)
            .having((e) => e.args['reason'], 'reason', 'changed'),
      ),
    );
    expect(app.read(chatMessagesProvider), isEmpty);
    expect(owui.chats.stored, isEmpty);
    expect(owui.chats.completions, isEmpty);
  });

  test('a message goes nowhere once another account has signed in', () async {
    final sent = send();
    await pumpEventQueue();
    await auth.loginWithPassword(
      const PasswordLogin(username: 'bo@example.com', password: 'pw-bo'),
    );
    cleared.complete();

    await expectLater(
      sent,
      throwsA(
        isA<RpcError>()
            .having((e) => e.code, 'code', ConduitErrorCodes.sessionExpired)
            .having((e) => e.args['reason'], 'reason', 'account'),
      ),
    );
    expect(owui.chats.stored, isEmpty);
    expect(owui.chats.completions, isEmpty);
  });
}
