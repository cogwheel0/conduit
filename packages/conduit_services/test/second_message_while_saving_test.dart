import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/database_provider.dart'
    show appDatabaseProvider, openWebUiCertifiedDatabaseServerProvider;
import 'package:conduit_core/features/direct_connections/direct_connections.dart';
import 'package:conduit_core/sync/sync_engine.dart' show syncEngineProvider;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_owui_auth_server.dart';
import 'support/scripted_openai.dart';
import 'support/step_clock.dart';

/// A Direct message, while the server has yet to answer the save of the one
/// before it, as with large pictures on a slow line.
void main() {
  late CoreRuntime runtime;
  late ScriptedOpenAi provider;
  late FakeOwuiAuthServer owui;
  late TurnsService turns;
  late StepClock clock;
  late AuthService auth;
  late AccountsService accounts;
  late String model;
  late String chatId;
  late Completer<void> held;
  late Completer<String> moved;
  final finished = <String, TurnFinished>{};
  final waiting = <String, Completer<TurnFinished>>{};

  Future<TurnFinished> end(SendTurnAccepted turn) {
    final id = turn.assistantMessageId;
    if (finished[id] case final ended?) return Future.value(ended);
    return clock.during((waiting[id] ??= Completer<TurnFinished>()).future);
  }

  /// The next answer to finish, whoever sent its question.
  Future<TurnFinished> finishes() =>
      clock.during((waiting[''] ??= Completer<TurnFinished>()).future);

  Future<SendTurnAccepted> send(String text, {String? chat}) => clock.during(
    turns.send(SendTurn(model: model, text: text, chatId: chat)),
  );

  Future<void> signIn(String name) async {
    await accounts.add(
      AddAccount(
        server: ServerDraft(name: 'Lab', url: owui.url),
        force: true,
      ),
    );
    await auth.loginWithPassword(
      PasswordLogin(username: '$name@example.com', password: 'pw-$name'),
    );
    final id = (await accounts.list()).activeAccountId!;
    final certified = Completer<void>();
    final watch = runtime.container.listen<String?>(
      openWebUiCertifiedDatabaseServerProvider,
      (_, next) {
        if (next == id && !certified.isCompleted) certified.complete();
      },
      fireImmediately: true,
    );
    await certified.future;
    watch.close();
  }

  Map<String, dynamic> stored() =>
      ((owui.chats.stored[chatId]!['chat'] as Map)['history']
              as Map)['messages']
          as Map<String, dynamic>;

  /// Once this device has answer [id], over, in its store.
  Future<void> storedHere(String id) async {
    final db = runtime.container.read(appDatabaseProvider)!;
    final row = db.select(db.messages)..where((t) => t.id.equals(id));
    await row.watch().firstWhere(
      (rows) => rows.any(
        (row) => (jsonDecode(row.payload) as Map)['isStreaming'] == false,
      ),
    );
  }

  /// Once the server has message [id] saying [text].
  Future<void> arrives(String id, String text) async {
    while ('${(stored()[id] as Map?)?['content']}' != text) {
      await (owui.chats.chatSaved = Completer<String>()).future;
    }
  }

  setUp(() async {
    finished.clear();
    waiting.clear();
    final root = Directory.systemTemp.createTempSync('second-message');
    addTearDown(() => root.deleteSync(recursive: true));
    runtime = await startTestCore(root);
    addTearDown(runtime.dispose);
    provider = await ScriptedOpenAi.start();
    addTearDown(provider.close);
    final events = EventBus();
    moved = Completer<String>();
    events.tap((event, _, payload) {
      if (event == ConduitEvents.routeRemap && !moved.isCompleted) {
        moved.complete('${payload['toId']}');
      }
      if (event != ConduitEvents.turnFinished) return;
      final ended = TurnFinished.fromJson(payload);
      finished[ended.messageId] = ended;
      (waiting.remove(ended.messageId) ?? waiting.remove(''))?.complete(ended);
    });
    clock = StepClock();
    turns = TurnsService(
      runtime.container,
      events,
      now: clock.now,
      pause: clock.pause,
    );
    addTearDown(turns.dispose);
    final chats = ChatsService(runtime.container, events: events)
      ..turns = turns;
    addTearDown(chats.dispose);
    final saved = await DirectService(runtime.container).save(
      DirectConnectionEdit(
        name: 'Scripted',
        kind: DirectKind.openai,
        baseUrl: provider.baseUrl,
        manualModelIds: const ['scripted-model'],
      ),
    );
    model = DirectModelId.encode(saved.connections.single.id, 'scripted-model');
    owui = await FakeOwuiAuthServer.start(
      users: const {
        'ada@example.com': (id: 'user-ada', name: 'Ada', password: 'pw-ada'),
        'bob@example.com': (id: 'user-bob', name: 'Bob', password: 'pw-bob'),
      },
    );
    addTearDown(owui.close);
    owui.models = const ['harbor-model'];
    accounts = AccountsService(runtime.container, events: events, turns: turns);
    addTearDown(accounts.dispose);
    auth = AuthService(runtime.container);
    addTearDown(auth.dispose);
    await signIn('ada');
  });

  group('in a chat the server has', () {
    setUp(() async {
      // The save of its next turn is held there.
      await end(await send('Which glaze?'));
      chatId = await moved.future;
      await runtime.container.read(syncEngineProvider.notifier).drainNow();
      held = owui.chats.holdChatSaves = Completer<void>();
      addTearDown(() {
        if (!held.isCompleted) held.complete();
      });
      await end(await send('And the kiln?', chat: chatId));
      await owui.chats.chatSaveAsked.future;
    });

    test('is asked, answered and stored at once, and arrives after', () async {
      final second = await send('How hot?', chat: chatId);
      check((await end(second)).ok).isTrue();
      await storedHere(second.assistantMessageId);
      check(stored()).not((it) => it.containsKey(second.userMessageId));

      held.complete();
      await arrives(second.assistantMessageId, 'Answer to: How hot?');
      check((stored()[second.userMessageId] as Map)['content'])
          .equals('How hot?');
      check(stored()).length.equals(6);
    });

    test('from the queue is asked at once, too', () async {
      final asked = provider.asked('hold:kiln');
      final second = await send('hold:kiln Cone six', chat: chatId);
      await asked;
      turns.queueAdd(QueueAdd(chatId: chatId, text: 'How long?'));
      final third = finishes();
      provider.release('kiln');
      check((await end(second)).ok).isTrue();
      final queued = await third;
      check(queued.ok).isTrue();
      check(provider.requests).length.equals(4);

      held.complete();
      await arrives(queued.messageId, 'Answer to: How long?');
    });

    test('is stopped at once, and what it had arrives', () async {
      final asked = provider.asked('hold:kiln');
      final second = await send('hold:kiln Cone six', chat: chatId);
      await asked;
      await turns.stop(chatId);
      check((await end(second)).ok).isTrue();
      await storedHere(second.assistantMessageId);

      held.complete();
      await arrives(second.userMessageId, 'hold:kiln Cone six');
    });

    test('fails at once, and its question arrives', () async {
      final second = await send('fail', chat: chatId);
      check((await end(second)).ok).isFalse();
      await storedHere(second.assistantMessageId);
      held.complete();
      await arrives(second.userMessageId, 'fail');
    });

    test('stays with its account when that changes, and arrives once it is '
        'back', () async {
      final second = await send('How hot?', chat: chatId);
      await storedHere(second.assistantMessageId);
      final leaving = signIn('bob');
      held.complete();
      await leaving;
      final before = provider.requests.length;
      await check(send('And how long?', chat: chatId)).throws<RpcError>();
      check(provider.requests.length).equals(before);

      await signIn('ada');
      await runtime.container.read(syncEngineProvider.notifier).drainNow();
      await arrives(second.assistantMessageId, 'Answer to: How hot?');
      check(stored()).length.equals(6);
    });
  });

  group('in a chat the server is yet to make', () {
    setUp(() async {
      held = owui.chats.holdNewChats = Completer<void>();
      addTearDown(() {
        if (!held.isCompleted) held.complete();
      });
      final first = await send('Which glaze?');
      chatId = first.chatId;
      await end(first);
      await owui.chats.newChatAsked.future;
    });

    /// The server makes the chat: its id there.
    Future<String> made() async {
      held.complete();
      return chatId = await moved.future;
    }

    test('is asked, answered and stored at once, and arrives after', () async {
      final second = await send('How hot?', chat: chatId);
      check((await end(second)).ok).isTrue();
      await storedHere(second.assistantMessageId);
      check(owui.chats.stored).isEmpty();

      await made();
      await arrives(second.assistantMessageId, 'Answer to: How hot?');
      check(stored()).length.equals(4);
      check(owui.chats.stored).length.equals(1);
    });

    for (final stops in [false, true]) {
      test('is still answered as the chat gets its id there, and '
          '${stops ? 'stops' : 'ends'} under it', () async {
        final asked = provider.asked('hold:kiln');
        final second = await send('hold:kiln Cone six', chat: chatId);
        await asked;
        final now = await made();
        check(turns.isRunning(now)).isTrue();
        stops ? await turns.stop(now) : provider.release('kiln');
        final ended = await end(second);
        check(ended.ok).isTrue();
        check(ended.chatId).equals(now);
        if (stops) {
          await arrives(second.userMessageId, 'hold:kiln Cone six');
        } else {
          await arrives(second.assistantMessageId, 'Cone six');
        }
        check(stored()).length.equals(4);
        check(owui.chats.stored).length.equals(1);
      });
    }
  });
}
