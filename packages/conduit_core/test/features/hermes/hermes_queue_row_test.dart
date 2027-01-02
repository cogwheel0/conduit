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

  const refused = GatewayRefusal(4009, 'refused', {'reason': 'admission_started'});
  const edited = 'And at night?';
  for (final (what, answer, became, outcome, after) in [
    ('stays so', null, null, HermesQueueOutcome.done, [edited]),
    (
      'goes where the message had begun',
      refused,
      {'status': 'started'},
      HermesQueueOutcome.started,
      <String>[],
    ),
    (
      'goes where it was no longer queued',
      const GatewayRefusal(4009, 'refused', {'reason': 'not_found'}),
      null,
      HermesQueueOutcome.gone,
      <String>[],
    ),
    (
      'is as it was where Hermes takes no new words',
      const GatewayRefusal(4009, 'refused', {'reason': 'unsupported_control'}),
      null,
      HermesQueueOutcome.unsupported,
      [_tides],
    ),
    (
      'is as it was where Hermes fails',
      const GatewayRefusal(5000, 'internal error'),
      null,
      HermesQueueOutcome.unknown,
      [_tides],
    ),
  ]) {
    test('an edited message has its words last at once, over a list that has it '
        'as it was, and $what', () async {
      final waits = [_waiting('adm-2', _tides), _waiting('adm-3', 'Thanks', at: 3)];
      final chat = _Chat()..pending = waits;
      final usual = chat.gateway.handler!;
      final goesOn = Completer<void>();
      chat.gateway.handler = (method, params) => switch (method) {
        'prompt.replace_queued' =>
          answer == null
              ? {'admission_id': 'adm-4', 'status': 'queued'}
              : throw answer,
        'prompt.receipt' => {'admission_id': 'adm-2', ...?became},
        _ => usual(method, params),
      };
      await pumpEventQueue();
      chat.shown.clear();
      chat.gateway.holds['session.resume'] = goesOn;
      final held = chat.gateway.holds['prompt.replace_queued'] = Completer<void>();
      final editing = chat.queue.edit('adm-2', edited);
      await pumpEventQueue();
      final turns = chat.app.read(hermesChatQueueProvider('stored-1'))!;
      if (answer == null) {
        check(chat.shown).deepEquals(['Thanks, $edited']);
        check(turns.last.editable).isFalse();
      }
      chat.tells(waits, seq: 3);
      await pumpEventQueue();
      goesOn.complete();
      held.complete();
      check((await editing)!.outcome).equals(outcome);
      await pumpEventQueue();
      check(chat.shown.first).equals('Thanks, $edited');
      check(
        [
          for (final turn in chat.app.read(hermesChatQueueProvider('stored-1'))!)
            if (turn.id != 'adm-3') turn.text,
        ],
      ).deepEquals(after);
      if (answer != null) return;

      // Named by Hermes, it is one row, and can be edited again.
      final id = chat.gateway.calls('prompt.replace_queued').single['submission_id'];
      chat.tells([
        _waiting('adm-3', 'Thanks', at: 3),
        {..._waiting('adm-4', edited, at: 4), 'input_id': id},
      ], seq: 4);
      await pumpEventQueue();
      final named = chat.app.read(hermesChatQueueProvider('stored-1'))!;
      check(named.map((turn) => turn.id)).deepEquals(['adm-3', 'adm-4']);
      check(named.last.editable).isTrue();
      check(chat.shown).deepEquals(['Thanks, $edited']);
    });
  }

  for (final closed in [false, true]) {
    test('a message taken out can be queued again, as the last'
        '${closed ? ', also once its chat is closed' : ''}', () async {
      final chat = _Chat()
        ..pending = [_waiting('adm-2', _tides), _waiting('adm-3', 'And the moon?', at: 3)];
      await pumpEventQueue();
      final handler = chat.gateway.handler;
      chat.gateway.handler = (method, params) => switch (method) {
        'prompt.cancel' => {
          'admission_id': 'adm-2',
          'status': 'terminal',
          'outcome': 'cancelled',
        },
        'prompt.submit' => {'status': 'queued', 'admission_id': 'adm-4'},
        _ => handler?.call(method, params),
      };
      final turn = chat.app.read(hermesChatQueueProvider('stored-1'))!.first;
      final undo = chat.queue.undoOf(turn)!;
      check(await chat.queue.remove(turn.id)).equals(HermesQueueOutcome.done);
      check(chat.shown.last).equals('And the moon?');
      if (closed) chat.app.dispose();

      check(await undo()).isTrue();
      final again = chat.gateway.calls('prompt.submit').single;
      check(again['text']).equals(_tides);
      check(again['queued']).equals(true);
      check(again['session_id']).equals('rt-1');
      await pumpEventQueue();
      if (!closed) check(chat.shown.last).equals('And the moon?, $_tides');
    });
  }

  test('one that can be more than its words is not queued again, nor does a refusal '
      'pass for it', () async {
    final chat = _Chat()
      ..pending = [
        _waiting('adm-2', _tides),
        {..._waiting('adm-3', 'With a photo', at: 3), 'controls': <String>[]},
      ];
    await pumpEventQueue();
    final [plain, more] = chat.app.read(hermesChatQueueProvider('stored-1'))!;
    check(chat.queue.undoOf(more)).isNull();
    final handler = chat.gateway.handler;
    chat.gateway.handler = (method, params) => method == 'prompt.submit'
        ? throw const GatewayRefusal(5000, 'internal error')
        : handler?.call(method, params);
    check(await chat.queue.undoOf(plain)!()).isFalse();
  });

  test('an edit saved again that was made the first time shows once', () async {
    final chat = _Chat()
      ..pending = [{..._waiting('adm-4', edited), 'input_id': 'edit-1'}];
    final usual = chat.gateway.handler!;
    chat.gateway.handler = (method, params) => method == 'prompt.replace_queued'
        ? {'admission_id': 'adm-4', 'status': 'queued'}
        : usual(method, params);
    await pumpEventQueue();
    chat.shown.clear();
    await chat.queue.edit('adm-2', edited, submissionId: 'edit-1');
    await pumpEventQueue();
    check(chat.shown).isEmpty();
  });

  test('an edited message is taken out by the id that Hermes gave it', () async {
    final chat = _Chat()..pending = [_waiting('adm-2', _tides)];
    final usual = chat.gateway.handler!;
    chat.gateway.handler = (method, params) => switch (method) {
      'prompt.replace_queued' => {'admission_id': 'adm-4', 'status': 'queued'},
      'prompt.cancel' => {
        'admission_id': 'adm-4',
        'status': 'terminal',
        'outcome': 'cancelled',
      },
      _ => usual(method, params),
    };
    await pumpEventQueue();
    chat.shown.clear();
    final held = chat.gateway.holds['prompt.replace_queued'] = Completer<void>();
    final editing = chat.queue.edit('adm-2', edited);
    await pumpEventQueue();
    final removed = chat.queue.remove(
      chat.app.read(hermesChatQueueProvider('stored-1'))!.single.id,
    );
    await pumpEventQueue();
    check(chat.shown).deepEquals([edited, '']);
    held.complete();
    await editing;
    check(await removed).equals(HermesQueueOutcome.done);
    check(chat.gateway.calls('prompt.cancel').single['admission_id'])
        .equals('adm-4');
    await pumpEventQueue();
    check(chat.shown).deepEquals([edited, '']);
  });

  /// An edit of the message that waits is out, and its row deleted.
  Future<
    ({Future<HermesQueueEditResult?> edit, Future<HermesQueueOutcome?> remove})
  >
  deletedWhileEdited(_Chat chat) async {
    final edit = chat.queue.edit('adm-2', edited);
    await pumpEventQueue();
    final row = chat.app.read(hermesChatQueueProvider('stored-1'))!.single;
    final remove = chat.queue.remove(row.id);
    await pumpEventQueue();
    check(chat.shown).deepEquals([edited, '']);
    return (edit: edit, remove: remove);
  }

  Map<String, Object?> named(Object? id) => {
    ..._waiting('adm-4', edited, at: 4),
    'input_id': id,
  };

  Map<String, Object?> taken(Map<String, dynamic> params) => {
    'admission_id': params['admission_id'],
    'status': 'terminal',
    'outcome': 'cancelled',
  };

  for (final made in [true, false]) {
    test(
      'a message deleted while its edit is out shows again where nobody knows '
      'what became of them, and Hermes ${made ? 'made' : "didn't make"} the '
      'edit',
      () async {
        final chat = _Chat()..pending = [_waiting('adm-2', _tides)];
        final usual = chat.gateway.handler!;
        chat.gateway.handler = (method, params) =>
            method == 'prompt.replace_queued'
            ? {'admission_id': 'adm-4', 'status': 'queued'}
            : usual(method, params);
        await pumpEventQueue();
        chat.shown.clear();
        chat.gateway.holds['prompt.replace_queued'] = Completer<void>();
        final (:edit, :remove) = await deletedWhileEdited(chat);
        // The connection is lost, and Hermes fails as it is back.
        chat.fails = true;
        chat.gateway.incoming.addError(StateError('dropped'));
        await pumpEventQueue(times: 200);
        check(await remove).equals(HermesQueueOutcome.unknown);
        final id = (await edit)!.submissionId;
        check(chat.gateway.calls('prompt.cancel')).isEmpty();

        chat.fails = false;
        chat.pending = made ? [named(id)] : [_waiting('adm-2', _tides)];
        await chat.service.readQueue('stored-1');
        await pumpEventQueue();
        check(chat.shown.last).equals(made ? edited : _tides);
        if (made) return;
        chat.gateway.holds.clear();
        await chat.queue.edit('adm-2', edited, submissionId: id);
        chat.tells([named(id)], seq: 9);
        await pumpEventQueue();
        check(chat.shown.last).equals(edited);
      },
    );

    test(
      'a message deleted while its edit is out is taken out where Hermes lists '
      'it${made ? '' : ' as it was'}, though the answer was lost',
      () async {
        final chat = _Chat()..pending = [_waiting('adm-2', _tides)];
        final usual = chat.gateway.handler!;
        final goes = Completer<void>();
        chat.gateway.handler = (method, params) {
          if (method == 'prompt.cancel') return taken(params);
          if (method != 'prompt.replace_queued') return usual(method, params);
          if (made) chat.pending = [named(params['submission_id'])];
          goes.future.then(
            (_) => chat.gateway.incoming.addError(StateError('dropped')),
          );
          return const <String, Object?>{};
        };
        await pumpEventQueue();
        chat.shown.clear();
        chat.gateway.holds['prompt.replace_queued'] = Completer<void>();
        final (edit: _, :remove) = await deletedWhileEdited(chat);
        goes.complete();
        check(await remove).equals(HermesQueueOutcome.done);
        check(chat.gateway.calls('prompt.cancel').single['admission_id'])
            .equals(made ? 'adm-4' : 'adm-2');
        await pumpEventQueue();
        check(chat.shown.last).equals('');
      },
    );
  }

  for (final reason in ['unsupported_control', 'internal_error']) {
    test('a message deleted while its edit is out is taken out as it was where '
        'Hermes refuses the edit ($reason)', () async {
      final chat = _Chat()..pending = [_waiting('adm-2', _tides)];
      final usual = chat.gateway.handler!;
      chat.gateway.handler = (method, params) => switch (method) {
        'prompt.replace_queued' => {'admission_id': 'adm-4'},
        'prompt.cancel' => taken(params),
        _ => usual(method, params),
      };
      await pumpEventQueue();
      chat.shown.clear();
      chat.gateway.holds['prompt.replace_queued'] = Completer<void>();
      final (:edit, :remove) = await deletedWhileEdited(chat);
      chat.gateway.incoming.add(
        jsonEncode({
          'jsonrpc': '2.0',
          'id': chat.gateway.sent.lastWhere(
            (frame) => frame['method'] == 'prompt.replace_queued',
          )['id'],
          'error': {
            'code': 4009,
            'message': 'refused',
            'data': {'reason': reason},
          },
        }),
      );
      check(await remove).equals(HermesQueueOutcome.done);
      // Nobody is given back the words of what they deleted.
      check((await edit)!.outcome).equals(HermesQueueOutcome.done);
      check(chat.gateway.calls('prompt.cancel').single['admission_id'])
          .equals('adm-2');
      await pumpEventQueue();
      check(chat.shown).deepEquals([edited, '']);
    });
  }

  for (final listed in [true, false]) {
    test(
      'a message deleted on its way, of which nobody knows whether it arrived, '
      'is ${listed ? 'taken out where Hermes lists it' : 'shown once it does'}',
      () async {
        final chat = _Chat()..pending = [];
        final usual = chat.gateway.handler!;
        final goes = Completer<void>();
        Object? id;
        chat.gateway.handler = (method, params) {
          if (method == 'prompt.cancel') return taken(params);
          if (method != 'prompt.submit') return usual(method, params);
          id = params['submission_id'];
          if (listed) chat.pending = [named(id)];
          goes.future.then((_) {
            chat.fails = !listed;
            chat.gateway.incoming.addError(StateError('dropped'));
          });
          return const <String, Object?>{};
        };
        await pumpEventQueue();
        chat.shown.clear();
        chat.gateway.holdSubmit = Completer<void>();
        final sending = chat.service
            .queue('stored-1', edited)
            .then<Object?>((_) => null, onError: (Object error) => error);
        await pumpEventQueue();
        final row = chat.app.read(hermesChatQueueProvider('stored-1'))!.single;
        final remove = chat.queue.remove(row.id);
        await pumpEventQueue();
        check(chat.shown).deepEquals([edited, '']);
        goes.complete();
        check(
          await remove,
        ).equals(listed ? HermesQueueOutcome.done : HermesQueueOutcome.unknown);
        check(await sending).isNotNull();
        check([
          for (final asked in chat.gateway.calls('prompt.cancel'))
            asked['admission_id'],
        ]).deepEquals([if (listed) 'adm-4']);
        if (listed) return;
        chat
          ..fails = false
          ..pending = [named(id)];
        await chat.service.readQueue('stored-1');
        await pumpEventQueue();
        check(chat.shown.last).equals(edited);
      },
    );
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
