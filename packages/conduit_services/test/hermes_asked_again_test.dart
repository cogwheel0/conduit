@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show chatMessagesProvider;
import 'package:conduit_core/features/hermes/services/hermes_desktop_transport.dart'
    show kHermesCanonicalGatewayProtocol;
import 'package:conduit_core/models/chat_message.dart' show ChatMessage;
import 'package:conduit_core/models/model.dart' show Model;
import 'package:conduit_core/providers/app_providers.dart' show modelsProvider;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_hermes_gateway.dart';

const chat = 'local:hermes_sess-1';

/// The services of a Mac that has Hermes's chat of one question open.
Future<
  ({
    CoreRuntime runtime,
    FakeHermesGateway gateway,
    HermesService hermes,
    TurnsService turns,
    List<String> told,
    Completer<String> agent,
    List<ChatMessage> before,
    ProviderContainer scope,
  })
>
_opened({bool authority = false}) async {
  final folder = Directory.systemTemp.createTempSync('hermes-regenerate');
  addTearDown(() => folder.deleteSync(recursive: true));
  final runtime = await startTestCore(folder);
  addTearDown(runtime.dispose);
  final gateway = await FakeHermesGateway.start();
  addTearDown(gateway.close);
  gateway.rest['GET /api/sessions/sess-1/messages'] = (uri, _) => (
    200,
    {
      'session_id': 'sess-1',
      'messages': [
        {'id': 1, 'role': 'user', 'content': 'Which tide?'},
        {'id': 2, 'role': 'assistant', 'content': 'The low one.'},
      ],
    },
  );
  if (authority) {
    gateway.ready = {'session_authority': true};
    gateway.answers['session.resume'] = (_) => {
      'session_id': 'sess-1',
      'stored_session_id': 'sess-1',
      'messages': const <Object?>[],
      'message_count': 2,
      'running': false,
      'authority_epoch': 1,
      'replay_epoch': 'epoch-1',
      'last_sequence': 0,
      'subscription_id': 'sub-1',
      'revision': 3,
      'execution_generation': 2,
      'pending': const <Object?>[],
      'prompts': const <Object?>[],
      'info': {'desktop_protocol': kHermesCanonicalGatewayProtocol},
    };
  }
  gateway.answers['config.get'] = (_) => {'value': 'medium'};
  gateway.answers['model.options'] = (_) => {
    'providers': [
      {
        'slug': 'synthetic',
        'name': 'Synthetic',
        'authenticated': true,
        'models': ['tides-large'],
      },
    ],
  };
  gateway.answers['prompt.submit'] = (_) =>
      const FakeRpcRefusal(4009, 'session_busy');
  final events = EventBus();
  final broker = UiRequestsService(events);
  runtime.uiRequests.attach(broker);
  final hermes = HermesService(runtime.container, events: events);
  final turns = TurnsService(
    runtime.container,
    events,
    uiRequests: broker,
    hermes: hermes,
  );
  addTearDown(turns.dispose);
  runtime.uiRequests.hermesChatOf = turns.hermesChatOf;
  // A window that keeps the model wherever it is asked.
  events.attach('w1', (event) {
    if (event.event != ConduitEvents.uiRequest) return;
    final request = UiRequest.fromJson(event.payload);
    scheduleMicrotask(
      () => broker.respond(
        UiResponse(requestId: request.requestId, choice: 'deny'),
      ),
    );
  });
  final told = <String>[];
  events.tap((event, _, _) {
    if (event.startsWith('turn.')) told.add(event);
  });
  final agent = Completer<String>();
  runtime.container.listen<AsyncValue<List<Model>>>(modelsProvider, (
    _,
    next,
  ) {
    final model = next.value
        ?.where((model) => model.id.startsWith('hermes:agent:desktop:'))
        .firstOrNull;
    if (model != null && !agent.isCompleted) agent.complete(model.id);
  });
  await hermes.saveSettings(
    HermesSettingsEdit(
      baseUrl: gateway.baseUrl,
      mode: 'desktop',
      desktopAuthKind: 'legacyToken',
      legacyToken: 'token',
    ),
  );
  final before = (await turns.readChat(chat)).messages;
  final scope = await turns.holdScope(chat);
  addTearDown(() => turns.releaseScope(chat));
  return (
    runtime: runtime,
    gateway: gateway,
    hermes: hermes,
    turns: turns,
    told: told,
    agent: agent,
    before: before,
    scope: scope,
  );
}

