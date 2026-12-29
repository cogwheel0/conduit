@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/direct_connections/services/direct_model_registry.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_owui_auth_server.dart';
import 'support/scripted_openai.dart';
import 'support/window.dart';

/// A chat a Direct connection keeps on the device, with a server's model asked
/// for in it.
void main() {
  test('Send, Edit and Regenerate say why, and change nothing, signed out of '
      'the server too', () async {
    final temporary = Directory.systemTemp.createTempSync('device-chat');
    addTearDown(() => temporary.deleteSync(recursive: true));
    final runtime = await startTestCore(temporary);
    addTearDown(runtime.dispose);
    final provider = await ScriptedOpenAi.start();
    addTearDown(provider.close);
    final owui = await FakeOwuiAuthServer.start(
      users: const {
        'ada@example.com': (id: 'user-ada', name: 'Ada', password: 'pw-ada'),
      },
    );
    addTearDown(owui.close);
    owui.models = const <String>['harbor-model'];
    final events = EventBus();
    final turns = TurnsService(runtime.container, events);
    addTearDown(turns.dispose);
    final chats = ChatsService(runtime.container, events: events);
    addTearDown(chats.dispose);
    final accounts = AccountsService(
      runtime.container,
      events: events,
      turns: turns,
    );
    addTearDown(accounts.dispose);
    final auth = AuthService(runtime.container);
    addTearDown(auth.dispose);
    await accounts.add(
      AddAccount(
        server: ServerDraft(name: 'Lab', url: owui.url),
        force: true,
      ),
    );
    await auth.loginWithPassword(
      const PasswordLogin(username: 'ada@example.com', password: 'pw-ada'),
    );
    final direct = DirectService(runtime.container);
    await direct.setHistory(localOnly: true);
    final saved = await direct.save(
      DirectConnectionEdit(
        name: 'Scripted',
        kind: DirectKind.openai,
        baseUrl: provider.baseUrl,
        manualModelIds: const <String>['scripted-model'],
      ),
    );
    final first = await turns.send(
      SendTurn(
        model: DirectModelId.encode(
          saved.connections.single.id,
          'scripted-model',
        ),
        text: 'When is low tide?',
      ),
    );
    check(first.chatId).startsWith('direct-local:');
    final answered = Completer<void>();
    events.attach('window', (envelope) {
      if (envelope.event == ConduitEvents.turnFinished &&
          !answered.isCompleted) {
        answered.complete();
      }
    });
    subscribeWindow(events, turns, 'window', <String>[first.chatId]);
    await answered.future;
    await turns.settled(first.chatId);
    Future<List<String>> stored() async => [
      for (final message in (await chats.get(first.chatId))!.messages)
        message.content,
    ];
    var before = await stored();
    check(before).length.equals(2);
    var asked = provider.requests.length;

    final turnsOnTheServer = <(String, Future<Object?> Function())>[
      (
        'Send',
        () => turns.send(
          SendTurn(
            chatId: first.chatId,
            model: 'harbor-model',
            text: 'And high tide?',
          ),
        ),
      ),
      (
        'Edit',
        () => turns.edit(
          EditTurn(
            chatId: first.chatId,
            messageId: first.userMessageId,
            text: 'When is high tide?',
            model: 'harbor-model',
          ),
        ),
      ),
      (
        'Regenerate',
        () => turns.regenerate(
          RegenerateTurn(
            chatId: first.chatId,
            messageId: first.assistantMessageId,
            model: 'harbor-model',
          ),
        ),
      ),
    ];
    Future<void> refused(String what, Future<Object?> Function() turn) async {
      await check(because: what, turn()).throws<RpcError>(
        (it) => it
          ..has((e) => e.code, 'code').equals(ConduitErrorCodes.unsupported)
          ..has((e) => e.args, 'args')
              .deepEquals({'reason': 'directChatOtherModel'}),
      );
      check(because: what, await stored()).deepEquals(before);
    }

    for (final (what, turn) in turnsOnTheServer) {
      await refused(what, turn);
    }

    // So is a queued message whose own model went away meanwhile, once the
    // server's is picked for it.
    final models = ModelsService(runtime.container, scopeOf: turns.scopeOf);
    addTearDown(models.dispose);
    turns.modelNow = models.modelFor;
    final held = Completer<void>();
    final refusals = <String, Completer<QueueState>>{
      'model': Completer(),
      'reason': Completer(),
    };
    events.tap((event, _, payload) {
      if (event != ConduitEvents.queueChanged) return;
      final queue = QueueState.fromJson(payload);
      if (queue.held && !held.isCompleted) held.complete();
      if (!queue.admissionFailed) return;
      final told = refusals[queue.refusalArgs?.keys.single];
      if (told?.isCompleted == false) told!.complete(queue);
    });
    final running = provider.asked('hold:tide Spring tides?');
    await turns.send(
      SendTurn(
        chatId: first.chatId,
        model: DirectModelId.encode(
          saved.connections.single.id,
          'scripted-model',
        ),
        text: 'hold:tide Spring tides?',
      ),
    );
    await running;
    // Kept as it was picked: which model it goes to is not known yet.
    turns.queueAdd(
      QueueAdd(
        chatId: first.chatId,
        text: 'And @neap tides?',
        mentions: const [
          ComposerMentionDto(start: 4, end: 15, id: 'n', label: 'neap tides'),
        ],
      ),
    );
    await direct.remove(saved.connections.single.id);
    await held.future;
    turns.queueRetry(QueueRetry(id: first.chatId));
    await refusals['model']!.future;
    await models.select('harbor-model', chatId: first.chatId);
    turns.queueRetry(QueueRetry(id: first.chatId));
    final queue = await refusals['reason']!.future;
    check(queue.drafts.single)
      ..has((d) => d.text, 'text').equals('And <@M:n|neap tides>?')
      ..has((d) => d.shownText, 'as drawn').equals('And @neap tides?');
    check(queue.refusalArgs)
        .isNotNull()
        .deepEquals({'reason': 'directChatOtherModel'});
    turns.queueRemove(
      QueueDraftRef(chatId: first.chatId, draftId: queue.drafts.single.id),
    );
    await turns.settled(first.chatId);
    before = await stored();
    check(before).length.equals(4);
    asked = provider.requests.length;

    final account = (await accounts.list()).activeAccountId!;
    check(await auth.endSessionToSignInAgain(account)).isTrue();
    for (final (what, turn) in turnsOnTheServer) {
      await refused('$what, signed out', turn);
    }
    await refused(
      'a call, signed out',
      () => turns.holdForCall(chatId: first.chatId, model: 'harbor-model'),
    );
    // A chat of the server's still asks for the sign-in.
    await check(
      turns.send(const SendTurn(model: 'harbor-model', text: 'Hello?')),
    ).throws<RpcError>(
      (it) => it.has((e) => e.args, 'args').deepEquals({
        'backend': 'openWebUi',
        'reason': 'openWebUiSignedOut',
      }),
    );
    check(provider.requests).length.equals(asked);
  });
}
