@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart'
    show openWebUiCertifiedDatabaseServerProvider;
import 'package:conduit_core/features/hermes/services/hermes_desktop_transport.dart'
    show kHermesCanonicalGatewayProtocol;
import 'package:conduit_core/features/push/providers/push_providers.dart'
    show hermesSessionWatchWithoutPush;
import 'package:conduit_core/ports/ports.dart';
import 'package:conduit_core/providers/app_providers.dart' show modelsProvider;
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:drift/native.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_hermes_gateway.dart';
import 'support/fake_hermes_server.dart';
import 'support/fake_owui_auth_server.dart';
import 'support/window.dart';

/// What went wrong with a turn, as the log has it.
final class _Errors implements LogSink {
  final said = <String>[];

  @override
  bool get isVerbose => true;

  @override
  void write(
    LogLevel level,
    String message, {
    String? scope,
    Object? error,
    StackTrace? stackTrace,
  }) {
    if (level == LogLevel.error && message.contains('[daemon/turns]')) {
      said.add(message);
    }
  }
}

/// Conduit quits while Hermes writes an answer. That is no Stop: Hermes is told
/// nothing and goes on, and what is kept here says that the answer does.
void main() {
  for (final atGateway in [true, false]) {
    for (final inAccount in [false, true]) {
      test('quitting leaves an answer running, ${atGateway ? 'at a gateway' : 'at '
          'an API server'}, in ${inAccount ? 'an Open WebUI chat' : 'a Hermes '
          'chat'}; Stop does not', () async {
        for (final stops in [false, true]) {
          final temporary = Directory.systemTemp.createTempSync('hermes-quit');
          addTearDown(() => temporary.deleteSync(recursive: true));
          final runtime = await startTestCore(
            temporary,
            overrides: hermesSessionWatchWithoutPush(),
          );
          addTearDown(runtime.dispose);
          final container = runtime.container;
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
          _answers(gateway);
          final server = await FakeHermesServer.start();
          addTearDown(server.close);

          final events = EventBus();
          final hermes = HermesService(container, events: events);
          final turns = TurnsService(container, events, hermes: hermes);
          addTearDown(turns.dispose);
          final accounts = AccountsService(
            container,
            events: events,
            turns: turns,
          );
          addTearDown(accounts.dispose);
          final auth = AuthService(container);
          addTearDown(auth.dispose);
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
          final account = (await accounts.list()).activeAccountId;
          final certified = Completer<void>();
          final watch = container.listen<String?>(
            openWebUiCertifiedDatabaseServerProvider,
            (_, next) {
              if (next == account && !certified.isCompleted) {
                certified.complete();
              }
            },
            fireImmediately: true,
          );
          await certified.future;
          watch.close();
          await hermes.saveSettings(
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
          final agent = (await readSettled(container, modelsProvider.future))
              .firstWhere((model) => model.id.startsWith('hermes:agent:'))
              .id;

          final told = Completer<void>();
          var finished = Completer<void>();
          events.attach('window', (envelope) {
            if (envelope.event == ConduitEvents.turnFinished &&
                !finished.isCompleted) {
              finished.complete();
            }
            if (envelope.event == ConduitEvents.turnDelta &&
                '${envelope.payload['text']}'.contains('Low') &&
                !told.isCompleted) {
              told.complete();
            }
          });
          String? chat;
          if (inAccount) {
            chat = (await turns.send(
              const SendTurn(text: 'Which boat?', model: 'harbor-model'),
            )).chatId;
            await finished.future;
            finished = Completer<void>();
          }
          chat = (await turns.send(
            SendTurn(
              text: 'hold:tide Low tide is at noon.',
              model: agent,
              chatId: chat,
            ),
          )).chatId;
          subscribeWindow(events, turns, 'window', [chat]);
          await told.future;

          if (stops) await turns.stop(chat);
          final log = _Errors();
          DebugLogger.sink = log;
          addTearDown(() => DebugLogger.sink = const NullLogSink());
          await turns.dispose();
          await runtime.dispose();
          await pumpEventQueue();
          await Future<void>.delayed(const Duration(milliseconds: 200));
          DebugLogger.sink = const NullLogSink();
          check(because: 'stopped: $stops', log.said).isEmpty();

          final cancels = [
            for (final (method, _) in gateway.calls)
              if (method == 'prompt.cancel' || method == 'session.interrupt')
                method,
            ...server.stopped,
          ];
          check(because: 'stopped: $stops', cancels)
              .length
              .equals(stops ? 1 : 0);
          if (!inAccount) continue;

          final kept = await _kept(temporary);
          check(because: 'stopped: $stops', kept.open).equals(stops ? 0 : 1);
          check(because: 'stopped: $stops', kept.payload['done'] == true)
              .equals(stops);
          check(kept.payload['error']).isNull();
          check(kept.content.trim()).equals('Low');
        }
      });
    }
  }
}

/// A gateway with shared sessions that starts an answer and goes on with it.
void _answers(FakeHermesGateway gateway) {
  gateway.ready = {'session_authority': true};
  Map<String, Object?> snapshot(Object? _) => {
    'session_id': 'stored-1',
    'stored_session_id': 'stored-1',
    'messages': const <Object?>[],
    'message_count': 0,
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
  gateway.answers['session.create'] = snapshot;
  gateway.answers['session.resume'] = snapshot;
  gateway.answers['prompt.submit'] = (_) {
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

/// What the account's store has of its last answer, and how many turns it keeps
/// as going on, once nothing runs that could write it.
Future<({String content, Map<String, dynamic> payload, int open})> _kept(
  Directory temporary,
) async {
  for (final file in temporary.listSync(recursive: true).whereType<File>()) {
    if (!RegExp(r'\.(sqlite|db)$').hasMatch(file.path)) continue;
    final database = AppDatabase(NativeDatabase(file));
    try {
      final chats = await database.select(database.chats).get();
      if (chats.isEmpty) continue;
      final rows = await database.messagesDao.getForChat(chats.single.id);
      final answer = rows.where((row) => row.role == 'assistant').reduce(
        (a, b) => a.orderIndex > b.orderIndex ? a : b,
      );
      return (
        content: answer.content,
        payload: jsonDecode(answer.payload) as Map<String, dynamic>,
        open: (await database.syncMetaDao.openHermesTurns()).length,
      );
    } finally {
      await database.close();
    }
  }
  throw StateError('no chat is stored');
}
