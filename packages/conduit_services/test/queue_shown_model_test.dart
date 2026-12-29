@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/direct_connections/services/direct_model_registry.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show activeServerProvider;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_owui_auth_server.dart';
import 'support/scripted_openai.dart';
import 'support/window.dart';

/// An Open WebUI chat whose running answer came from a model of another kind
/// than the one it shows (an `@` model, Regenerate With): a message queued
/// behind it is judged for the model shown, which it goes to.
void main() {
  const chatId = 'chat-kiln';
  const note = ContextAttachmentDto(
    id: 'note-1',
    kind: ContextAttachmentKind.note,
    name: 'Glaze notes',
  );
  late FakeOwuiAuthServer owui;
  late ScriptedOpenAi provider;
  late TurnsService turns;
  late ModelsService models;
  late String direct;

  setUp(() async {
    final temporary = Directory.systemTemp.createTempSync('queue-shown-model');
    addTearDown(() => temporary.deleteSync(recursive: true));
    final runtime = await startTestCore(temporary);
    addTearDown(runtime.dispose);
    owui =
        await FakeOwuiAuthServer.start(
            users: const {
              'ada@example.com': (
                id: 'user-ada',
                name: 'Ada',
                password: 'pw-ada',
              ),
            },
          )
          ..models = const ['kettle-model'];
    addTearDown(owui.close);
    provider = await ScriptedOpenAi.start();
    addTearDown(provider.close);
    final events = EventBus();
    final accounts = AccountsService(runtime.container, events: events);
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
    await runtime.container.read(activeServerProvider.future);
    final saved = await DirectService(runtime.container).save(
      DirectConnectionEdit(
        name: 'Scripted',
        kind: DirectKind.openai,
        baseUrl: provider.baseUrl,
        manualModelIds: const <String>['scripted-model'],
      ),
    );
    direct = DirectModelId.encode(
      saved.connections.single.id,
      'scripted-model',
    );
    turns = TurnsService(runtime.container, events);
    addTearDown(turns.dispose);
    models = ModelsService(runtime.container, scopeOf: turns.scopeOf);
    addTearDown(models.dispose);
    turns.modelNow = models.modelFor;
    owui.chats.seed(chatId, userId: 'user-ada');
    events.attach('window', (_) {});
    subscribeWindow(events, turns, 'window', <String>[chatId]);
  });

  test('a note goes with a message for the Open WebUI model shown, though a '
      'Direct model writes the running answer', () async {
    await models.select('kettle-model', chatId: chatId);
    final running = provider.asked('hold:kiln Cone six is about');
    await turns.send(
      SendTurn(
        chatId: chatId,
        model: direct,
        text: 'hold:kiln Cone six is about',
      ),
    );
    await running;

    final queued = await turns.queueAddToShown(
      const QueueAdd(
        chatId: chatId,
        text: 'And the glaze?',
        context: <ContextAttachmentDto>[note],
      ),
    );
    check(queued.drafts.single.context.single.id).equals('note-1');
    // So is a skill, which only Open WebUI reads.
    final named = await turns.queueAddToShown(
      const QueueAdd(
        chatId: chatId,
        text: r'And $Tidy it',
        mentions: [
          ComposerMentionDto(
            start: 4,
            end: 9,
            id: 'sk1',
            label: 'Tidy',
            kind: MentionKind.skill,
          ),
        ],
      ),
    );
    check(named.drafts.last.text).equals(r'And <$sk1|Tidy> it');

    owui.chats.taskStarted = Completer<void>();
    provider.release('kiln');
    await owui.chats.taskStarted.future;
    check(owui.chats.completions.single['model']).equals('kettle-model');
    check(jsonEncode(owui.chats.completions.single)).contains(r'<$sk1|Tidy>');
    check(provider.requests).length.equals(1);
  });

  test('a note is refused with a message for the Direct model shown, though an '
      'Open WebUI model writes the running answer', () async {
    await models.select(direct, chatId: chatId);
    final hold = owui.chats.holdStream = Completer<void>();
    owui.chats.taskStarted = Completer<void>();
    await turns.send(
      const SendTurn(
        chatId: chatId,
        model: 'kettle-model',
        text: 'Is the kiln on?',
      ),
    );
    await owui.chats.taskStarted.future;

    await check(
      turns.queueAddToShown(
        const QueueAdd(
          chatId: chatId,
          text: 'And the glaze?',
          context: <ContextAttachmentDto>[note],
        ),
      ),
    ).throws<RpcError>(
      (e) =>
          e.has((e) => e.args['reason'], 'reason').equals('contextNotOffered'),
    );
    check(turns.queueGet(chatId).drafts).isEmpty();

    // A skill goes along by its name alone.
    await turns.queueAddToShown(
      const QueueAdd(
        chatId: chatId,
        text: r'And $Tidy it',
        mentions: [
          ComposerMentionDto(
            start: 4,
            end: 9,
            id: 'sk1',
            label: 'Tidy',
            kind: MentionKind.skill,
          ),
        ],
      ),
    );
    final asked = provider.asked(r'And $Tidy it');
    hold.complete();
    await asked;
  });
}
