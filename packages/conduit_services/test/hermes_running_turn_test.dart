@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_transport.dart'
    show kHermesCanonicalGatewayProtocol;
import 'package:conduit_core/features/push/providers/push_providers.dart'
    show hermesSessionWatchWithoutPush;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_hermes_gateway.dart';
import 'support/window.dart';

const _chat = 'local:hermes_stored-1';

/// A turn that something else began in a Hermes chat, a plugin or another device: a
/// window that shows the chat has it as one that is written, with what it waits for.
void main() {
  late FakeHermesGateway gateway;
  late EventBus events;
  late TurnsService turns;
  late ChatsService chats;
  late UiRequestsService requests;
  late HermesCardsService cards;
  late Future<void> Function() quit;
  late HermesService hermes;
  late bool running;
  late List<Map<String, Object?>> rows;
  late List<Map<String, Object?>> prompts;

  /// What the gateway lists as running, and what it does as the messages are read.
  late List<Map<String, Object?>> pending;
  void Function()? asRead;
  late List<EventEnvelope> told;
  late StreamController<EventEnvelope> arrivals;

  Map<String, Object?> row(int id, String role, String content) => {
    'id': id,
    'role': role,
    'content': content,
  };
  const approval = {
    'kind': 'approval',
    'prompt_id': 'prompt-1',
    'execution_generation': 2,
    'command': 'mv list.txt list-old.txt',
    'description': 'Rename the list',
  };
  const question = {
    'kind': 'clarify',
    'prompt_id': 'prompt-1',
    'execution_generation': 2,
    'question': 'Which list?',
  };

  Future<EventEnvelope> event(
    String name, [
    bool Function(Map<String, dynamic> payload)? where,
  ]) async {
    bool wanted(EventEnvelope it) =>
        it.event == name && (where?.call(it.payload) ?? true);
    for (final it in told) {
      if (wanted(it)) return it;
    }
    return arrivals.stream.firstWhere(wanted);
  }

  void frame(String type, [Map<String, Object?> payload = const {}]) =>
      gateway.event('stored-1', type, payload);

  Iterable<String> sent(Set<String> methods) => [
    for (final (method, _) in gateway.calls)
      if (methods.contains(method)) method,
  ];

  /// Once the gateway was asked [method]: nothing tells the window of that.
  Future<void> asked(String method) async {
    final heard = Completer<void>();
    gateway.answers[method] = (_) {
      if (!heard.isCompleted) heard.complete();
      return const <String, Object?>{'status': 'ok'};
    };
    await heard.future;
  }

  Iterable<String> stops() => sent({'prompt.cancel', 'session.interrupt'});
  const answering = {'approval.respond', 'clarify.respond'};
  Iterable<EventEnvelope> of(String name) =>
      told.where((it) => it.event == name);

  Future<List<(String, String, bool)>> shown() async => [
    for (final message in (await chats.get(_chat))!.messages)
      (message.role, message.content, message.streaming),
  ];

  Map<String, Object?> startedRow(String admission, String text) => {
    'admission_id': admission,
    'sequence': 1,
    'status': 'started',
    'outcome': null,
    'input_id': 'sub-$admission',
    'text': text,
    'controls': const <String>[],
    'steering': false,
  };

  /// A window opens the chat.
  Future<void> open() async {
    subscribeWindow(events, turns, 'window', [_chat]);
    await cards.watch('window', const HermesWorkWatch(chatId: _chat));
    await chats.get(_chat);
  }

  void begins({List<Map<String, Object?>> waits = const []}) {
    running = true;
    pending = [startedRow('adm-1', 'Tidy the boat shed list.')];
    rows.addAll([
      row(13, 'user', 'Tidy the boat shed list.'),
      row(14, 'assistant', 'I will look at it first.'),
    ]);
    prompts.addAll(waits);
  }

  void ends() {
    running = false;
    pending = [];
    prompts.clear();
    rows.add(row(15, 'assistant', 'The list is tidy.'));
    frame('message.complete', {'text': 'The list is tidy.'});
    frame('session.info', {'running': false, 'pending': <Object?>[]});
  }

  setUp(() async {
    running = false;
    rows = [
      row(11, 'user', 'Which boats are in?'),
      row(12, 'assistant', 'All but one.'),
    ];
    prompts = [];
    pending = [];
    asRead = null;
    told = [];
    arrivals = StreamController.broadcast();
    addTearDown(arrivals.close);
    final temporary = Directory.systemTemp.createTempSync('hermes-running');
    addTearDown(() => temporary.deleteSync(recursive: true));
    final runtime = await startTestCore(
      temporary,
      overrides: hermesSessionWatchWithoutPush(),
    );
    addTearDown(runtime.dispose);
    gateway = await FakeHermesGateway.start();
    addTearDown(gateway.close);
    gateway.ready = {'session_authority': true};
    gateway.rest['GET /api/sessions/stored-1/messages'] = (uri, _) {
      final now = [...rows];
      final then = asRead;
      asRead = null;
      then?.call();
      return (
        200,
        {
          'messages': [
            if ((uri.queryParameters['offset'] ?? '0') == '0') ...now,
          ],
          if (uri.queryParameters['order'] == 'latest')
            'pagination': {'order': 'latest'},
        },
      );
    };
    gateway.answers['session.resume'] = (_) => {
      'session_id': 'stored-1',
      'stored_session_id': 'stored-1',
      'messages': const <Object?>[],
      'message_count': rows.length,
      'running': running,
      'authority_epoch': 1,
      'replay_epoch': 'epoch-1',
      'last_sequence': 7,
      'subscription_id': 'sub-1',
      'revision': 3,
      'execution_generation': 2,
      'pending': pending,
      'prompts': prompts,
      'info': {'desktop_protocol': kHermesCanonicalGatewayProtocol},
    };
    events = EventBus();
    final container = runtime.container;
    requests = UiRequestsService(events);
    runtime.window.uiRequests.attach(requests);
    hermes = HermesService(container, events: events);
    turns = TurnsService(
      container,
      events,
      uiRequests: requests,
      hermes: hermes,
    );
    cards = turns.hermesCards = HermesCardsService(
      container,
      events,
      hold: turns.holdScope,
      release: turns.releaseScope,
      uiRequests: requests,
      connection: hermes.connection,
    );
    chats = ChatsService(container, events: events, hermes: hermes)
      ..turns = turns;
    var over = false;
    quit = () async {
      if (over) return;
      over = true;
      cards.dispose();
      await turns.dispose();
    };
    addTearDown(quit);
    await hermes.saveSettings(
      HermesSettingsEdit(
        baseUrl: gateway.baseUrl,
        mode: 'desktop',
        legacyToken: 'token',
      ),
    );
    events.attach('window', (envelope) {
      told.add(envelope);
      if (!arrivals.isClosed) arrivals.add(envelope);
    });
  });

  test('is written as the chat is opened, and whole at its end', () async {
    begins();
    await open();
    final started = await event(ConduitEvents.turnStarted);
    check(turns.isRunning(_chat)).isTrue();
    check(await shown()).deepEquals([
      ('user', 'Which boats are in?', false),
      ('assistant', 'All but one.', false),
      ('user', 'Tidy the boat shed list.', false),
      ('assistant', 'I will look at it first.', true),
    ]);

    ends();
    final finished = await event(ConduitEvents.turnFinished);
    check(finished.payload['messageId']).equals(started.payload['messageId']);
    check(turns.isRunning(_chat)).isFalse();
    check(await shown()).deepEquals([
      ('user', 'Which boats are in?', false),
      ('assistant', 'All but one.', false),
      ('user', 'Tidy the boat shed list.', false),
      ('assistant', 'I will look at it first.\n\nThe list is tidy.', false),
    ]);
    check(of(ConduitEvents.turnStarted)).length.equals(1);
    check(of(ConduitEvents.uiRequest)).isEmpty();
    check(stops()).isEmpty();
  });

  for (final opened in [true, false]) {
    test('waits for an approval, '
        '${opened ? 'also one asked while the chat is open' : 'as it is opened'}, '
        'which is answered here', () async {
      if (opened) {
        await open();
        begins();
        frame('session.info', {'running': true, 'pending': pending});
        await event(ConduitEvents.turnStarted);
        prompts.add(approval);
        frame('approval.request', approval);
      } else {
        begins(waits: [approval]);
        await open();
      }
      final card = UiRequest.fromJson(
        (await event(ConduitEvents.uiRequest)).payload,
      );
      check(card.messageCode).equals('hermes.approval');

      final answered = asked('approval.respond');
      requests.respond(UiResponse(requestId: card.requestId, choice: 'once'));
      await answered;
      check(gateway.paramsOf('approval.respond').single)
        ..has((it) => it['prompt_id'], 'prompt').equals('prompt-1')
        ..has((it) => it['choice'], 'choice').equals('once');
      prompts.clear();
      ends();
      await event(ConduitEvents.turnFinished);
      check(of(ConduitEvents.uiRequest)).length.equals(1);
      check((await shown()).last.$2).endsWith('The list is tidy.');
    });
  }

  test(
    'waits for an approval that is answered elsewhere: its card goes',
    () async {
      begins(waits: [approval]);
      await open();
      final card = UiRequest.fromJson(
        (await event(ConduitEvents.uiRequest)).payload,
      );
      prompts.clear();
      frame('approval.settled', {'prompt_id': 'prompt-1', 'choice': 'once'});
      await event(
        ConduitEvents.uiSettled,
        (it) => it['requestId'] == card.requestId,
      );
      check(turns.isRunning(_chat)).isTrue();
      check(sent({'approval.respond'})).isEmpty();
    },
  );

  test('asks a question, which is answered here', () async {
    begins(waits: [question]);
    await open();
    final card = UiRequest.fromJson(
      (await event(ConduitEvents.uiRequest)).payload,
    );
    await cards.answer(
      HermesDecisionAnswer(
        requestId: card.requestId,
        answers: [
          HermesClarifyAnswer(
            questionId:
                '${((card.detail['questions'] as List).single as Map)['id']}',
            answer: 'The old one',
          ),
        ],
      ),
    );
    check(gateway.paramsOf('clarify.respond').single['answer'])
        .equals('The old one');
  });

  test('is stopped at Hermes by Stop, once', () async {
    begins(waits: [approval]);
    await open();
    await event(ConduitEvents.turnStarted);
    final interrupted = asked('session.interrupt');
    await turns.stop(_chat);
    await interrupted;
    await event(ConduitEvents.turnFinished);
    // Hermes lets go of the approval before the turn is over there.
    final read = Completer<void>();
    final serve = gateway.rest['GET /api/sessions/stored-1/messages']!;
    gateway.rest['GET /api/sessions/stored-1/messages'] = (uri, body) {
      if (!read.isCompleted) read.complete();
      return serve(uri, body);
    };
    prompts.clear();
    frame('approval.settled', {'prompt_id': 'prompt-1', 'choice': 'deny'});
    frame('session.info', {'running': true, 'pending': pending});
    await read.future;
    await pumpEventQueue(times: 200);
    check(turns.isRunning(_chat)).isFalse();
    check(of(ConduitEvents.turnStarted)).length.equals(1);
    check(stops()).deepEquals(['session.interrupt']);
  });

  test('is one answer where several of its steps are stored already', () async {
    begins();
    rows.add(row(15, 'assistant', 'Now the ropes.'));
    await open();
    await event(ConduitEvents.turnStarted);
    check((await shown()).skip(2)).deepEquals([
      ('user', 'Tidy the boat shed list.', false),
      ('assistant', 'I will look at it first.\n\nNow the ropes.', true),
    ]);
  });

  test('leaves the answer before it alone where its question is not stored yet',
      () async {
    running = true;
    pending = [startedRow('adm-1', 'Tidy the boat shed list.')];
    await open();
    final started = await event(ConduitEvents.turnStarted);
    check(await shown()).deepEquals([
      ('user', 'Which boats are in?', false),
      ('assistant', 'All but one.', false),
      ('user', 'Tidy the boat shed list.', false),
      ('assistant', '', true),
    ]);
    rows.addAll([
      row(13, 'user', 'Tidy the boat shed list.'),
      row(14, 'assistant', 'I will look at it first.'),
    ]);
    ends();
    final finished = await event(ConduitEvents.turnFinished);
    check(finished.payload['messageId']).equals(started.payload['messageId']);
    check((await shown()).skip(2)).deepEquals([
      ('user', 'Tidy the boat shed list.', false),
      ('assistant', 'I will look at it first.\n\nThe list is tidy.', false),
    ]);
  });

  test('that was undone leaves nothing behind as the next one begins', () async {
    begins();
    await open();
    await event(ConduitEvents.turnStarted);
    ends();
    await event(ConduitEvents.turnFinished);
    rows.removeWhere((row) => (row['id']! as int) > 12);
    told.clear();
    running = true;
    pending = [startedRow('adm-2', 'And the ropes?')];
    rows.add(row(21, 'user', 'And the ropes?'));
    frame('session.info', {'running': true, 'pending': pending});
    await event(ConduitEvents.turnStarted);
    check(await shown()).deepEquals([
      ('user', 'Which boats are in?', false),
      ('assistant', 'All but one.', false),
      ('user', 'And the ropes?', false),
      ('assistant', '', true),
    ]);
  });

  test('has its card where the approval is asked for as the chat is read', () async {
    begins();
    asRead = () {
      prompts.add(approval);
      frame('approval.request', approval);
    };
    subscribeWindow(events, turns, 'window', [_chat]);
    final card = await event(ConduitEvents.uiRequest);
    check(UiRequest.fromJson(card.payload).messageCode).equals('hermes.approval');
    check(turns.isRunning(_chat)).isTrue();
  });

  test('is whole where it ends as the chat is read', () async {
    begins();
    await chats.get(_chat);
    asRead = ends;
    subscribeWindow(events, turns, 'window', [_chat]);
    await event(ConduitEvents.chatsChanged, (it) => it['chatId'] == _chat);
    await pumpEventQueue(times: 200);
    check(turns.isRunning(_chat)).isFalse();
    check((await shown()).last.$2).endsWith('The list is tidy.');
    check((await shown()).last.$3).isFalse();
  });

  // The end is told some steps after the rows were served, at each a little later: the
  // read has them, and the app still works on them.
  for (final opened in [true, false]) {
    for (var steps = 0; steps < 60; steps += 5) {
      test('is whole where it ends $steps steps after its words were read, '
          '${opened ? 'in an open chat' : 'as the chat is opened'}', () async {
        begins();
        void soon() => unawaited(() async {
          for (var i = 0; i < steps; i++) {
            await Future<void>.delayed(Duration.zero);
          }
          ends();
        }());
        if (opened) {
          await open();
          await event(ConduitEvents.turnStarted);
          asRead = soon;
          frame('session.info', {'running': true, 'pending': pending});
          await event(ConduitEvents.turnFinished);
        } else {
          await chats.get(_chat);
          told.clear();
          asRead = soon;
          subscribeWindow(events, turns, 'window', [_chat]);
          // Followed to its end, or over before it could be.
          await Future.any([
            event(ConduitEvents.turnFinished),
            event(ConduitEvents.chatsChanged, (it) => it['chatId'] == _chat),
          ]);
          if (of(ConduitEvents.turnStarted).isNotEmpty) {
            await event(ConduitEvents.turnFinished);
          }
        }
        final last = (await shown()).last;
        check((last.$1, last.$3)).equals(('assistant', false));
        check(last.$2).endsWith('The list is tidy.');
      });
    }
  }

  for (final (what, waits) in [
    ('', const <Map<String, Object?>>[]),
    (', its approval waiting', [approval]),
    (', its question waiting', [question]),
  ]) {
    test('goes on as the window leaves, and as the app quits$what', () async {
      begins(waits: waits);
      await open();
      await event(ConduitEvents.turnStarted);
      if (waits.isNotEmpty) await event(ConduitEvents.uiRequest);
      subscribeWindow(events, turns, 'window', const []);
      await pumpEventQueue();
      check(sent(answering)).isEmpty();

      // The app quits: its last window goes first.
      events.detach('window');
      requests.onWindowsChanged();
      await pumpEventQueue(times: 200);
      check(sent(answering)).isEmpty();
      if (what.contains('approval')) {
        // What a window that comes back is shown.
        check(requests.pending.single.messageCode).equals('hermes.approval');
      }
      await quit();
      await pumpEventQueue(times: 200);
      check(sent(answering)).isEmpty();
      check(stops()).isEmpty();
    });
  }

  test('is over here once another connection is in use, and goes on there',
      () async {
    begins(waits: [approval]);
    await open();
    final card = UiRequest.fromJson(
      (await event(ConduitEvents.uiRequest)).payload,
    );
    final other = await FakeHermesGateway.start();
    addTearDown(other.close);
    await hermes.saveSettings(
      HermesSettingsEdit(
        baseUrl: other.baseUrl,
        mode: 'desktop',
        legacyToken: 'token',
      ),
    );
    await event(ConduitEvents.turnFinished);
    await event(
      ConduitEvents.uiSettled,
      (it) => it['requestId'] == card.requestId,
    );
    check(turns.isRunning(_chat)).isFalse();
    check(stops()).isEmpty();
    check(sent(answering)).isEmpty();
  });

  test('is followed again as the next one begins', () async {
    begins();
    await open();
    await event(ConduitEvents.turnStarted);
    ends();
    await event(ConduitEvents.turnFinished);
    told.clear();
    running = true;
    pending = [startedRow('adm-2', 'And the ropes?')];
    rows.add(row(16, 'user', 'And the ropes?'));
    frame('session.info', {'running': true, 'pending': pending});
    await event(ConduitEvents.turnStarted);
    check(
      (await shown()).skip(4),
    ).deepEquals([('user', 'And the ropes?', false), ('assistant', '', true)]);
  });
}