/// Regenerate and Edit in a Hermes chat: the turn starts once Hermes has the question,
/// so a window hears of one that it doesn't take as refused, and has the old answer.
void main() {
  for (final (what, refuses, edits) in [
    ('a regenerate that Hermes refuses', true, false),
    ('a regenerate that Stop ends', false, false),
    ('an edit that Hermes refuses', true, true),
  ]) {
    test('$what is refused, and the old answer is there', () async {
      final (:runtime, :gateway, :hermes, :turns, :told, :agent, :before, :scope) =
          await _opened();
      final history = (
        matches: (Object? _) => true,
        arrived: Completer<void>(),
        release: Completer<void>(),
      );
      gateway.holds['GET /api/sessions/sess-1/messages'] = history;
      final model = await agent.future;
      final refused = check(
        edits
            ? turns.edit(
                EditTurn(
                  chatId: chat,
                  messageId: before.first.id,
                  text: 'Which wind?',
                  model: model,
                ),
              )
            : turns.regenerate(
                RegenerateTurn(
                  chatId: chat,
                  messageId: before.last.id,
                  model: model,
                ),
              ),
      ).throws<RpcError>(
        (it) => it.has((it) => it.args['reason'], 'reason').equals(
          refuses ? null : 'stopped',
        ),
      );
      await history.arrived.future;
      check(scope.read(chatMessagesProvider).last.isStreaming).isTrue();
      if (!refuses) {
        final ended = Completer<void>();
        scope.listen(chatMessagesProvider, (_, messages) {
          final answer = messages.lastOrNull;
          if (answer?.isStreaming ?? true) return;
          if (!ended.isCompleted) ended.complete();
        });
        turns.stop(chat).ignore();
        await ended.future;
      }
      history.release.complete();
      await refused;
      check(told).isEmpty();
      check(gateway.paramsOf('prompt.submit')).length.equals(refuses ? 1 : 0);
      final after = (await turns.readChat(chat)).messages;
      check(after.map((message) => message.content))
          .deepEquals(['Which tide?', 'The low one.']);
    });
  }

  // A window can press both while its chat is still read.
  for (final (edits, authority, stopFirst) in [
    for (final edits in [false, true])
      for (final authority in [false, true])
        for (final stopFirst in [false, true]) (edits, authority, stopFirst),
  ]) {
    test('while its chat opens, ${edits ? 'an edit' : 'a regenerate'} '
        '${stopFirst ? 'pressed after Stop goes out' : 'that Stop follows sends nothing'}'
        '${authority ? ' to a session authority' : ''}', () async {
      final (:runtime, :gateway, :hermes, :turns, :told, :agent, :before, :scope) =
          await _opened(authority: authority);
      final model = await agent.future;
      // Another process, which has the chat not open yet.
      final fresh = TurnsService(runtime.container, EventBus(), hermes: hermes);
      addTearDown(fresh.dispose);
      final opening = (
        matches: (Object? _) => true,
        arrived: Completer<void>(),
        release: Completer<void>(),
      );
      gateway.holds['GET /api/sessions/sess-1/messages?order=latest'] = opening;
      final read = fresh.holdScope(chat);
      await opening.arrived.future;
      Future<void> ask() => check(
        edits
            ? fresh.edit(
                EditTurn(
                  chatId: chat,
                  messageId: before.first.id,
                  text: 'Which wind?',
                  model: model,
                ),
              )
            : fresh.regenerate(
                RegenerateTurn(
                  chatId: chat,
                  messageId: before.last.id,
                  model: model,
                ),
              ),
      ).throws<RpcError>(
        // This Hermes refuses what it gets.
        (it) => it
            .has((it) => it.args['reason'], 'reason')
            .equals(stopFirst ? null : 'stopped'),
      );
      final Future<void> stopped, ended;
      if (stopFirst) {
        stopped = fresh.stop(chat);
        ended = ask();
      } else {
        ended = ask();
        stopped = fresh.stop(chat);
      }
      await pumpEventQueue();
      opening.release.complete();
      await read;
      await stopped;
      await ended;
      await pumpEventQueue();
      check(gateway.paramsOf('prompt.submit')).length.equals(stopFirst ? 1 : 0);
      if (!stopFirst) check(gateway.paramsOf('session.mutate')).isEmpty();
      fresh.releaseScope(chat);
    }, timeout: const Timeout(Duration(seconds: 20)));
  }

  // The Mac's Stop. Hermes keeps the question and its answer, as it hears of nothing.
  for (final (edits, authority, at) in [
    for (final edits in [false, true])
      for (final authority in [false, true])
        for (final at in ['the press', 'its history']) (edits, authority, at),
  ]) {
    test('${edits ? 'an edit' : 'a regenerate'} stopped at $at sends nothing'
        '${authority ? ' to a session authority' : ''}', () async {
      final (:runtime, :gateway, :hermes, :turns, :told, :agent, :before, :scope) =
          await _opened(authority: authority);
      final model = await agent.future;
      final history = (
        matches: (Object? _) => true,
        arrived: Completer<void>(),
        release: Completer<void>(),
      );
      gateway.holds['GET /api/sessions/sess-1/messages'] = history;
      final ended = check(
        edits
            ? turns.edit(
                EditTurn(
                  chatId: chat,
                  messageId: before.first.id,
                  text: 'Which wind?',
                  model: model,
                ),
              )
            : turns.regenerate(
                RegenerateTurn(
                  chatId: chat,
                  messageId: before.last.id,
                  model: model,
                ),
              ),
      ).throws<RpcError>(
        (it) => it.has((it) => it.args['reason'], 'reason').equals('stopped'),
      );
      if (at == 'its history') await history.arrived.future;
      await turns.stop(chat);
      await ended;
      final after = (await turns.readChat(chat)).messages;
      check(after.map((message) => message.content))
          .deepEquals(['Which tide?', 'The low one.']);
      if (at == 'its history') history.release.complete();
      await pumpEventQueue();
      check([
        for (final (method, _) in gateway.calls)
          if (method.startsWith('prompt.') ||
              method.startsWith('session.') && method != 'session.resume')
            method,
      ]).isEmpty();
      check(told).isEmpty();
      check(turns.isRunning(chat)).isFalse();
    }, timeout: const Timeout(Duration(seconds: 20)));
  }

  test('a regenerate ends where Hermes\'s settings change before it is sent', () async {
    final (:runtime, :gateway, :hermes, :turns, :told, :agent, :before, :scope) =
        await _opened();
    final history = (
      matches: (Object? _) => true,
      arrived: Completer<void>(),
      release: Completer<void>(),
    );
    final model = await agent.future;
    gateway.holds['GET /api/sessions/sess-1/messages'] = history;
    final ended = check(
      turns.regenerate(
        RegenerateTurn(chatId: chat, messageId: before.last.id, model: model),
      ),
    ).throws<RpcError>();
    await history.arrived.future;
    final other = await FakeHermesGateway.start();
    addTearDown(other.close);
    await hermes.saveSettings(
      HermesSettingsEdit(
        baseUrl: other.baseUrl,
        mode: 'desktop',
        desktopAuthKind: 'legacyToken',
        legacyToken: 'token',
      ),
    );
    history.release.complete();
    await ended;
    check(turns.isRunning(chat)).isFalse();
    check(gateway.paramsOf('prompt.submit')).isEmpty();
  }, timeout: const Timeout(Duration(seconds: 20)));

  test('a regenerate whose model switch is declined ends with the note on it, and '
      'the chat goes on', () async {
    final (:runtime, :gateway, :hermes, :turns, :told, :agent, :before, :scope) =
        await _opened();
    gateway.answers['config.set'] = (_) => {
      'confirm_required': true,
      'confirm_message': 'It costs more.',
    };
    final model = await agent.future;
    await turns.regenerate(
      RegenerateTurn(chatId: chat, messageId: before.last.id, model: model),
    );
    await pumpEventQueue();
    check(told).contains('turn.completed');
    check(turns.isRunning(chat)).isFalse();
    check(gateway.paramsOf('prompt.submit')).isEmpty();
  }, timeout: const Timeout(Duration(seconds: 20)));
}
