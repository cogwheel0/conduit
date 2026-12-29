@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/database_provider.dart'
    show appDatabaseProvider, openWebUiCertifiedDatabaseServerProvider;
import 'package:conduit_core/providers/app_providers.dart'
    show defaultModelProvider, modelsProvider;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_owui_auth_server.dart';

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
    runtime = await startTestCore(temporary);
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
    await turns.settled(sent.chatId);
    final answer = (await chats.get(sent.chatId))!.messages.singleWhere(
      (m) => m.id == sent.assistantMessageId,
    );
    check(answer.content).equals('The kettle is on.');
  });

  for (final followUp in [false, true]) {
    test('Stop of a ${followUp ? 'follow-up' : 'first message'} that never '
        'reached the server leaves the question without an answer, and Edit '
        'sends its own words again', () async {
      // The model list is read, as a page has it by the time one can type.
      runtime.container
        ..listen(modelsProvider, (_, _) {})
        ..listen(defaultModelProvider, (_, _) {});
      await runtime.container.read(modelsProvider.future);
      await runtime.container.read(defaultModelProvider.future);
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
      await owui.close();

      final sent = await turns.send(
        SendTurn(chatId: chatId, text: 'And the tide?', model: 'kiln-model'),
      );
      chatId = sent.chatId;
      check(await waits()).isTrue();
      check(await shown()).deepEquals([...before, 'And the tide?', '']);

      final empty = <Object?>[];
      final untap = events.tap((event, _, payload) {
        if (event != ConduitEvents.turnFinished) return;
        empty.add(payload['stoppedEmpty']);
      });
      await turns.stop(sent.chatId);
      untap();
      check(empty).deepEquals([true]);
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
}
