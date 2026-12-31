@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/database_provider.dart'
    show openWebUiCertifiedDatabaseServerProvider;
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show chatMessagesProvider, hermesOpenTurnsProvider;
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart'
    show hermesApiServiceProvider;
import 'package:conduit_core/features/hermes/services/hermes_desktop_transport.dart'
    show kHermesCanonicalGatewayProtocol;
import 'package:conduit_core/features/push/providers/push_providers.dart'
    show hermesSessionWatchWithoutPush;
import 'package:conduit_core/ports/ports.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show activeChatIdsProvider, modelsProvider;
import 'package:conduit_core/sync/sync_engine.dart' show syncEngineProvider;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_hermes_gateway.dart';
import 'support/fake_hermes_server.dart';
import 'support/fake_owui_auth_server.dart';
import 'support/window.dart';

/// The Mac's helper process and one window, over what an earlier one stored.
final class _Mac {
  _Mac._(
    this.runtime,
    this.events,
    this.requests,
    this.hermes,
    this.turns,
    this.chats,
  );

  final CoreRuntime runtime;
  final EventBus events;
  final UiRequestsService requests;
  final HermesService hermes;
  final TurnsService turns;
  final ChatsService chats;
  final asked = <UiRequest>[];
  final told = StreamController<EventEnvelope>.broadcast();

  static Future<_Mac> start(
    Directory folder,
    KeyValueStore preferences,
    SecureKeyValueStore secrets,
  ) async {
    final runtime = await startTestCore(
      folder,
      preferences: preferences,
      secureStore: secrets,
      overrides: hermesSessionWatchWithoutPush(),
    );
    final container = runtime.container;
    final events = EventBus();
    final broker = UiRequestsService(events);
    runtime.window.uiRequests.attach(broker);
    final hermes = HermesService(container, events: events);
    final turns = TurnsService(
      container,
      events,
      uiRequests: broker,
      hermes: hermes,
    );
    turns.hermesCards = HermesCardsService(
      container,
      events,
      hold: turns.holdScope,
      release: turns.releaseScope,
      uiRequests: broker,
      connection: hermes.connection,
    );
    final chats = ChatsService(
      container,
      events: events,
      hermes: hermes,
      temporary: turns.temporary,
    )..turns = turns;
    final mac = _Mac._(runtime, events, broker, hermes, turns, chats);
    events.attach('window', (envelope) {
      mac.told.add(envelope);
      if (envelope.event == ConduitEvents.uiRequest) {
        mac.asked.add(UiRequest.fromJson(envelope.payload));
      }
    });
    container.listen(hermesOpenTurnsProvider, (_, _) {});
    return mac;
  }

  Future<void> accountOpen() async {
    final open = Completer<void>();
    final watch = runtime.container.listen<String?>(
      openWebUiCertifiedDatabaseServerProvider,
      (_, next) {
        if (next != null && !open.isCompleted) open.complete();
      },
      fireImmediately: true,
    );
    await open.future.timeout(const Duration(seconds: 10));
    watch.close();
  }

  Future<void> quit() async {
    events.detach('window');
    requests.onWindowsChanged();
    await pumpEventQueue(times: 200);
    turns.hermesCards?.dispose();
    await turns.dispose();
    chats.dispose();
    hermes.dispose();
    await runtime.dispose();
  }
}

