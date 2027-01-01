@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/hermes/models/hermes_session.dart'
    show HermesSessionSummary;
import 'package:conduit_core/features/chat/composer/composer_draft_context.dart'
    show hermesChatDrafts;
import 'package:conduit_core/models/chat_message.dart' show ChatMessage;
import 'package:conduit_core/providers/app_providers.dart' show modelsProvider;
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show chatMessagesProvider;
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart'
    show hermesApiServiceProvider;
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart'
    show HermesDesktopApiService, HermesDesktopQueue;
import 'package:conduit_core/features/hermes/services/hermes_desktop_transport.dart'
    show kHermesCanonicalGatewayProtocol;
import 'package:conduit_core/features/push/providers/push_providers.dart'
    show hermesSessionWatchWithoutPush;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_hermes_gateway.dart';
import 'support/window.dart';

part 'hermes_running_turn_stopped_cases.dart';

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
  late ProviderContainer core;
  late HermesDesktopApiService Function() desktop;

  /// Once this device has given what it keeps of the chat, as it does for each read.
  late Future<void> Function() readsKept;
  late bool running;
  late List<Map<String, Object?>> rows;
  late List<Map<String, Object?>> prompts;

  /// What the gateway lists as running, and what it does as the messages are read.
  late List<Map<String, Object?>> pending;
  FutureOr<void> Function()? asRead;

  /// How many reads of the messages are refused from now on.
  late int refusesReads;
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

  /// An event of the running turn, numbered as a gateway numbers a session's.
  Map<String, Object?> numbered(
    int seq,
    String type, [
    Map<String, Object?> payload = const {},
  ]) => {
    'type': type,
    'session_id': 'stored-1',
    'payload': payload,
    'admission_id': 'adm-1',
    'execution_generation': 2,
    'replay_epoch': 'epoch-1',
    'seq': seq,
  };

  Iterable<String> sent(Set<String> methods) => [
    for (final (method, _) in gateway.calls)
      if (methods.contains(method)) method,
  ];

  /// Once the gateway was asked [method]: nothing tells the window of that.
  Future<void> asked(String method, {bool answers = false}) async {
    final heard = Completer<void>();
    final then = answers ? gateway.answers[method] : null;
    gateway.answers[method] = (params) {
      if (!heard.isCompleted) heard.complete();
      return then?.call(params) ?? const <String, Object?>{'status': 'ok'};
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

  /// How much Hermes was asked, once all is answered and it is asked nothing more: over
  /// some answers of its own, which leave the app time to ask.
  Future<int> asksNoMore() async {
    int asked() => gateway.calls.length + gateway.restCalls.length;
    final first = asked();
    final client = HttpClient();
    addTearDown(client.close);
    for (var quiet = 0, before = first; quiet < 10;) {
      check(because: 'it goes on asking', asked() - first).isLessThan(100);
      final request = await client.get(
        '127.0.0.1',
        Uri.parse(gateway.baseUrl).port,
        '/api/status',
      );
      await (await request.close()).drain<void>();
      await readsKept();
      final rests = gateway.unanswered == 0 && asked() == before;
      quiet = rests ? quiet + 1 : 0;
      before = asked();
    }
    return asked();
  }

  /// How often the chat's messages were asked for.
  int reads() => gateway.restCalls
      .where((call) => call.$2.path.endsWith('/messages'))
      .length;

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

  /// Once the window has the running turn as [answer]. It is told of each change.
  Future<void> shows(String answer) async {
    while (true) {
      final told = arrivals.stream.first..ignore();
      if ((await shown()).last == ('assistant', answer, true)) return;
      await told;
    }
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
    refusesReads = 0;
    gateway.rest['GET /api/sessions/stored-1/messages'] = (uri, _) async {
      if (refusesReads > 0) {
        refusesReads--;
        return (409, {'detail': 'not now'});
      }
      final now = [...rows];
      final then = asRead;
      asRead = null;
      await then?.call();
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
    final container = core = runtime.container;
    desktop = () =>
        container.read(hermesApiServiceProvider)! as HermesDesktopApiService;
    readsKept = () {
      final (:scope, :store) = hermesChatDrafts(container.read, gateway.baseUrl);
      return store.hasUnsettledEdits(scope, _chat);
    };
    requests = UiRequestsService(events);
    runtime.window.uiRequests.attach(requests);
    hermes = HermesService(container, events: events);
    turns = TurnsService(
      container,
      events,
      uiRequests: requests,
      hermes: hermes,
      pause: (_) async {},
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
      chats.dispose();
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
    gateway.answers['session.events.since'] = (_) => {
      'epoch': 'epoch-1',
      'truncated': false,
      'events': [numbered(3, 'message.start')],
    };
    gateway.answers['clarify.respond'] = (_) {
      prompts.clear();
      return const {'status': 'ok'};
    };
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

    // Words come while the chat is read again: they are drawn on what was read before.
    final reads = Completer<void>();
    final held = Completer<void>();
    asRead = () {
      reads.complete();
      return held.future;
    };
    frame('session.info', {'running': true, 'pending': pending});
    await reads.future;
    gateway.frame(numbered(8, 'message.delta', {'text': 'It is tidy.'}));
    await event(
      ConduitEvents.turnBlocks,
      (it) => '${it['blocks']}'.contains('It is tidy.'),
    );
    held.complete();
    await asksNoMore();
    check(of(ConduitEvents.uiRequest)).length.equals(1);
  });

  for (final arrives in [false, true]) {
    test('a form whose answer goes out as the connection is lost is '
        '${arrives ? 'done where Hermes has it' : 'asked again where Hermes has it not'}',
        () async {
      var listed = <Map<String, Object?>>[
        {
          'id': 'srq-1',
          'method': 'clarify',
          'params': {
            'session_id': 'stored-1',
            'questions': [
              {'qid': 'q0', 'question': 'Which list?'},
            ],
          },
        },
      ];
      final resumes = gateway.answers['session.resume']!;
      gateway.answers['session.resume'] = (params) => {
        ...resumes(params)! as Map<String, Object?>,
        'open_requests': listed,
      };
      begins();
      await open();
      Future<String> answered(int shown) async {
        await event(
          ConduitEvents.uiRequest,
          (_) => of(ConduitEvents.uiRequest).length >= shown,
        );
        final card = UiRequest.fromJson(
          of(ConduitEvents.uiRequest).last.payload,
        );
        check(card.messageCode).equals('hermes.clarify');
        final given = cards.answer(
          HermesDecisionAnswer(
            requestId: card.requestId,
            answers: const [
              HermesClarifyAnswer(questionId: 'q0', answer: 'The old one'),
            ],
          ),
        );
        if (arrives) listed = [];
        await given;
        await event(
          ConduitEvents.uiSettled,
          (it) => it['requestId'] == card.requestId,
        );
        return card.requestId;
      }

      final first = await answered(1);
      await gateway.dropSockets();
      if (arrives) {
        await asksNoMore();
        check(of(ConduitEvents.uiRequest)).length.equals(1);
        return;
      }
      check(await answered(2)).not((it) => it.equals(first));
    });
  }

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

  test('leaves no mark in the list once Hermes has stopped, which it does after the Stop', () async {
    const listed = HermesSessionSummary(id: 'stored-1', title: 'Boats');
    begins();
    await open();
    await event(ConduitEvents.turnStarted);
    final interrupted = asked('session.interrupt');
    await turns.stop(_chat);
    await interrupted;
    await event(ConduitEvents.turnFinished);
    // Read at once, as a window does.
    check(hermes.remember(listed).running).isTrue();
    await asksNoMore();
    told.clear();
    ends();
    await event(ConduitEvents.hermesChanged);
    check(hermes.remember(listed).running).isFalse();
  });

  test(
    'goes on where Hermes refuses the Stop, and is stopped by the next',
    () async {
      begins();
      await open();
      await event(ConduitEvents.turnStarted);
      gateway.answers['session.interrupt'] = (_) =>
          const FakeRpcRefusal(5000, 'busy');
      await check(turns.stop(_chat)).throws<RpcError>();
      check(turns.isRunning(_chat)).isTrue();
      check((await shown()).last.$3).isTrue();
      check(of(ConduitEvents.turnFinished)).isEmpty();

      // Its words and its cards still come.
      rows.add(row(15, 'assistant', 'Now the ropes.'));
      prompts.add(approval);
      frame('approval.request', approval);
      await event(ConduitEvents.uiRequest);
      await shows('I will look at it first.\n\nNow the ropes.');

      final interrupted = asked('session.interrupt');
      await turns.stop(_chat);
      await interrupted;
      await event(ConduitEvents.turnFinished);
      check(turns.isRunning(_chat)).isFalse();
      check((await shown()).last).equals((
        'assistant',
        'I will look at it first.\n\nNow the ropes.',
        false,
      ));
    },
  );

  test(
    'is whole at its end where the read of that is refused at first',
    () async {
      begins();
      await open();
      await event(ConduitEvents.turnStarted);
      await asksNoMore();
      refusesReads = 2;
      ends();
      await event(ConduitEvents.turnFinished);
      check((await shown()).last.$2).endsWith('The list is tidy.');
    },
  );

  test('ends where Hermes gives its messages out no more', () async {
    begins();
    await open();
    await event(ConduitEvents.turnStarted);
    await asksNoMore();
    refusesReads = 1000;
    ends();
    await event(ConduitEvents.turnFinished);
    check((await shown()).last)
        .equals(('assistant', 'I will look at it first.', false));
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

  test('asks Hermes nothing while nothing happens', () async {
    begins();
    await open();
    await event(ConduitEvents.turnStarted);
    final asked = await asksNoMore();
    // Told again what is known, it reads once.
    frame('session.info', {'running': true, 'pending': pending});
    check(await asksNoMore()).isLessThan(asked + 8);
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

  // The first read for it is refused.
  test(
    'an undo elsewhere of the only turn holds, also where Hermes answers late',
    () async {
      await open();
      await asksNoMore();
      refusesReads = 1;
      rows = [];
      frame('session.updated', {
        'operation': 'rewind',
        'rewound_count': 2,
        'revision': 4,
        'execution_generation': 2,
      });
      await asksNoMore();
      check(refusesReads).equals(0);
      check(await hermes.transcript('stored-1', reload: true)).isEmpty();
    },
  );

  // A read that is out from before the undo has the turn still.
  for (final (left, isLast) in [(2, true), (2, false), (0, true), (0, false)]) {
    test('an undo elsewhere holds, $left rows left, where an older read is '
        'answered ${isLast ? 'after' : 'before'} the one for it', () async {
      await open();
      await asksNoMore();
      final both = [...rows];
      if (left > 0) {
        both.addAll([row(13, 'user', 'And the ropes?'), row(14, 'assistant', 'Dry.')]);
        rows = [...both];
        await hermes.transcript('stored-1', reload: true);
      }
      final served = Completer<void>();
      final answers = Completer<void>();
      asRead = () {
        served.complete();
        return answers.future;
      };
      final older = hermes.transcript('stored-1', reload: true);
      await served.future;

      told.clear();
      rows = both.take(left).toList();
      final again = Completer<void>();
      if (!isLast) {
        asRead = () {
          again.complete();
          return older.then((_) {});
        };
      }
      frame('session.updated', {
        'operation': 'rewind',
        'rewound_count': 2,
        'revision': 4,
        'execution_generation': 2,
      });
      if (isLast) {
        await event(ConduitEvents.chatsChanged, (it) => it['chatId'] == _chat);
      } else {
        await again.future;
      }
      answers.complete();
      await older;
      await asksNoMore();
      final wanted = [for (final row in rows) row['content']! as String];
      check([for (final row in await shown()) row.$2]).deepEquals(wanted);
      // As the chat is opened anew.
      check([
        for (final message in await hermes.transcript('stored-1'))
          message.content,
      ]).deepEquals(wanted);
    });
  }

  test('of an automation has no question of ours before it is stored', () async {
    running = true;
    pending = [
      {...startedRow('adm-1', 'Wake up.'), 'automation': true},
    ];
    await open();
    await event(ConduitEvents.turnStarted);
    check(await shown()).deepEquals([
      ('user', 'Which boats are in?', false),
      ('assistant', 'All but one.', false),
      ('assistant', '', true),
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

  /// Once the window is told that the turn says [words].
  Future<void> says(String words) => event(
    ConduitEvents.turnBlocks,
    (it) => '${it['blocks']}'.contains('markdown: $words'),
  );

  for (final (what, kept) in [
    ('since the turn began', true),
    ('from its next step on, where Hermes no longer has its start', false),
  ]) {
    test('has its words as they are written, $what', () async {
      begins();
      // Met in the middle: it wrote for a while, and stored one step.
      gateway.answers['session.events.since'] = (_) => {
        'epoch': 'epoch-1',
        'truncated': false,
        'events': [
          if (kept) numbered(2, 'message.complete', {'text': 'All but one.'}),
          if (kept) numbered(3, 'message.start'),
          if (kept)
            numbered(4, 'message.delta', {'text': 'I will look at it first.'}),
          if (kept) numbered(5, 'tool.start', {'name': 'terminal'}),
          numbered(6, 'message.delta', {'text': 'Three boats '}),
          numbered(7, 'message.delta', {'text': 'are in'}),
        ],
      };
      await open();
      const stored = 'I will look at it first.';
      await shows(kept ? '$stored\n\nThree boats are in' : stored);

      gateway.frame(numbered(8, 'message.delta', {'text': ', one is out.'}));
      if (kept) await shows('$stored\n\nThree boats are in, one is out.');
      gateway.frame(numbered(9, 'tool.start', {'name': 'terminal'}));
      final before = [
        stored,
        if (kept) 'Three boats are in, one is out.',
      ].join('\n\n');
      gateway.frame(numbered(10, 'message.delta', {'text': 'Now'}));
      await shows('$before\n\nNow');
      await asksNoMore();
      final asked = reads();
      for (final (at, word) in ['the', 'ropes.'].indexed) {
        gateway.frame(numbered(11 + at, 'message.delta', {'text': ' $word'}));
        await shows('$before\n\nNow ${at == 0 ? 'the' : 'the ropes.'}');
      }
      await asksNoMore();
      check(because: 'words ask for no read', reads()).equals(asked);

      // Stored now, they stand once.
      rows.add(row(15, 'assistant', 'Three boats are in, one is out.'));
      frame('session.info', {'running': true, 'pending': pending});
      await shows(
        '$stored\n\nThree boats are in, one is out.\n\nNow the ropes.',
      );
      running = false;
      pending = [];
      rows.add(row(16, 'assistant', 'Now the ropes. All tidy.'));
      frame('session.info', {'running': false, 'pending': <Object?>[]});
      await event(ConduitEvents.turnFinished);
      check((await shown()).last.$2).equals(
        '$stored\n\nThree boats are in, one is out.\n\nNow the ropes. All tidy.',
      );
    });
  }

  for (final (back, moment) in [
    'its question waits',
    'it begins',
    'it is listed as running',
    'its question is stored',
    'its first words',
    'its next words',
  ].indexed) {
    test('begun elsewhere in a chat that was left has one answer, opened again '
        'as $moment', () async {
      final frames = <Map<String, Object?>>[];
      gateway.answers['session.events.since'] = (_) => {
        'epoch': 'epoch-1',
        'truncated': false,
        'events': [...frames],
      };
      void tells(String type, [Map<String, Object?> payload = const {}]) {
        frames.add(numbered(frames.length + 8, type, payload));
        gateway.frame(frames.last);
      }

      final waiting = startedRow('adm-1', 'Tidy the boat shed list.');
      final steps = [
        () {
          pending = [
            {...waiting, 'status': 'queued'},
          ];
          tells('session.info', {'running': false, 'pending': pending});
        },
        () => tells('message.start'),
        () {
          running = true;
          pending = [waiting];
          tells('session.info', {'running': true, 'pending': pending});
        },
        () => rows.add(row(13, 'user', 'Tidy the boat shed list.')),
        () => tells('message.delta', {'text': 'The list '}),
        () => tells('message.delta', {'text': 'is'}),
      ];
      await open();
      await asksNoMore();
      subscribeWindow(events, turns, 'window', const []);
      cards.forgetWindow('window');
      await asksNoMore();
      told.clear();
      for (final (n, step) in steps.indexed) {
        step();
        await asksNoMore();
        if (n == back) await open();
      }
      const before = [
        ('user', 'Which boats are in?', false),
        ('assistant', 'All but one.', false),
        ('user', 'Tidy the boat shed list.', false),
      ];
      // Its words are told, those said while no window was there, too.
      await event(
        ConduitEvents.turnBlocks,
        (it) => '${it['blocks']}'.contains('markdown: The list is'),
      );
      check((await shown()).take(3)).deepEquals(before);
      check(await shown()).length.equals(4);

      running = false;
      pending = [];
      rows.add(row(14, 'assistant', 'The list is tidy.'));
      tells('message.complete', {'text': 'The list is tidy.'});
      tells('session.info', {'running': false, 'pending': <Object?>[]});
      await event(ConduitEvents.turnFinished);
      check(await shown()).deepEquals([
        ...before,
        ('assistant', 'The list is tidy.', false),
      ]);
      check(of(ConduitEvents.turnStarted)).length.equals(1);
      check(turns.isRunning(_chat)).isFalse();
      check(stops()).isEmpty();
    });
  }

  for (final here in [true, false]) {
    test('of a message that waited in a chat left since '
        '${here ? 'has its card, which is answered here' : 'asks nothing here, sent '
              'by another device'}', () async {
      final frames = <Map<String, Object?>>[];
      gateway.answers['session.events.since'] = (_) => {
        'epoch': 'epoch-1',
        'truncated': false,
        'events': [...frames],
      };
      void tells(String type, [Map<String, Object?> payload = const {}]) {
        frames.add(numbered(frames.length + 8, type, payload));
        gateway.frame(frames.last);
      }

      await open();
      if (here) await desktop().queue('stored-1', 'Tidy the boat shed list.');
      final waiting = {
        ...startedRow('adm-1', 'Tidy the boat shed list.'),
        if (here)
          'input_id': gateway.paramsOf('prompt.submit').single['submission_id'],
      };
      pending = [
        {...waiting, 'status': 'queued'},
      ];
      tells('session.info', {'running': false, 'pending': pending});
      await asksNoMore();
      subscribeWindow(events, turns, 'window', const []);
      cards.forgetWindow('window');
      await asksNoMore();

      tells('message.start');
      running = true;
      pending = [waiting];
      tells('session.info', {'running': true, 'pending': pending});
      prompts.add(approval);
      tells('approval.request', approval);
      if (!here) {
        await asksNoMore();
        check(of(ConduitEvents.uiRequest)).isEmpty();
        return;
      }
      final card = UiRequest.fromJson(
        (await event(ConduitEvents.uiRequest)).payload,
      );
      check(card.messageCode).equals('hermes.approval');
      check(card.detail['chatId']).equals(_chat);
      final answered = asked('approval.respond');
      requests.respond(UiResponse(requestId: card.requestId, choice: 'once'));
      await answered;
      check(gateway.paramsOf('approval.respond').single['prompt_id'])
          .equals('prompt-1');
      prompts.clear();
      running = false;
      pending = [];
      tells('message.complete', {'text': 'The list is tidy.'});
      tells('session.info', {'running': false, 'pending': <Object?>[]});
      await asksNoMore();
      check(turns.isRunning(_chat)).isFalse();
      check(stops()).isEmpty();
    });
  }

  test('has all its words again after the connection was lost', () async {
    begins();
    final kept = [
      numbered(3, 'message.start'),
      numbered(4, 'message.delta', {'text': 'Three '}),
    ];
    gateway.answers['session.events.since'] = (_) => {
      'epoch': 'epoch-1',
      'truncated': false,
      'events': [...kept],
    };
    await open();
    await event(ConduitEvents.turnStarted);
    const first = 'I will look at it first.\n\n';
    await shows('${first}Three');
    // Said while nobody heard it.
    kept.add(numbered(5, 'message.delta', {'text': 'boats '}));
    await gateway.dropSockets();
    await shows('${first}Three boats');
    kept.add(numbered(6, 'message.delta', {'text': 'are in.'}));
    gateway.frame(kept.last);
    await shows('${first}Three boats are in.');
  });

  test(
    'keeps its words as another message is taken out of the queue',
    () async {
      begins();
      gateway.answers['session.events.since'] = (_) => {
        'epoch': 'epoch-1',
        'truncated': false,
        'events': [
          numbered(3, 'message.start'),
          numbered(4, 'message.delta', {'text': 'Three boats '}),
        ],
      };
      await open();
      const first = 'I will look at it first.\n\n';
      await shows('${first}Three boats');
      gateway.frame({
        ...numbered(5, 'message.complete', {'outcome': 'cancelled'}),
        'admission_id': 'adm-7',
      });
      gateway.frame(numbered(6, 'message.delta', {'text': 'are in.'}));
      await shows('${first}Three boats are in.');
    },
  );

  /// Another device's turn begins in the chat, which is open and idle: its words come
  /// from [kept] on, which is what Hermes gives again.
  Future<List<Map<String, Object?>>> beginsInTheOpenChat() async {
    final kept = <Map<String, Object?>>[];
    gateway.answers['session.events.since'] = (params) => {
      'epoch': 'epoch-1',
      'truncated': false,
      'events': [
        for (final event in kept)
          if ((event['seq']! as int) > (params['last_seen'] as int)) event,
      ],
    };
    await open();
    await asksNoMore();
    final turn = startedRow('adm-1', 'Ring the bells.');
    gateway.frame(
      numbered(8, 'session.info', {
        'running': false,
        'pending': [
          {...turn, 'status': 'queued'},
        ],
      }),
    );
    running = true;
    pending = [turn];
    rows.add(row(13, 'user', 'Ring the bells.'));
    for (final event in [
      numbered(9, 'message.start'),
      numbered(10, 'session.info', {'running': true, 'pending': pending}),
      numbered(11, 'message.delta', {'text': 'Bell 1 rings.'}),
    ]) {
      kept.add({...event, 'admission_id': 'adm-1'});
      gateway.frame(kept.last);
    }
    await event(ConduitEvents.turnStarted);
    await says('Bell 1 rings.');
    return kept;
  }

  for (final away in [true, false]) {
    test('begun in the open chat, it goes on where '
        '${away ? 'Hermes is away as Stop is pressed' : 'Hermes refuses the Stop'}',
        () async {
      final kept = await beginsInTheOpenChat();
      if (away) {
        // A proxy before it answers 503 for it, also to the turn's own next try.
        final refused = gateway.refused.stream.first;
        gateway.refuseSockets = true;
        await gateway.dropSockets();
        await refused;
        await pumpEventQueue(times: 200);
      } else {
        for (final method in ['prompt.cancel', 'session.interrupt']) {
          gateway.answers[method] = (_) => const FakeRpcRefusal(5000, 'busy');
        }
      }
      await check(turns.stop(_chat)).throws<RpcError>();
      check(turns.isRunning(_chat)).isTrue();
      check(of(ConduitEvents.turnFinished)).isEmpty();
      check((await shown()).last.$3).isTrue();

      // Said while nobody heard it, where Hermes is away.
      kept.add({
        ...numbered(12, 'message.delta', {'text': ' Bell 2 rings.'}),
        'admission_id': 'adm-1',
      });
      if (away) {
        gateway.refuseSockets = false;
        await gateway.onceBack(() => desktop().readQueue('stored-1'));
        kept.add({
          ...numbered(13, 'message.delta', {'text': ' Bell 3 rings.'}),
          'admission_id': 'adm-1',
        });
      }
      gateway.frame(kept.last);
      final words = 'Bell 1 rings. Bell 2 rings.${away ? ' Bell 3 rings.' : ''}';
      await says(words);
      final stopped = asked('prompt.cancel');
      await turns.stop(_chat);
      await stopped;
      await event(ConduitEvents.turnFinished);
      await asksNoMore();
      check((await shown()).last).equals(('assistant', words, false));
      check((await turns.readChat(_chat)).messages.last.content).equals(words);
      if (!away) check(sent({'prompt.cancel'})).length.equals(2);
    });
  }

  // Hermes no longer has what was said meanwhile, but stores the answer whole.
  // What it stores first, as it is asked at once after a Stop.
  for (final (atEnd, stops, first) in [
    (false, false, null),
    (true, false, null),
    (false, true, null),
    (false, true, 'nothing'),
    (false, true, ''),
    (false, true, 'Bell 1 rings. Bell 2'),
  ]) {
    test('begun in the open chat, it is whole after ${stops ? 'a Stop' : 'its end'} '
        'where words were missed ${atEnd ? 'at its end' : 'in its middle'}'
        '${switch (first) {
          null => '',
          'nothing' => ', and the turn is not stored yet',
          '' => ', and the answer is not stored yet',
          _ => ', and the answer is stored in part',
        }}', () async {
      await beginsInTheOpenChat();
      gateway.answers['session.events.since'] = (_) => {
        'epoch': 'epoch-1',
        'truncated': true,
        'events': const <Object?>[],
      };
      gateway.answers['prompt.receipt'] = (_) => {
        'admission_id': 'adm-1',
        'status': running ? 'started' : 'terminal',
      };
      const whole = 'Bell 1 rings. Bell 2 rings. Bell 3 rings.';
      final seen = <String>[];
      void over() {
        running = false;
        pending = [];
        if (first == null) {
          rows.add(row(14, 'assistant', whole));
          return;
        }
        final asked = rows.last;
        if (first == 'nothing') {
          rows.remove(asked);
        } else if (first.isNotEmpty) {
          rows.add(row(14, 'assistant', first));
        }
        asRead = () {
          // Never fewer words than before.
          asRead = () async {
            seen.add((await shown()).last.$2);
            rows
              ..removeWhere((it) => (it['id']! as int) > 12)
              ..addAll([asked, row(14, 'assistant', whole)]);
          };
        };
      }

      if (atEnd) over();
      final again = asked('session.events.since', answers: true);
      await gateway.dropSockets();
      await again;
      if (!atEnd) {
        await asksNoMore();
        gateway.frame({
          ...numbered(30, 'message.delta', {'text': ' Bell 3 rings.'}),
          'admission_id': 'adm-1',
        });
        await says('Bell 1 rings. Bell 3 rings.');
        over();
        if (stops) await turns.stop(_chat);
        for (final event in [
          numbered(31, 'message.complete'),
          numbered(32, 'session.info', {'running': false, 'pending': pending}),
        ]) {
          gateway.frame({...event, 'admission_id': 'adm-1'});
        }
      }
      await event(ConduitEvents.turnFinished);
      await asksNoMore();
      check((await shown()).skip(2)).deepEquals([
        ('user', 'Ring the bells.', false),
        ('assistant', whole, false),
      ]);
      check(seen).deepEquals([if (first != null) 'Bell 1 rings. Bell 3 rings.']);
    });
  }

  _stoppedHereCases(
    () => (
      gateway: gateway,
      events: events,
      turns: turns,
      chats: chats,
      core: core,
      desktop: desktop,
      rows: rows,
      told: told,
      arrivals: arrivals,
    ),
    runs: (now) {
      running = now.isNotEmpty;
      pending = now;
    },
    event: event,
    asked: asked,
    shown: shown,
    asksNoMore: asksNoMore,
    open: open,
    says: says,
    numbered: numbered,
    startedRow: startedRow,
    row: row,
  );

  test('begun in the open chat, its chat stays as it is where Hermes is switched off '
      'before the missed words are read', () async {
    await beginsInTheOpenChat();
    gateway.answers['session.events.since'] = (_) => {
      'epoch': 'epoch-1',
      'truncated': true,
      'events': const <Object?>[],
    };
    gateway.answers['prompt.receipt'] = (_) => {
      'admission_id': 'adm-1',
      'status': 'started',
    };
    final again = asked('session.events.since', answers: true);
    await gateway.dropSockets();
    await again;
    await asksNoMore();
    final off = hermes.saveSettings(
      HermesSettingsEdit(
        enabled: false,
        baseUrl: gateway.baseUrl,
        mode: 'desktop',
        desktopAuthKind: 'legacyToken',
      ),
    );
    await event(ConduitEvents.turnFinished);
    await off;
    await pumpEventQueue();
    final scope = await turns.holdScope(_chat);
    addTearDown(() => turns.releaseScope(_chat));
    check([
      for (final message in scope.read(chatMessagesProvider))
        (message.role, message.content),
    ]).deepEquals([
      ('user', 'Which boats are in?'),
      ('assistant', 'All but one.'),
      ('user', 'Ring the bells.'),
      ('assistant', 'Bell 1 rings.'),
    ]);
  });

  for (final (what, followed) in [
    ('a turn that was there', false),
    ('a turn that was followed here', true),
  ]) {
    test('an undo elsewhere takes $what away', () async {
      if (followed) {
        begins();
        await open();
        await event(ConduitEvents.turnStarted);
        ends();
        await event(ConduitEvents.turnFinished);
      } else {
        await open();
      }
      final kept = followed ? 2 : 0;
      check(await shown()).length.equals(kept + 2);
      told.clear();
      rows.removeRange(kept, rows.length);
      frame('session.updated', {
        'operation': 'rewind',
        'rewound_count': 2,
        'revision': 4,
        'execution_generation': 2,
      });
      await event(ConduitEvents.chatsChanged, (it) => it['chatId'] == _chat);
      check([for (final row in await shown()) row.$2])
          .deepEquals([for (final row in rows) row['content']! as String]);
      check(of(ConduitEvents.turnStarted)).isEmpty();
    });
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

  for (final steps in [1, 2]) {
    test('gives way to one that waited, $steps steps stored by then', () async {
      begins();
      if (steps == 2) rows.add(row(15, 'assistant', 'Now the ropes.'));
      Map<String, Object?> next(String status) => {
        ...startedRow('adm-2', 'And the oars?'),
        'sequence': 2,
        'status': status,
      };
      pending.add(next('queued'));
      await open();
      final first = await event(ConduitEvents.turnStarted);
      told.clear();

      rows.add(row(16, 'assistant', 'The list is tidy.'));
      frame('message.complete', {'text': 'The list is tidy.'});
      pending = [next('queued')];
      frame('session.info', {'running': false, 'pending': pending});
      rows.add(row(17, 'user', 'And the oars?'));
      pending = [next('started')];
      gateway.frame({
        'type': 'message.start',
        'session_id': 'stored-1',
        'admission_id': 'adm-2',
        'payload': <String, Object?>{},
      });
      frame('session.info', {'running': true, 'pending': pending});
      final second = await event(
        ConduitEvents.turnStarted,
        (it) => it['messageId'] != first.payload['messageId'],
      );
      await asksNoMore();
      final both = [
        ('user', 'Tidy the boat shed list.', false),
        (
          'assistant',
          'I will look at it first.\n\n${steps == 2 ? 'Now the ropes.\n\n' : ''}'
              'The list is tidy.',
          false,
        ),
        ('user', 'And the oars?', false),
      ];
      check((await shown()).skip(2)).deepEquals([...both, ('assistant', '', true)]);
      check(of(ConduitEvents.turnStarted)).length.equals(1);

      running = false;
      pending = [];
      rows.add(row(18, 'assistant', 'Under the bench.'));
      frame('message.complete', {'text': 'Under the bench.'});
      frame('session.info', {'running': false, 'pending': <Object?>[]});
      await event(
        ConduitEvents.turnFinished,
        (it) => it['messageId'] == second.payload['messageId'],
      );
      check(
        (await shown()).skip(2),
      ).deepEquals([...both, ('assistant', 'Under the bench.', false)]);
      check(turns.isRunning(_chat)).isFalse();
    });
  }
}
