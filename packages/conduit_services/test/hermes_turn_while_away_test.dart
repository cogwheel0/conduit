@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart'
    show hermesApiServiceProvider;
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_transport.dart'
    show kHermesCanonicalGatewayProtocol;
import 'package:conduit_core/features/push/providers/push_providers.dart'
    show hermesSessionWatchWithoutPush;
import 'package:conduit_core/models/model.dart' show Model;
import 'package:conduit_core/providers/app_providers.dart' show modelsProvider;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_hermes_gateway.dart';
import 'support/window.dart';

const _chat = 'local:hermes_stored-1';

/// A message waits in Hermes's queue while an answer is written. Hermes goes out of
/// reach, ends the answer and runs the message too, and is back.
void main() {
  for (final (what, replays, runs) in [
    ('tells what was missed', true, false),
    ("can't tell what was missed", false, false),
    ('tells what was missed, and still answers the message', true, true),
    ("can't tell what was missed, and still answers the message", false, true),
  ]) {
    test(
      'a message that Hermes took from its queue while out of reach comes into its '
      'chat with its answer, where it $what',
      () async {
        final folder = Directory.systemTemp.createTempSync('hermes-away');
        addTearDown(() => folder.deleteSync(recursive: true));
        final runtime = await startTestCore(
          folder,
          overrides: hermesSessionWatchWithoutPush(),
        );
        addTearDown(runtime.dispose);
        final gateway = await FakeHermesGateway.start();
        addTearDown(gateway.close);
        gateway.ready = {'session_authority': true, 'replay_epoch': 'epoch-1'};
        var seq = 0;
        Map<String, Object?> numbered(
          String type,
          String? admission, [
          Map<String, Object?> payload = const {},
        ]) => {
          'type': type,
          'session_id': 'stored-1',
          'payload': payload,
          'replay_epoch': 'epoch-1',
          'admission_id': ?admission,
          'seq': ++seq,
        };
        Map<String, Object?> row(int n, String status, String input) => {
          'admission_id': 'adm-$n',
          'sequence': n,
          'status': status,
          'outcome': null,
          'input_id': input,
          'text': n == 1 ? 'Which tide?' : 'And the moon?',
          'controls': const <String>[],
          'steering': false,
        };
        var pending = <Map<String, Object?>>[];
        final rows = <Map<String, Object?>>[];
        gateway.answers['session.resume'] = (_) => {
          'session_id': 'stored-1',
          'stored_session_id': 'stored-1',
          'messages': rows,
          'message_count': rows.length,
          'running': pending.isNotEmpty,
          'authority_epoch': 1,
          'replay_epoch': 'epoch-1',
          'last_sequence': seq,
          'subscription_id': 'sub-1',
          'revision': 3,
          'execution_generation': 2,
          'pending': pending,
          'prompts': const <Object?>[],
          'info': {'desktop_protocol': kHermesCanonicalGatewayProtocol},
        };
        gateway.rest['GET /api/sessions/stored-1/messages'] = (_, _) => (
          200,
          {'session_id': 'stored-1', 'messages': rows},
        );
        gateway.answers['config.get'] = (_) => {'value': 'medium'};
        final submitted = <String>[];
        final asked = Completer<void>();
        gateway.answers['prompt.submit'] = (params) {
          submitted.add('${params['submission_id']}');
          if (!asked.isCompleted) asked.complete();
          return {
            'status': submitted.length == 1 ? 'streaming' : 'queued',
            'admission_id': 'adm-${submitted.length}',
          };
        };
        gateway.answers['prompt.receipt'] = (params) => {
          'status': pending.any(
                (row) => row['admission_id'] == params['admission_id'],
              )
              ? 'started'
              : 'terminal',
          'outcome': 'completed',
          'admission_id': params['admission_id'],
        };

        final events = EventBus();
        final hermes = HermesService(runtime.container, events: events);
        final turns = TurnsService(
          runtime.container,
          events,
          uiRequests: UiRequestsService(events),
          hermes: hermes,
        );
        final chats = ChatsService(
          runtime.container,
          events: events,
          hermes: hermes,
        )..turns = turns;
        final cards = HermesCardsService(
          runtime.container,
          events,
          hold: turns.holdScope,
          release: turns.releaseScope,
        );
        addTearDown(() async {
          cards.dispose();
          await turns.dispose();
          chats.dispose();
        });
        final agent = Completer<String>();
        runtime.container.listen<AsyncValue<List<Model>>>(modelsProvider, (
          _,
          next,
        ) {
          final model = next.value
              ?.where((model) => model.id.startsWith('hermes:'))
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
        final told = <(String, Map<String, dynamic>)>[];
        final arrivals = StreamController<void>.broadcast();
        addTearDown(arrivals.close);
        events.attach('window', (it) {
          told.add((it.event, it.payload));
          if (!arrivals.isClosed) arrivals.add(null);
        });
        Future<void> until(FutureOr<bool> Function() ok) async {
          while (true) {
            // Before the look: what comes during it is looked at again.
            final next = arrivals.stream.first..ignore();
            if (await ok()) return;
            await next;
          }
        }

        Future<List<String>> shown() async => [
          for (final it in (await chats.get(_chat))!.messages) it.content,
        ];
        subscribeWindow(events, turns, 'window', [_chat]);
        await cards.watch('window', const HermesWorkWatch(chatId: _chat));

        await turns.send(
          SendTurn(
            chatId: _chat,
            model: await agent.future,
            text: 'Which tide?',
          ),
        );
        await asked.future;
        pending = [row(1, 'started', submitted.first)];
        gateway.frame(numbered('message.start', 'adm-1'));
        gateway.frame(
          numbered('session.info', 'adm-1', {
            'running': true,
            'pending': pending,
          }),
        );
        gateway.frame(numbered('message.delta', 'adm-1', {'text': 'The low'}));
        await until(() => told.any((it) => it.$1 == ConduitEvents.turnDelta));
        final service =
            runtime.container.read(hermesApiServiceProvider)!
                as HermesDesktopApiService;
        await service.queue('stored-1', 'And the moon?');
        pending = [...pending, row(2, 'queued', submitted.last)];
        gateway.frame(
          numbered('session.info', null, {'running': true, 'pending': pending}),
        );
        await service.rpc.request<Object?>('gateway.ping');

        // Out of reach, it ends the first and runs the second.
        pending = [if (runs) row(2, 'started', submitted.last)];
        rows.addAll([
          for (final (n, (role, text)) in [
            ('user', 'Which tide?'),
            ('assistant', 'The low one.'),
            ('user', 'And the moon?'),
            if (!runs) ('assistant', 'It is new.'),
          ].indexed)
            {'id': n + 1, 'role': role, 'content': text},
        ]);
        final missed = [
          numbered('message.complete', 'adm-1', {'text': 'The low one.'}),
          numbered('session.info', null, {
            'running': false,
            'pending': [row(2, 'queued', submitted.last)],
          }),
          numbered('message.start', 'adm-2'),
          numbered('message.delta', 'adm-2', {'text': 'It is new.'}),
          if (!runs) ...[
            numbered('message.complete', 'adm-2', {'text': 'It is new.'}),
            numbered('session.info', null, {
              'running': false,
              'pending': const <Object?>[],
            }),
          ],
        ];
        gateway.answers['session.events.since'] = (_) => {
          'truncated': !replays,
          'epoch': 'epoch-1',
          'events': replays ? missed : const <Object?>[],
        };
        // A phone's page reads its chat at these.
        final changes = <String>[];
        final heard = service.transcriptChanges.listen(changes.add);
        addTearDown(heard.cancel);
        await gateway.dropSockets();

        await until(
          () => told.any((it) => it.$1 == ConduitEvents.turnFinished),
        );
        if (runs) {
          await until(() async => (await shown()).contains('And the moon?'));
          // The window hears of it as of any answer, and has its Stop.
          await until(
            () =>
                told.where((it) => it.$1 == ConduitEvents.turnStarted).length ==
                2,
          );
          check(turns.isRunning(_chat)).isTrue();
          pending = [];
          rows.add({'id': 4, 'role': 'assistant', 'content': 'It is new.'});
          gateway.frame(
            numbered('message.complete', 'adm-2', {'text': 'It is new.'}),
          );
          gateway.frame(
            numbered('session.info', null, {
              'running': false,
              'pending': const <Object?>[],
            }),
          );
        }
        await until(() async => (await shown()).contains('It is new.'));
        await until(() => !turns.isRunning(_chat));
        check(changes).contains('stored-1');
        check(await shown()).deepEquals([
          'Which tide?',
          'The low one.',
          'And the moon?',
          'It is new.',
        ]);
      },
    );
  }
}
