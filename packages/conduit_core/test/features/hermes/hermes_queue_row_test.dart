import 'dart:async';
import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/services/chat_draft_queue.dart'
    show activeChatHasWaitingMessageProvider;
import 'package:conduit_core/features/hermes/models/hermes_queued_turn.dart';
import 'package:conduit_core/features/hermes/providers/hermes_chat_queue_providers.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_backend_service.dart'
    show HermesGatewaySignInRequired;
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_transport.dart';
import 'package:conduit_core/features/hermes/services/hermes_reach_wait.dart'
    show hermesOutOfReach;
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import 'support/edit_gateway.dart';

Map<String, Object?> _waiting(String id, String text, {int at = 2}) => {
  'admission_id': id,
  'input_id': 'sub-$id',
  'sequence': at,
  'status': 'queued',
  'text': text,
  'controls': ['steer', 'replace'],
};

/// A chat whose first turn runs at the gateway, and what its queue's row showed, each
/// state once.
final class _Chat {
  _Chat() {
    gateway.handler = (method, params) => method != 'session.resume'
        ? null
        : isGone
        ? throw const GatewayRefusal(4007, 'session not found', {'reason': 'not_found'})
        : fails
        ? throw const GatewayRefusal(5000, 'internal error')
        : {
            'session_id': 'rt-1',
            'stored_session_id': 'stored-1',
            'running': running,
            'revision': 5,
            'execution_generation': 2,
            'subscription_id': 'sub-1',
            'info': {'desktop_protocol': kHermesCanonicalGatewayProtocol},
            'replay_epoch': 'epoch-1',
            'last_sequence': sequence,
            'pending': pending,
          };
    service = desktopGatewayService(gateway, StoredTranscript([]));
    app = ProviderContainer(
      overrides: [
        hermesApiServiceProvider.overrideWithValue(service),
        hermesOpenChatQueueIdProvider.overrideWithValue('stored-1'),
      ],
    );
    addTearDown(app.dispose);
    app.listen(hermesChatQueueProvider('stored-1'), (_, turns) {
      final now = _words(turns);
      if (_last != now) shown.add(_last = now);
    }, fireImmediately: true);
  }

  final gateway = EditGateway(authority: true);
  late final HermesDesktopApiService service;
  late final ProviderContainer app;
  List<Map<String, Object?>> pending = [];
  int sequence = 1;
  bool running = true;
  bool isGone = false;
  bool fails = false;
  final shown = <String>[];
  String? _last;

  static String _words(List<HermesQueuedTurn>? turns) =>
      [for (final turn in turns ?? const <HermesQueuedTurn>[]) turn.text].join(', ');

  HermesChatQueueController get queue =>
      app.read(hermesChatQueueProvider('stored-1').notifier);

  /// The gateway's list as it is at [seq].
  void tells(List<Map<String, Object?>> pending, {required int seq}) =>
      gateway.incoming.add(
        jsonEncode({
          'jsonrpc': '2.0',
          'method': 'event',
          'params': {
            'type': 'session.info',
            'session_id': 'rt-1',
            'seq': seq,
            'replay_epoch': 'epoch-1',
            'payload': {'running': running, 'pending': pending},
          },
        }),
      );
}

const _tides = 'And high tide?';

