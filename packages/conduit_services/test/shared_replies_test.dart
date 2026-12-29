@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:clock/clock.dart';
import 'package:conduit_core/database/database_provider.dart'
    show appDatabaseProvider, openWebUiCertifiedDatabaseServerProvider;
import 'package:conduit_core/features/chat/providers/undecided_replies.dart'
    show
        requestMayBeUnderWay,
        undecidedRepliesProvider,
        undecidedReplyPauseProvider;
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/sync/sync_engine.dart' show syncEngineProvider;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:test/test.dart' hide expect;

import 'support/core.dart';
import 'support/fake_owui_auth_server.dart';
import 'support/step_clock.dart';

const _chat = 'chat-of-wren';

/// A chat of Wren's, which Ada may write in while Wren allows replies.
void main() {
  late CoreRuntime runtime;
  late FakeOwuiAuthServer owui;
  late ChatsService chats;
  late TurnsService turns;
  late StepClock clock;
  late EventBus events;
  late Completer<void> nextLook;

  setUp(() async {
    final temporary = Directory.systemTemp.createTempSync('shared-replies');
    addTearDown(() => temporary.deleteSync(recursive: true));
    clock = StepClock();
    runtime = await startTestCore(
      temporary,
      overrides: [
        settingsOnClock(clock),
        socketServiceProvider.overrideWithValue(null),
        undecidedReplyPauseProvider.overrideWithValue(
          (_) => (nextLook = Completer<void>()).future,
        ),
      ],
    );
    addTearDown(runtime.dispose);
    owui = await FakeOwuiAuthServer.start(
      users: const {
        'ada@example.com': (id: 'user-ada', name: 'Ada', password: 'pw-ada'),
      },
    )
      ..models = const ['kettle-model'];
    addTearDown(owui.close);
    events = EventBus();
    final accounts = AccountsService(runtime.container, events: events);
    addTearDown(accounts.dispose);
    final auth = AuthService(runtime.container);
    addTearDown(auth.dispose);
    final added = await accounts.add(
      AddAccount(
        server: ServerDraft(name: 'Lab', url: owui.url),
        force: true,
      ),
    );
    await auth.loginWithPassword(
      const PasswordLogin(username: 'ada@example.com', password: 'pw-ada'),
    );
    await runtime.container.read(activeServerProvider.future);
    // Its user is bound right after the server is certified: see
    // `turns_address_test`.
    final storage = runtime.container.read(optimizedStorageServiceProvider);
    final bound = Completer<void>();
    final watch = runtime.container.listen<Object?>(
      openWebUiCertifiedDatabaseServerProvider,
      (_, _) => Future<void>.microtask(() async {
        final registry = await storage.getOpenWebUiRegistryStrict();
        final account = registry.account(added.accounts.activeAccountId!);
        if (account?.userId != null && !bound.isCompleted) bound.complete();
      }),
      fireImmediately: true,
    );
    addTearDown(watch.close);
    await bound.future;
    turns = TurnsService(
      runtime.container,
      events,
      now: clock.now,
      pause: clock.pause,
    );
    addTearDown(turns.dispose);
    chats = ChatsService(
      runtime.container,
      events: events,
      temporary: turns.temporary,
    )..turns = turns;
    addTearDown(chats.dispose);

    owui.chats.seed(_chat, userId: 'user-wren', title: 'Herons');
    final row = owui.chats.stored[_chat]!..['write_access'] = true;
    ((row['chat'] as Map)['history'] as Map)
      ..['currentId'] = 'q1'
      ..['messages'] = <String, dynamic>{
        'q1': <String, dynamic>{
          'id': 'q1',
          'parentId': null,
          'childrenIds': <String>[],
          'role': 'user',
          'content': 'Any herons?',
          'user_id': 'user-wren',
          'user': {'id': 'user-wren', 'name': 'Wren'},
          'timestamp': 1,
        },
      };
  });

  /// The next read asks the server. The last one is given to who reads the chat until
  /// it is let go of, a turn of the event loop after it ended.
  void readAnew() =>
      runtime.container.invalidate(loadConversationProvider(_chat));

  Future<ChatDetail?> opened() {
    readAnew();
    return chats.get(_chat);
  }

  Future<void> notStored() async {
    final db = runtime.container.read(appDatabaseProvider)!;
    check(await db.chatsDao.getChat(_chat)).isNull();
    check(owui.chats.lastSave).isNull();
  }

  /// Shared by its link: once its replies ended, Open WebUI has no chat by its id
  /// for Ada, and shows it at the link's address only.
  Map<String, dynamic> shareByLink() {
    final row = owui.chats.stored[_chat]!..['share_id'] = 'share-herons';
    owui.chats.shares['share-herons'] = {
      ...jsonDecode(jsonEncode(row)) as Map<String, dynamic>,
      'id': 'share-herons',
      'write_access': false,
    };
    return row;
  }

  Future<RpcError> refused() async {
    readAnew();
    try {
      await clock.during(
        turns.send(
          const SendTurn(
            chatId: _chat,
            model: 'kettle-model',
            text: 'And storks?',
          ),
        ),
      );
    } on RpcError catch (error) {
      return error;
    }
    fail('It was sent.');
  }

  test('the chat opens by its id, says that it takes replies, and names who '
      'asked', () async {
    final chat = await opened();
    check(chat).isNotNull();
    check(chat!.readOnly).isTrue();
    check(chat.abilities.takesReplies).isTrue();
    check(chat.messages.single.authorName).equals('Wren');
    await runtime.container
        .read(syncEngineProvider.notifier)
        .requestPull(reason: 'test');
    await notStored();

    owui.chats.stored[_chat]!['write_access'] = false;
    check((await opened())!.abilities.takesReplies).isFalse();
  });

  test('its replies ended while it is open, it is there to be read, and takes them '
      'again once they are allowed', () async {
    final row = shareByLink();
    check((await opened())!.abilities.takesReplies).isTrue();

    // It is on a model of its own, not the account's.
    owui.models = const ['kettle-model', 'storm-model'];
    (row['chat'] as Map)['models'] = ['storm-model'];
    final models = ModelsService(runtime.container, scopeOf: turns.scopeOf);
    addTearDown(models.dispose);
    await models.refresh(const RefreshModels());
    Future<String?> model() async {
      readAnew();
      return (await models.list(const ModelListQuery(chatId: _chat))).selectedId;
    }

    (owui.chats.shares['share-herons']!['chat'] as Map)['models'] = [
      'storm-model',
    ];
    check(await model()).equals('storm-model');
    // As Open WebUI has it then: no such chat, by its id.
    row.remove('write_access');
    check(await model()).equals('storm-model');
    check(owui.chats.shareReads).isNotEmpty();
    final ended = (await opened())!;
    check(ended.summary.id).equals(_chat);
    check((ended.readOnly, ended.abilities.takesReplies)).equals((true, false));
    check(ended.messages.single.content).equals('Any herons?');
    check(ended.messages.single.authorName).equals('Wren');

    row['write_access'] = true;
    check((await opened())!.abilities.takesReplies).isTrue();

    row.remove('write_access');
    owui.chats.shares.clear();
    check(await opened()).isNull();
    await notStored();
  });

  test('a reply goes into it, and nothing of the chat is stored', () async {
    final sent = await clock.during(
      turns.send(
        const SendTurn(
          chatId: _chat,
          model: 'kettle-model',
          text: 'And storks?',
        ),
      ),
    );
    check(sent.chatId).equals(_chat);
    final asked = owui.chats.completions.single;
    check((asked['user_message'] as Map)['parentId']).equals('q1');
    await notStored();
  });

  test('a reply refused is told with its reason', () async {
    owui.chats.turnRefusal = {'detail': 'The rope store is full.'};
    final error = await refused();
    check(error.code).equals(ConduitErrorCodes.serverError);
    check(error.args['reason']).equals('answerFailure');
    check(error.args['words']).equals('The rope store is full.');

    owui.chats.stored[_chat]!['write_access'] = false;
    check((await refused()).args).deepEquals({'reason': 'sharedReplies'});
    await notStored();
  });

  for (final still in [true, false]) {
    test('one to a chat whose replies ended since it was opened says so, '
        '${still ? 'as it is there to be read' : 'though it is not shared any more'}',
        () async {
      final row = shareByLink();
      await opened();
      row.remove('write_access');
      if (!still) owui.chats.shares.clear();
      check((await refused()).args).deepEquals({'reason': 'sharedReplies'});
      check((await opened()) != null).equals(still);
      check(owui.chats.completions).isEmpty();

      // Allowed again, and opened again.
      row['write_access'] = true;
      check((await opened())!.abilities.takesReplies).isTrue();
      await clock.during(
        turns
            .send(
              const SendTurn(
                chatId: _chat,
                model: 'kettle-model',
                text: 'And storks?',
              ),
            )
            .then((_) {}),
      );
      check(owui.chats.completions).length.equals(1);
      await notStored();
    });
  }

  test('words written once its replies ended are stored nowhere', () async {
    final row = shareByLink();
    final drafts = DraftsService(
      runtime.container,
      temporary: turns.temporary,
      windowsPickModels: true,
    );
    final db = runtime.container.read(appDatabaseProvider)!;
    Future<void> stays(String words) async {
      readAnew();
      final kept = await drafts.save(DraftSave(chatId: _chat, text: words));
      check(because: words, kept.stored).isFalse();
      check(await db.select(db.composerDrafts).get()).isEmpty();
      await pumpEventQueue();
    }

    await opened();
    row.remove('write_access');
    await stays('And storks?');
    owui.chats.shares.clear();
    await stays('And gulls?');

    // Not one shared by its link, but by its folder.
    row
      ..['write_access'] = true
      ..remove('share_id');
    await opened();
    row.remove('write_access');
    await stays('And terns?');
    check((await refused()).args).deepEquals({'reason': 'sharedReplies'});

    // The server can't be reached.
    owui.chats
      ..dropHeldChats = true
      ..holdChatReads = (Completer<void>()..complete());
    row['write_access'] = true;
    await stays('And egrets?');
  });

  test('one that may have arrived waits in the chat, for every opening', () async {
    owui.chats
      ..turnRefusal = {'detail': 'Bad gateway'}
      ..dropHeldChats = true
      // The chat is opened, and read before the send; then nothing gets through.
      ..chatReadsToPass = 2
      ..holdChatReads = (Completer<void>()..complete());
    await clock.during(
      turns
          .send(
            const SendTurn(
              chatId: _chat,
              model: 'kettle-model',
              text: 'And storks?',
              fileIds: ['tides'],
              context: [
                ContextAttachmentDto(
                  id: 'coast',
                  kind: ContextAttachmentKind.web,
                  name: 'Coast',
                  content: 'High at six.',
                  url: 'https://coast.example',
                ),
              ],
            ),
          )
          .then((_) {}),
    );
    owui.chats.holdChatReads = null;
    for (final _ in [1, 2]) {
      final messages = (await opened())!.messages;
      check([for (final m in messages) m.content]).deepEquals([
        'Any herons?', 'And storks?', '', //
      ]);
      check(jsonEncode(messages.last.blocks)).contains('maybeSent');
    }

    // Its replies ended meanwhile, it waits there, too.
    final row = shareByLink();
    check((await opened())!.abilities.takesReplies).isTrue();
    row.remove('write_access');
    final ended = (await opened())!;
    check(ended.abilities.takesReplies).isFalse();
    check([for (final m in ended.messages) m.content]).deepEquals([
      'Any herons?', 'And storks?', '', //
    ]);
    row['write_access'] = true;

    owui.chats
      ..turnRefusal = null
      ..dropHeldChats = false;
    final drafts = DraftsService(
      runtime.container,
      temporary: turns.temporary,
      windowsPickModels: true,
    );
    const box = DraftRef(chatId: _chat);
    check((await drafts.get(box)).text).isEmpty();
    // Once its request can't be under way any more, its words go back, once.
    await withClock(
      Clock(() => DateTime.now().add(requestMayBeUnderWay)),
      () => clock.during(
        turns
            .send(
              const SendTurn(
                chatId: _chat,
                model: 'kettle-model',
                text: 'Or egrets?',
              ),
            )
            .then((_) {}),
      ),
    );
    final after = (await opened())!.messages;
    check([
      for (final m in after)
        if (m.role == 'user') m.content,
    ]).deepEquals(['Any herons?', 'Or egrets?']);
    final back = await drafts.get(box);
    check((back.text, back.stored)).equals(('And storks?', false));
    final [file, page] = back.items!;
    check(
      (file.file!.fileId, file.file!.destination),
    ).equals(('tides', 'openWebUi'));
    check(page.context!.name).equals('Coast');

    // The answer can be lost: they are there until the window has said that it
    // has them, all of them.
    Future<bool> there() async {
      final again = await drafts.get(box);
      final all = again.text == back.text && '${again.items}' == '${back.items}';
      check(all || again.text.isEmpty && again.items == null).isTrue();
      return all;
    }

    check(await there()).isTrue();
    await drafts.save(DraftSave(chatId: _chat, text: back.text));
    await drafts.save(DraftSave(chatId: _chat, text: '', items: back.items));
    check(await there()).isTrue();
    await drafts.save(
      DraftSave(chatId: _chat, text: back.text, items: back.items),
    );
    check(await there()).isFalse();
  });

  for (final (how, found) in <(String, Future<void> Function())>[
    ('looked for by itself', () async => nextLook.complete()),
    (
      'looked for after its chat was closed',
      () async {
        turns.forgetIdle(_chat);
        await pumpEventQueue();
        nextLook.complete();
      },
    ),
    ('found as the chat is read', () async => opened()),
  ]) {
    test('one $how tells the window what became of it', () async {
    owui.chats
      ..turnRefusal = {'detail': 'Bad gateway'}
      ..dropHeldChats = true
      ..chatReadsToPass = 2
      ..holdChatReads = (Completer<void>()..complete());
    var now = DateTime.now();
    await withClock(
      Clock(() => now),
      () => clock.during(
        turns
            .send(
              const SendTurn(
                chatId: _chat,
                model: 'kettle-model',
                text: 'And storks?',
              ),
            )
            .then((_) {}),
      ),
    );
    owui.chats.holdChatReads = null;
    final told = Completer<void>();
    final failed = <Object?>[];
    events.attach('window', (envelope) {
      if (envelope.event == ConduitEventSpecs.chatsChanged.name &&
          !told.isCompleted &&
          !runtime.container.read(undecidedRepliesProvider).hasAny(_chat)) {
        told.complete();
      }
      if (envelope.event == ConduitEvents.turnFailed) failed.add(envelope);
    });
    // As a window opens the chat.
    void opens() => turns.catchUp(
      'window',
      const EventSubscription(scopes: [_chat], events: []),
    );
    opens();
    check(failed).length.equals(1);
    now = now.add(requestMayBeUnderWay);
    await pumpEventQueue();
    await withClock(Clock(() => now), found);
    await clock.during(told.future.timeout(const Duration(seconds: 5)));
    opens();
    check(because: 'it is told of no more', failed).length.equals(1);
    final messages = (await opened())!.messages;
    check([for (final m in messages) m.content]).deepEquals(['Any herons?']);
    final drafts = DraftsService(
      runtime.container,
      temporary: turns.temporary,
      windowsPickModels: true,
    );
    check(
      (await drafts.get(const DraftRef(chatId: _chat))).text,
    ).equals('And storks?');
  });
  }
}
