@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/realtime_call/chat_bridge_call_host.dart';
import 'package:conduit_core/features/hermes/services/hermes_local_document_trust_store.dart'
    show kHermesConnectionIdentityMetadataKey;
import 'package:conduit_core/features/push/providers/push_providers.dart'
    show hermesSessionWatchWithoutPush;
import 'package:conduit_core/providers/app_providers.dart'
    show activeConversationProvider;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import 'support/call_window.dart';
import 'support/fake_hermes_gateway.dart';
import 'support/fake_hermes_server.dart';
import 'support/core.dart';

/// A voice call in a Hermes chat, as the phone allows one: the core admits
/// a Hermes model while its connection is usable (`composer.options`
/// `voiceCall`, which the call button follows), and the call is a Standard
/// one: what was said goes to the chat's Hermes session as a turn, and the
/// answer is said. The core runs as the Mac's daemon does: it holds no push
/// subscription, watches the Hermes turns it starts, and ends a chat's watch
/// when a call answers in it.
void main() {
  late Directory temporary;
  late CoreRuntime runtime;
  late FakeHermesServer hermesServer;
  late EventBus events;
  late HermesService hermes;
  late TurnsService turns;
  late SpeechService speech;
  late CallsService calls;

  // Each test changes the connection and the model: each has its own core.
  setUp(() async {
    temporary = Directory.systemTemp.createTempSync('hermes-calls-test');
    runtime = await startTestCore(
      temporary,
      overrides: hermesSessionWatchWithoutPush(),
    );
    hermesServer = await FakeHermesServer.start();
    events = EventBus();
    hermes = HermesService(runtime.container, events: events);
    turns = TurnsService(
      runtime.container,
      events,
      uiRequests: UiRequestsService(events),
      hermes: hermes,
    );
    speech = SpeechService(
      runtime.container,
      events: events,
      voice: VoiceService(runtime.container),
    );
    calls = CallsService(
      runtime.container,
      events: events,
      turns: turns,
      ports: runtime.calls,
      speech: speech,
    );
  });

  tearDown(() async {
    await calls.dispose();
    await speech.dispose();
    await turns.dispose();
    await hermesServer.close();
    await runtime.dispose();
    temporary.deleteSync(recursive: true);
  });

  test('a Standard call in a Hermes chat goes to its session', () async {
    await hermes.saveSettings(
      HermesSettingsEdit(
        baseUrl: hermesServer.baseUrl,
        apiKey: hermesServer.key,
      ),
    );
    final models = ModelsService(runtime.container);
    ModelSummary? agent;
    final deadline = DateTime.now().add(const Duration(seconds: 20));
    while (agent == null && DateTime.now().isBefore(deadline)) {
      agent = (await models.list()).models
          .where((m) => m.id.startsWith('hermes:agent:'))
          .firstOrNull;
      if (agent == null) {
        await Future<void>.delayed(const Duration(milliseconds: 200));
      }
    }
    expect(agent, isNotNull);
    await models.select(agent!.id);

    // The core admits a call with the Hermes model.
    final composer = ComposerService(runtime.container);
    expect((await composer.options()).voiceCall, isTrue);

    // A Hermes chat.
    final finished = <TurnFinished>[];
    events.attach('probe', (envelope) {
      if (envelope.event == ConduitEvents.turnFinished) {
        finished.add(TurnFinished.fromJson(envelope.payload));
      }
    });
    addTearDown(() => events.detach('probe'));
    final first = await turns.send(
      SendTurn(text: 'Hello Hermes', model: agent.id),
    );
    final chatId = first.chatId;
    expect(chatId, startsWith('local:hermes_'));
    final sessionId = chatId.substring('local:hermes_'.length);
    await _until(() => finished.isNotEmpty);
    // Watched, on this Hermes and with its key (the fake refuses any
    // other), for the phones subscribed to it.
    final watch = {'op': 'watch', 'session_id': sessionId, 'ttl': 21600};
    expect(hermesServer.pluginOps, isNotEmpty);
    expect(hermesServer.pluginOps, everyElement(watch));
    final watchedBeforeCall = hermesServer.pluginOps.length;

    // A call in it: Standard (this Hermes has no realtime voice), its
    // words to the session, its answer said.
    final window = CallWindow(events, calls, speech);
    addTearDown(() => events.detach('window'));
    await calls.start(CallStart(chatId: chatId, model: agent.id));
    await window.until(() => window.listens.isNotEmpty);
    await window.until(() => window.last?.phase == CallPhase.listening);
    expect(window.last!.mode, CallMode.standard);
    expect(window.last!.chatId, chatId);
    window.say(window.listens.single.listen, 'Which way is the tide going');
    await window.until(
      () => window.spoken.join(' ').contains('Which way is the tide going'),
    );
    final asked = hermesServer.runRequests.last;
    expect(asked['session_id'], sessionId);
    expect(jsonEncode(asked), contains('Which way is the tide going'));
    // Said: it listens again. The call's turn ends the chat's watch: its
    // answer was heard.
    await window.until(() => window.listens.length == 2);
    expect(hermesServer.pluginOps.skip(watchedBeforeCall), [
      {'op': 'unwatch', 'session_id': sessionId},
    ]);
    final ended = await calls.end();
    expect(ended.chatId, chatId);

    // Opened again it still says whose it is, for a call once another
    // connection is in use.
    final reopening = TurnsService(runtime.container, events, hermes: hermes);
    final held = await reopening.holdForCall(chatId: chatId, model: agent.id);
    final open = held.scope.container.read(activeConversationProvider)!;
    expect(hermes.connection.identity, isNotNull);
    expect(
      open.metadata[kHermesConnectionIdentityMetadataKey],
      hermes.connection.identity,
    );
    held.release();
    await reopening.dispose();

    // The same words typed ask the same, but for the turns before them.
    final runs = hermesServer.runRequests.length;
    final typed = Completer<TurnFinished>();
    events.attach('typed', (envelope) {
      if (envelope.event == ConduitEvents.turnFinished) {
        typed.complete(TurnFinished.fromJson(envelope.payload));
      }
    });
    addTearDown(() => events.detach('typed'));
    await turns.send(
      SendTurn(
        chatId: chatId,
        text: 'Which way is the tide going',
        model: agent.id,
      ),
    );
    expect((await typed.future).ok, isTrue);
    expect(hermesServer.runRequests, hasLength(runs + 1));
    Map<String, dynamic> alone(Map<String, dynamic> run) =>
        {...run}..remove('conversation_history');
    expect(alone(hermesServer.runRequests.last), alone(asked));

    // Hermes turned off: no call with its model.
    await hermes.saveSettings(
      HermesSettingsEdit(
        enabled: false,
        baseUrl: hermesServer.baseUrl,
        apiKey: hermesServer.key,
      ),
    );
    expect((await composer.options()).voiceCall, isFalse);
  });

  test('a name picked reaches a running Hermes turn as it reads', () async {
    final gateway = await FakeHermesGateway.start();
    addTearDown(gateway.close);
    gateway.rest['GET /api/sessions/stored-1/messages'] = (_, _) =>
        (200, {'messages': <Object?>[]});
    gateway.answers['config.get'] = (_) => {'value': 'medium'};
    final started = Completer<void>();
    gateway.answers['prompt.submit'] = (params) {
      final session = params['session_id'] as String;
      scheduleMicrotask(() {
        gateway.event(session, 'message.start', {});
        started.complete();
      });
      return {'status': 'streaming'};
    };
    gateway.answers['session.steer'] = (_) => {'status': 'queued'};
    await hermes.saveSettings(
      HermesSettingsEdit(
        enabled: true,
        baseUrl: gateway.baseUrl,
        mode: 'desktop',
        legacyToken: 'token',
      ),
    );
    final models = ModelsService(runtime.container);
    final agent = (await models.list()).models.firstWhere(
      (model) => model.id.startsWith('hermes:'),
    );
    await models.select(agent.id);
    const chat = 'local:hermes_stored-1';
    await turns.holdScope(chat);
    addTearDown(() => turns.releaseScope(chat));
    await turns.send(SendTurn(chatId: chat, text: 'Go', model: agent.id));
    await started.future;

    await turns.steer(
      const SteerTurn(
        chatId: chat,
        text: 'Ask @Tide first',
        mentions: [
          ComposerMentionDto(start: 4, end: 9, id: 'tide', label: 'Tide'),
        ],
      ),
    );
    check(gateway.paramsOf('session.steer').single['text'])
        .equals('Ask @Tide first');
  });

  // A call's turn is a typed turn with speech around it: the session's agent
  // answers both with its own tools.
  test('a call asks a Desktop Gateway what the same words typed ask', () async {
    final gateway = await FakeHermesGateway.start();
    addTearDown(gateway.close);
    gateway.rest['GET /api/sessions/stored-1/messages'] = (_, _) =>
        (200, {'messages': <Object?>[]});
    gateway.answers['config.get'] = (_) => {'value': 'medium'};
    gateway.answers['prompt.submit'] = (params) {
      final session = params['session_id'] as String;
      scheduleMicrotask(() {
        gateway
          ..event(session, 'message.start', {})
          ..event(session, 'message.complete', {'text': 'Going out.'})
          ..event(session, 'session.info', {'running': false});
      });
      return {'status': 'streaming'};
    };
    await hermes.saveSettings(
      HermesSettingsEdit(
        enabled: true,
        baseUrl: gateway.baseUrl,
        mode: 'desktop',
        legacyToken: 'token',
      ),
    );
    final models = ModelsService(runtime.container);
    final agent = (await models.list()).models.firstWhere(
      (model) => model.id.startsWith('hermes:'),
    );
    await models.select(agent.id);
    const chat = 'local:hermes_stored-1';
    const words = 'Which way is the tide going';
    final scope = await turns.holdScope(chat);
    addTearDown(() => turns.releaseScope(chat));
    List<Map<String, dynamic>> submits() => gateway.paramsOf('prompt.submit');

    final finished = Completer<void>();
    events.attach('probe', (envelope) {
      if (envelope.event == ConduitEvents.turnFinished) finished.complete();
    });
    addTearDown(() => events.detach('probe'));
    await turns.send(SendTurn(chatId: chat, text: words, model: agent.id));
    await finished.future;
    events.detach('probe');
    final typed = submits().single;

    final window = CallWindow(events, calls, speech);
    addTearDown(() => events.detach('window'));
    await calls.start(CallStart(chatId: chat, model: agent.id));
    await window.until(() => window.last?.phase == CallPhase.listening);
    window.say(window.listens.single.listen, words);
    await window.until(() => window.listens.length == 2);
    await calls.end();
    expect(submits(), [typed, typed]);

    // A realtime call's hand-over says where it came from, and no more.
    final host = Provider(
      (ref) => ChatBridgeCallHost(ref, onNotice: (_) {}),
    );
    final call = ProviderContainer(
      parent: scope,
      overrides: [
        host.overrideWith((ref) => ChatBridgeCallHost(ref, onNotice: (_) {})),
      ],
    );
    addTearDown(call.dispose);
    final submitted = Completer<void>();
    gateway.answers['prompt.submit'] = (_) {
      submitted.complete();
      return {'status': 'streaming'};
    };
    final turn = await call.read(host).delegate(
      words,
      userVoice: const {'call_id': 'call'},
      spokenContext: 'User: $words',
    );
    await submitted.future;
    expect(submits().last, {
      ...typed,
      'surface': 'voice-live',
      'voice_context': 'User: $words',
    });

    final ended = turn.changes.drain<void>();
    gateway
      ..event('rt-stored-1', 'message.start', {})
      ..event('rt-stored-1', 'message.complete', {'text': 'Going out.'})
      ..event('rt-stored-1', 'session.info', {'running': false});
    await ended;
  });
}

Future<void> _until(bool Function() done) async {
  final deadline = DateTime.now().add(const Duration(seconds: 20));
  while (!done()) {
    if (DateTime.now().isAfter(deadline)) fail('timed out');
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}