void main() {
  for (final atGateway in [true, false]) {
    for (final inAccount in [true, false]) {
      for (final (stops, looks) in [
        (true, false),
        (false, false),
        if (inAccount) (false, true),
      ]) {
        test('an answer that goes on is followed after a start, '
            '${stops ? 'and Stop reaches Hermes' : 'to its end'}, '
            '${atGateway ? 'at a gateway' : 'at an API server'}, in '
            '${inAccount ? 'an Open WebUI chat' : 'a Hermes chat'}'
            '${looks ? ' that is looked at for another device' : ''}', () async {
          final folder = Directory.systemTemp.createTempSync('hermes-start');
          addTearDown(() => folder.deleteSync(recursive: true));
          final preferences = InMemoryKeyValueStore();
          final secrets = InMemorySecureKeyValueStore();
          final owui = await FakeOwuiAuthServer.start(
            users: const {
              'ada@example.com': (
                id: 'user-ada',
                name: 'Ada',
                password: 'pw-ada',
              ),
            },
          );
          addTearDown(owui.close);
          owui.models = const <String>['harbor-model'];
          final gateway = await FakeHermesGateway.start();
          addTearDown(gateway.close);
          final rows = <Map<String, Object?>>[];
          final prompts = <Map<String, Object?>>[];
          var running = false;
          _answers(gateway, rows, prompts, () => running, () => running = true);
          final server = await FakeHermesServer.start();
          addTearDown(server.close);

          final first = await _Mac.start(folder, preferences, secrets);
          final accounts = AccountsService(
            first.runtime.container,
            events: first.events,
            turns: first.turns,
          );
          final auth = AuthService(first.runtime.container);
          await accounts.add(
            AddAccount(
              server: ServerDraft(name: 'Lab', url: owui.url),
              force: true,
            ),
          );
          await auth.loginWithPassword(
            const PasswordLogin(
              username: 'ada@example.com',
              password: 'pw-ada',
            ),
          );
          await first.accountOpen();
          await first.hermes.saveSettings(
            atGateway
                ? HermesSettingsEdit(
                    baseUrl: gateway.baseUrl,
                    mode: 'desktop',
                    legacyToken: 'token',
                  )
                : HermesSettingsEdit(
                    baseUrl: server.baseUrl,
                    apiKey: server.key,
                  ),
          );
          final agent = (await readSettled(
            first.runtime.container,
            modelsProvider.future,
          )).firstWhere((model) => model.id.startsWith('hermes:agent:')).id;
          String? chat;
          if (inAccount) {
            final ended = first.told.stream.firstWhere(
              (it) => it.event == ConduitEvents.turnFinished,
            );
            chat = (await first.turns.send(
              const SendTurn(text: 'Which boat?', model: 'harbor-model'),
            )).chatId;
            await ended;
          }
          final words = first.told.stream.firstWhere(
            (it) =>
                it.event == ConduitEvents.turnDelta &&
                '${it.payload['text']}'.contains('Low'),
          );
          chat = (await first.turns.send(
            SendTurn(
              text: 'hold:tide Low tide is at noon.',
              model: agent,
              chatId: chat,
            ),
          )).chatId;
          subscribeWindow(first.events, first.turns, 'window', [chat]);
          await words;
          if (!atGateway) {
            // Hermes stores a question as it takes it.
            server.messages[server.runRequests.single['session_id']]!.add({
              'id': 1,
              'role': 'user',
              'content': 'hold:tide Low tide is at noon.',
            });
          }
          // In a Hermes chat it waits for an approval as the app quits; in the
          // other it asks a question while the app is away.
          final approves = atGateway && !inAccount;
          if (approves) {
            const approval = {
              'kind': 'approval',
              'prompt_id': 'prompt-a',
              'execution_generation': 2,
              'command': 'mv list.txt list-old.txt',
              'description': 'Rename the list',
            };
            final card = first.told.stream.firstWhere(
              (it) => it.event == ConduitEvents.uiRequest,
            );
            prompts.add(approval);
            gateway.frame({
              'type': 'approval.request',
              'session_id': 'stored-1',
              'payload': approval,
              'replay_epoch': 'epoch-1',
              'admission_id': 'adm-1',
            });
            await card;
          }
          if (inAccount && !looks) {
            // The server has the half answer, as one that isn't done.
            final container = first.runtime.container;
            await container
                .read(chatMessagesProvider.notifier)
                .persistPauseCheckpoint();
            await container.read(syncEngineProvider.notifier).drainNow();
            await owui.chats.storedAs(
              () => '${owui.chats.stored[chat]!['chat']}'.contains('hold:tide'),
            );
          }
          accounts.dispose();
          auth.dispose();
          await first.quit();
          check(gateway.paramsOf('approval.respond')).isEmpty();

          List<String> stopped() => [
            for (final (method, _) in gateway.calls)
              if (method == 'prompt.cancel' || method == 'session.interrupt')
                method,
            ...server.stopped,
          ];
          check(stopped()).isEmpty();

          if (!approves) {
            prompts.add({
              'kind': 'clarify',
              'prompt_id': 'prompt-q',
              'execution_generation': 2,
              'question': 'Which pier?',
            });
          }
          final next = await _Mac.start(folder, preferences, secrets);
          addTearDown(next.quit);
          await next.accountOpen();
          final started = next.told.stream.firstWhere(
            (it) => it.event == ConduitEvents.turnStarted,
          );
          final ended = next.told.stream.firstWhere(
            (it) => it.event == ConduitEvents.turnFinished,
          );
          final asks = next.told.stream.firstWhere(
            (it) => it.event == ConduitEvents.uiRequest,
          );
          if (looks) {
            owui.chats.holdChatReads = Completer<void>();
            next.runtime.container
                .read(activeChatIdsProvider.notifier)
                .setActive(chat);
          }
          subscribeWindow(next.events, next.turns, 'window', [chat]);
          if (looks) {
            await owui.chats.chatReadAsked.future;
            final there = Completer<void>();
            next.runtime.container.listen(hermesApiServiceProvider, (_, now) {
              if (now != null && !there.isCompleted) there.complete();
            }, fireImmediately: true);
            await there.future;
            owui.chats.dropHeldChats = true;
            owui.chats.holdChatReads!.complete();
          }
          await started;
          if (atGateway) await asks;
          check(next.asked).length.equals(atGateway ? 1 : 0);
          check((await next.chats.get(chat))!.messages.last.streaming).isTrue();

          if (stops) {
            final stop = atGateway ? Completer<void>() : server.firstStop;
            for (final method in ['prompt.cancel', 'session.interrupt']) {
              gateway.answers[method] = (_) {
                stop.complete();
                return const <String, Object?>{};
              };
            }
            await next.turns.stop(chat);
            await stop.future;
          } else {
            if (approves) {
              next.requests.respond(
                UiResponse(
                  requestId: next.asked.single.requestId,
                  choice: 'once',
                ),
              );
              for (var i = 0; i < 50; i++) {
                if (gateway.paramsOf('approval.respond').isNotEmpty) break;
                await Future<void>.delayed(const Duration(milliseconds: 100));
              }
              check(gateway.paramsOf('approval.respond').single['choice'])
                  .equals('once');
            } else if (next.asked.singleOrNull case final card?) {
              await next.turns.hermesCards!.answer(
                HermesDecisionAnswer(
                  requestId: card.requestId,
                  answers: [
                    HermesClarifyAnswer(
                      questionId:
                          '${((card.detail['questions'] as List).single as Map)['id']}',
                      answer: 'North',
                    ),
                  ],
                ),
              );
              check(gateway.paramsOf('clarify.respond').single['answer'])
                  .equals('North');
            }
            running = false;
            rows.add({
              'id': rows.length + 1,
              'role': 'assistant',
              'content': 'Low tide is at noon.',
            });
            prompts.clear();
            server.release('tide');
            gateway.event('stored-1', 'session.info', {'running': false});
          }
          await ended;
          final last = (await next.chats.get(chat))!.messages.last;
          check(last.streaming).isFalse();
          check(last.role).equals('assistant');
          if (!stops) check(last.content).contains('Low tide is at noon.');

          // The server's copy comes in again, and the app starts once more.
          if (inAccount && stops) {
            Future<bool> writes(_Mac mac) async {
              await mac.runtime.container
                  .read(syncEngineProvider.notifier)
                  .pullChatNow(chat!);
              await pumpEventQueue();
              final now = (await mac.chats.get(chat!))!.messages.last;
              check(now.content).contains('Low');
              return now.streaming;
            }

            check(await writes(next)).isFalse();
            await next.quit();
            final later = await _Mac.start(folder, preferences, secrets);
            addTearDown(later.quit);
            await later.accountOpen();
            subscribeWindow(later.events, later.turns, 'window', [chat]);
            check(await writes(later)).isFalse();
          } else {
            await next.quit();
          }
          // Nothing can come after the end of what would send it.
          check(stopped()).length.equals(stops ? 1 : 0);
        });
      }
    }
  }

  // Hermes tells every window that a question is settled before it replies to the
  // one that settled it.
  for (final (who, status, told) in [
    ('here', 'resolved', HermesDecisionStatus.answered),
    ('elsewhere', 'already_resolved', HermesDecisionStatus.settled),
  ]) {
    test('a question whose card goes before Hermes replies to its answer was '
        'answered $who', () async {
      final folder = Directory.systemTemp.createTempSync('hermes-question');
      addTearDown(() => folder.deleteSync(recursive: true));
      final gateway = await FakeHermesGateway.start();
      addTearDown(gateway.close);
      var running = false;
      _answers(gateway, [], [], () => running, () => running = true);
      final mac = await _Mac.start(
        folder,
        InMemoryKeyValueStore(),
        InMemorySecureKeyValueStore(),
      );
      addTearDown(mac.quit);
      await mac.hermes.saveSettings(
        HermesSettingsEdit(
          baseUrl: gateway.baseUrl,
          mode: 'desktop',
          legacyToken: 'token',
        ),
      );
      final agent = (await readSettled(
        mac.runtime.container,
        modelsProvider.future,
      )).firstWhere((model) => model.id.startsWith('hermes:agent:')).id;
      final asks = mac.told.stream.firstWhere(
        (it) => it.event == ConduitEvents.uiRequest,
      );
      final words = mac.told.stream.firstWhere(
        (it) =>
            it.event == ConduitEvents.turnDelta &&
            '${it.payload['text']}'.contains('Low'),
      );
      final chat = (await mac.turns.send(
        SendTurn(text: 'When is low tide?', model: agent),
      )).chatId;
      subscribeWindow(mac.events, mac.turns, 'window', [chat]);
      await words;
      void tells(String type, Map<String, Object?> payload) => gateway.frame({
        'type': type,
        'session_id': 'stored-1',
        'payload': {
          'prompt_id': 'prompt-q',
          'execution_generation': 2,
          ...payload,
        },
        'replay_epoch': 'epoch-1',
        'admission_id': 'adm-1',
      });
      tells('clarify.request', {'question': 'Which pier?', 'choices': []});
      await asks;
      final card = mac.asked.single;
      gateway.answers['clarify.respond'] = (_) {
        final gone = mac.told.stream.firstWhere(
          (it) => it.event == ConduitEvents.uiSettled,
        );
        tells('clarify.settled', const {});
        return gone.then((_) => {'status': status, 'prompt_id': 'prompt-q'});
      };
      final result = await mac.turns.hermesCards!.answer(
        HermesDecisionAnswer(
          requestId: card.requestId,
          answers: [
            HermesClarifyAnswer(
              questionId:
                  '${((card.detail['questions'] as List).single as Map)['id']}',
              answer: 'North',
            ),
          ],
        ),
      );
      check(gateway.paramsOf('clarify.respond')).length.equals(1);
      check(result.status).equals(told);
    }, timeout: const Timeout(Duration(seconds: 20)));
  }
}

