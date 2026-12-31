@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/database_provider.dart'
    show appDatabaseProvider, openWebUiCertifiedDatabaseServerProvider;
import 'package:conduit_core/providers/app_providers.dart'
    show defaultModelProvider, modelsProvider;
import 'package:conduit_core/sync/clock.dart' show syncClockProvider;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:conduit_services/src/queued_completions_service.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_owui_auth_server.dart';
import 'support/online.dart';
import 'support/step_clock.dart' show OutboxClock;

/// When Stop comes: as the message fails, as the app sees that it is offline
/// and the message only waits, once the windows show it as queued, and of a
/// message that was queued from the start.
enum _Stopped { atOnce, asItComesToWait, onceQueued, sentOffline }

/// What a window is told of a chat while its Open WebUI server is away, or
/// doesn't take what it is sent.
void main() {
  late CoreRuntime runtime;
  late FakeOwuiAuthServer owui;
  late TurnsService turns;
  late ChatsService chats;
  late EventBus events;

  setUp(() async {
    final temporary = Directory.systemTemp.createTempSync('server-away');
    addTearDown(() => temporary.deleteSync(recursive: true));
    runtime = await startTestCore(
      temporary,
      overrides: [
        onlineIsTheTests,
        // Nothing is tried a second time. A message tried twice waits though the
        // app is online, and one that comes to wait before its turn has begun has
        // no turn to end: nothing says [ConduitEvents.turnFinished].
        syncClockProvider.overrideWithValue(OutboxClock()),
      ],
    );
    addTearDown(runtime.dispose);
    owui = await FakeOwuiAuthServer.start(
      users: const {
        'ada@example.com': (id: 'user-ada', name: 'Ada', password: 'pw-ada'),
      },
    );
    addTearDown(owui.close);
    owui.models = const <String>['kiln-model'];
    events = EventBus();
    turns = TurnsService(runtime.container, events);
    addTearDown(turns.dispose);
    final accounts = AccountsService(
      runtime.container,
      events: events,
      turns: turns,
    );
    addTearDown(accounts.dispose);
    final auth = AuthService(runtime.container);
    addTearDown(auth.dispose);
    chats = ChatsService(runtime.container, events: events, pause: (_) async {})
      ..turns = turns;
    addTearDown(chats.dispose);
    await accounts.add(
      AddAccount(
        server: ServerDraft(name: 'Studio', url: owui.url),
        force: true,
      ),
    );
    await auth.loginWithPassword(
      const PasswordLogin(username: 'ada@example.com', password: 'pw-ada'),
    );
    final id = (await accounts.list()).activeAccountId!;
    final open = Completer<void>();
    final watch = runtime.container.listen<String?>(
      openWebUiCertifiedDatabaseServerProvider,
      (_, next) {
        if (next == id && !open.isCompleted) open.complete();
      },
      fireImmediately: true,
    );
    await open.future;
    watch.close();
  });

  /// The model list is read, as a page has it by the time one can type.
  Future<void> modelsRead() async {
    runtime.container
      ..listen(modelsProvider, (_, _) {})
      ..listen(defaultModelProvider, (_, _) {});
    await runtime.container.read(modelsProvider.future);
    await runtime.container.read(defaultModelProvider.future);
  }

  /// Asks for an answer, and returns once its turn has ended.
  Future<SendTurnAccepted> answered() async {
    final ended = Completer<void>();
    final untap = events.tap((event, _, _) {
      if (event == ConduitEvents.turnFinished && !ended.isCompleted) {
        ended.complete();
      }
    });
    final sent = await turns.send(
      const SendTurn(text: 'Is the kettle on?', model: 'kiln-model'),
    );
    await ended.future;
    untap();
    return sent;
  }

  test('a chat not kept here says that the server was not reached', () async {
    await owui.close();
    await check(chats.get('made-elsewhere')).throws<RpcError>(
      (e) => e
          .has((e) => e.code, 'code')
          .equals(ConduitErrorCodes.connectionFailed),
    );
  });

  test('a regeneration that did not reach the server says so in the answer, '
      'and that it does', () async {
    final sent = await answered();
    await owui.close();
    await check(
      turns.regenerate(
        RegenerateTurn(chatId: sent.chatId, messageId: sent.assistantMessageId),
      ),
    ).throws<RpcError>(
      (e) => e
        ..has((e) => e.code, 'code').equals(ConduitErrorCodes.connectionFailed)
        ..has((e) => e.args['name'], 'name').equals('Studio')
        ..has((e) => e.args['inAnswer'], 'inAnswer').equals('true'),
    );
  });

  test('a regeneration the server refused is not said to stand in the answer, '
      'which its stored copy does not keep', () async {
    final sent = await answered();
    await turns.settled(sent.chatId);
    owui.httpsOnly = true;
    await check(
      turns.regenerate(
        RegenerateTurn(chatId: sent.chatId, messageId: sent.assistantMessageId),
      ),
    ).throws<RpcError>(
      (e) => e
        ..has((e) => e.args['failure'], 'failure').equals('httpsOnly')
        ..has((e) => e.args['inAnswer'], 'inAnswer').isNull(),
    );
    // It is stored until the chat is opened, which asks for the server's copy.
    final messages = runtime.container.read(appDatabaseProvider)!.messagesDao;
    Future<void> stored({required bool old}) => messages
        .watchActiveBranchWindow(sent.chatId)
        .firstWhere(
          (chat) =>
              (chat.primaryRows.last.id == sent.assistantMessageId) == old,
        );
    await stored(old: false);
    await chats.get(sent.chatId);
    await stored(old: true);
    final answer = (await chats.get(sent.chatId))!.messages.singleWhere(
      (m) => m.id == sent.assistantMessageId,
    );
    check(answer.content).equals('The kettle is on.');
  });

  for (final (followUp, stop) in [
    for (final followUp in [false, true])
      for (final stop in _Stopped.values) (followUp, stop),
  ]) {
    test('Stop of a ${followUp ? 'follow-up' : 'first message'} that never '
        'reached the server, ${stop.name}, leaves the question without an '
        'answer, and Edit sends its own words again', () async {
      await modelsRead();
      final db = runtime.container.read(appDatabaseProvider)!;
      String? chatId;
      if (followUp) {
        final first = await answered();
        chatId = first.chatId;
        await turns.settled(first.chatId);
      }
      Future<List<String>> shown() async => [
        for (final message in (await chats.get(chatId!))!.messages)
          message.content,
      ];
      Future<bool> waits() async => (await db.outboxDao.chatQueueWithCompletions(
        chatId!,
      )).isNotEmpty;
      final before = followUp ? await shown() : <String>[];
      final handedOff = Completer<void>();
      Future<void> goOffline() => runtime.container.setOnline(false);

      if (stop == _Stopped.onceQueued || stop == _Stopped.sentOffline) {
        // As the app has it: the service ends a turn that came to wait.
        await turns.dispose();
        final queued = QueuedCompletionsService(runtime.container, events);
        addTearDown(queued.dispose);
        turns = TurnsService(runtime.container, events, queued: queued);
        addTearDown(turns.dispose);
        chats.turns = turns;
        addTearDown(
          events.tap((event, _, payload) {
            if (event == ConduitEvents.turnFinished &&
                payload['queued'] == true &&
                !handedOff.isCompleted) {
              handedOff.complete();
            }
          }),
        );
      }
      await owui.close();
      if (stop == _Stopped.sentOffline) await goOffline();

      final sent = await turns.send(
        SendTurn(chatId: chatId, text: 'And the tide?', model: 'kiln-model'),
      );
      chatId = sent.chatId;
      check(await waits()).isTrue();
      check(await shown()).deepEquals([...before, 'And the tide?', '']);
      if (stop == _Stopped.asItComesToWait || stop == _Stopped.onceQueued) {
        await goOffline();
        if (stop == _Stopped.onceQueued) await handedOff.future;
        check(turns.isRunning(sent.chatId))
            .equals(stop == _Stopped.asItComesToWait);
      }

      // Its turn can have begun before it is seen to wait.
      if (stop == _Stopped.sentOffline && turns.isRunning(sent.chatId)) {
        await handedOff.future;
      }

      final empty = <Object?>[];
      final untap = events.tap((event, _, payload) {
        if (event != ConduitEvents.turnFinished) return;
        empty.add(payload['stoppedEmpty']);
      });
      await turns.stop(sent.chatId);
      untap();
      check(empty)
          .deepEquals([
            if (stop == _Stopped.atOnce || stop == _Stopped.asItComesToWait) true,
          ]);
      check(await waits()).isFalse();
      check(await shown()).deepEquals([...before, 'And the tide?']);

      final again = await turns.edit(
        EditTurn(
          chatId: sent.chatId,
          messageId: sent.userMessageId,
          text: 'And the tide?',
          model: 'kiln-model',
        ),
      );
      check(again.chatId).equals(sent.chatId);
      check(await waits()).isTrue();
      check(await shown()).deepEquals([...before, 'And the tide?', '']);
    });
  }

  test('quitting as a message comes to wait leaves it waiting', () async {
    await modelsRead();
    final db = runtime.container.read(appDatabaseProvider)!;
    await owui.close();
    final sent = await turns.send(
      const SendTurn(text: 'And the tide?', model: 'kiln-model'),
    );
    await runtime.container.setOnline(false);
    check(turns.isRunning(sent.chatId)).isTrue();
    await turns.dispose();
    check(await db.outboxDao.chatQueueWithCompletions(sent.chatId)).isNotEmpty();
  });
}