/// The row that says what waits in a chat at its gateway.
void main() {
  setUp(() => PreferencesStore.debugOverride(InMemoryKeyValueStore()));
  tearDown(PreferencesStore.debugReset);

  test('a message queued elsewhere as the chat opens shows once, whichever '
      'comes first', () async {
    for (final eventFirst in [true, false]) {
      final chat = _Chat();
      await pumpEventQueue();
      check(chat.shown).deepEquals(['']);
      final held = chat.gateway.holds['session.resume'] = Completer<void>();
      final old = chat.pending;
      if (!eventFirst) {
        // Asked for before, and read after.
        chat
          ..pending = [_waiting('adm-2', _tides)]
          ..sequence = 2;
      }
      final read = chat.service.readQueue('stored-1');
      await pumpEventQueue();
      chat
        ..pending = old
        ..tells([_waiting('adm-2', _tides)], seq: 2);
      await pumpEventQueue();
      held.complete();
      await read;
      await pumpEventQueue();
      check(because: 'event first: $eventFirst', chat.shown)
          .deepEquals(['', _tides]);
    }
  });

  test('a message that waits at the gateway waits in the open chat', () async {
    final chat = _Chat()..pending = [_waiting('adm-2', _tides)];
    final waits = <bool>[];
    chat.app.listen(
      activeChatHasWaitingMessageProvider,
      (_, now) => waits.add(now),
      fireImmediately: true,
    );
    await pumpEventQueue();
    check(waits).deepEquals([false, true]);
    chat.tells([], seq: 2);
    await pumpEventQueue();
    check(waits).deepEquals([false, true, false]);
  });

  test('what waits stays shown as the socket drops and another opens', () async {
    final chat = _Chat()..pending = [_waiting('adm-2', _tides)];
    await pumpEventQueue();
    check(chat.shown.last).equals(_tides);
    chat.shown.clear();
    chat.gateway.incoming.addError(StateError('dropped'));
    await pumpEventQueue(times: 200);
    check(chat.gateway.calls('session.resume').length).isGreaterThan(1);
    check(chat.shown).isEmpty();
  });

  test('what waits stays shown while Hermes is out of reach', () async {
    final chat = _Chat()..pending = [_waiting('adm-2', _tides)];
    await pumpEventQueue();
    chat.shown.clear();
    chat.gateway.leave();
    await pumpEventQueue(times: 200);
    check(chat.shown).isEmpty();
    chat.gateway.comeBack();
    await chat.service.readQueue('stored-1');
    await pumpEventQueue();
    check(chat.shown).isEmpty();
  });

  test('what went out meanwhile goes once Hermes is back', () async {
    final chat = _Chat()
      ..pending = [_waiting('adm-2', _tides), _waiting('adm-3', 'Thanks', at: 3)];
    await pumpEventQueue();
    chat.shown.clear();
    chat.gateway.leave();
    await pumpEventQueue(times: 200);
    chat
      ..pending = [_waiting('adm-3', 'Thanks', at: 3)]
      ..sequence = 9
      ..gateway.comeBack();
    await chat.service.readQueue('stored-1');
    await pumpEventQueue();
    chat
      ..pending = []
      ..tells([], seq: 10);
    await pumpEventQueue();
    check(chat.shown).deepEquals(['Thanks', '']);
  });

  for (final (what, answer, back) in [
    ('stays out once Hermes took it out', 'cancelled', false),
    ('stays out where it had begun, and was stopped', 'interrupted', false),
    ('is back where Hermes lost track of it', null, true),
    ('is back where Hermes refuses', const GatewayRefusal(5000, 'internal error'), true),
  ]) {
    test('a message taken out is gone at once, over a list that has it still, and '
        '$what', () async {
      final waits = [_waiting('adm-2', _tides), _waiting('adm-3', 'Thanks', at: 3)];
      final chat = _Chat()..pending = waits;
      final usual = chat.gateway.handler!;
      chat.gateway.handler = (method, params) => method != 'prompt.cancel'
          ? usual(method, params)
          : answer is GatewayRefusal
          ? throw answer
          : {
              'admission_id': 'adm-2',
              'status': answer == null ? 'unknown' : 'terminal',
              'outcome': ?answer,
            };
      await pumpEventQueue();
      chat.shown.clear();
      final held = chat.gateway.holds['prompt.cancel'] = Completer<void>();
      final removed = chat.queue.remove('adm-2');
      await pumpEventQueue();
      chat.tells(waits, seq: 3);
      await pumpEventQueue();
      check(chat.gateway.calls('prompt.cancel')).length.equals(1);
      // A refusal isn't held.
      if (answer is! GatewayRefusal) check(chat.shown).deepEquals(['Thanks']);
      held.complete();
      await removed;
      await pumpEventQueue();
      check(chat.shown).deepEquals(['Thanks', if (back) '$_tides, Thanks']);
    });
  }

  for (final (what, refuses, stays) in <(String, void Function(_Chat), bool)>[
    ('goes where Hermes is back without the chat', (it) => it.isGone = true, false),
    (
      'stays where the sign-in has ended',
      (it) => it.gateway.refusesToConnect = HermesGatewaySignInRequired(),
      true,
    ),
    (
      'stays where Hermes answers with a failure of its own',
      (it) => it.gateway.refusesToConnect = const HermesDesktopHttpException(500),
      true,
    ),
    ('stays where it fails to take the chat up', (it) => it.fails = true, true),
  ]) {
    test('the row $what', () async {
      final chat = _Chat()..pending = [_waiting('adm-2', _tides)];
      await pumpEventQueue();
      chat.shown.clear();
      refuses(chat);
      chat.gateway.incoming.addError(StateError('dropped'));
      await pumpEventQueue(times: 200);
      Object? said;
      try {
        await chat.service.readQueue('stored-1');
      } catch (error) {
        said = error;
      }
      check(said).isNotNull().not((it) => it.has(hermesOutOfReach, 'away').isTrue());
      await pumpEventQueue();
      check(chat.shown).deepEquals([if (!stays) '']);
    });
  }

  test('an edit and a removal while Hermes is out of reach say that it '
      "didn't answer, and change nothing", () async {
    final chat = _Chat()..pending = [_waiting('adm-2', _tides)];
    await pumpEventQueue();
    chat.shown.clear();
    chat.gateway.leave();
    await pumpEventQueue();
    check(await chat.queue.remove('adm-2')).equals(HermesQueueOutcome.unknown);
    check((await chat.queue.edit('adm-2', 'And at night?'))?.outcome)
        .equals(HermesQueueOutcome.unknown);
    check(chat.shown).isEmpty();
  });
}