void _answers(
  FakeHermesGateway gateway,
  List<Map<String, Object?>> rows,
  List<Map<String, Object?>> prompts,
  bool Function() running,
  void Function() started,
) {
  gateway.ready = {'session_authority': true};
  Map<String, Object?> snapshot(Object? _) => {
    'session_id': 'stored-1',
    'stored_session_id': 'stored-1',
    'messages': const <Object?>[],
    'message_count': rows.length,
    'running': running(),
    'authority_epoch': 1,
    'replay_epoch': 'epoch-1',
    'last_sequence': 0,
    'subscription_id': 'sub-1',
    'revision': 3,
    'execution_generation': 2,
    'pending': const <Object?>[],
    'prompts': prompts,
    'info': {'desktop_protocol': kHermesCanonicalGatewayProtocol},
  };
  gateway.answers['session.create'] = snapshot;
  gateway.answers['session.resume'] = snapshot;
  gateway.rest['GET /api/sessions/stored-1/messages'] = (uri, _) => (
    200,
    {
      'messages': [
        if ((uri.queryParameters['offset'] ?? '0') == '0') ...rows,
      ],
      if (uri.queryParameters['order'] == 'latest')
        'pagination': {'order': 'latest'},
    },
  );
  gateway.answers['prompt.submit'] = (params) {
    started();
    rows.add({
      'id': rows.length + 1,
      'role': 'user',
      'content': params['text'],
    });
    scheduleMicrotask(() {
      for (final (type, payload) in [
        ('message.start', <String, Object?>{}),
        ('message.delta', {'text': 'Low '}),
      ]) {
        gateway.frame({
          'type': type,
          'session_id': 'stored-1',
          'payload': payload,
          'replay_epoch': 'epoch-1',
          'admission_id': 'adm-1',
        });
      }
    });
    return {
      'admission_id': 'adm-1',
      'ref': {'session_id': 'stored-1'},
      'status': 'queued',
    };
  };
}
