@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/database_provider.dart'
    show openWebUiCertifiedDatabaseServerProvider;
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
}
