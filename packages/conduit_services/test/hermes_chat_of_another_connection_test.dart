@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show chatMessagesProvider;
import 'package:conduit_core/features/push/providers/push_providers.dart'
    show hermesSessionWatchWithoutPush;
import 'package:conduit_core/providers/app_providers.dart' show modelsProvider;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:test/test.dart';

import 'support/call_window.dart';
import 'support/core.dart';
import 'support/fake_hermes_server.dart';

/// A Hermes chat of the connection Harbour, still open after the user
/// switched to Orchard: whatever goes on in it offers to switch back. Kept,
/// it goes on in a new session on Orchard, never under Harbour's.
final class _Bench {
  _Bench._(
    this.hermes,
    this.turns,
    this.admin,
    this.harbour,
    this.orchard,
    this.call,
    this.drafts,
  );

  final DraftsService drafts;

  /// Says [words] in a call in the chat, and hears it answered.
  final Future<void> Function(String chatId, String model, String words) call;

  final HermesService hermes;
  final TurnsService turns;
  final HermesAdminService admin;
  final FakeHermesServer harbour;
  final FakeHermesServer orchard;

  /// The offers' titles, each answered with [accept].
  final asked = <String>[];
  var accept = true;

  /// Completes with the next answer.
  late Future<void> answered;

  late final String harbourId;
  late final String orchardId;
  late final String model;
  late final String chatId;
  late final String questionId;
  late final String answerId;
  late int harbourRuns;

  static Future<_Bench> start({bool scopeGone = false}) async {
    final temporary = Directory.systemTemp.createTempSync('hermes-other-test');
    addTearDown(() => temporary.deleteSync(recursive: true));
    final linger = TurnsService.lingerAfterTurn;
    if (scopeGone) TurnsService.lingerAfterTurn = Duration.zero;
    addTearDown(() => TurnsService.lingerAfterTurn = linger);
    final runtime = await startTestCore(
      temporary,
      overrides: hermesSessionWatchWithoutPush(),
    );
    addTearDown(runtime.dispose);
    final container = runtime.container;
    final harbour = await FakeHermesServer.start();
    addTearDown(harbour.close);
    final orchard = await FakeHermesServer.start();
    addTearDown(orchard.close);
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
    addTearDown(turns.dispose);
    final admin = HermesAdminService(container, hermes: hermes);
    addTearDown(admin.dispose);
    Future<void> call(String chatId, String model, String words) async {
      final speech = SpeechService(
        container,
        events: events,
        voice: VoiceService(container),
      );
      final calls = CallsService(
        container,
        events: events,
        turns: turns,
        ports: runtime.calls,
        speech: speech,
      );
      final window = CallWindow(events, calls, speech, name: 'call');
      await calls.start(CallStart(chatId: chatId, model: model));
      await window.until(() => window.listens.isNotEmpty);
      window.say(window.listens.single.listen, words);
      await window.until(() => window.spoken.join(' ').contains(words));
      await calls.end();
      events.detach('call');
      await calls.dispose();
      await speech.dispose();
    }

    final drafts = DraftsService(
      container,
      temporary: turns.temporary,
      windowsPickModels: true,
    )..hermesElsewhere = hermes.connection.elsewhere;
    final bench = _Bench._(
      hermes,
      turns,
      admin,
      harbour,
      orchard,
      call,
      drafts,
    );

    final finished = StreamController<TurnFinished>.broadcast();
    addTearDown(finished.close);
    events.attach('window', (envelope) {
      if (envelope.event == ConduitEvents.turnFinished) {
        finished.add(TurnFinished.fromJson(envelope.payload));
      }
      if (envelope.event == ConduitEvents.uiRequest) {
        final request = UiRequest.fromJson(envelope.payload);
        bench.asked.add(request.messageArgs['title'] ?? '');
        // Asked in the chat's own window.
        expect(request.detail['chatId'], bench.chatId);
        scheduleMicrotask(
          () => broker.respond(
            UiResponse(
              requestId: request.requestId,
              choice: bench.accept ? 'allow' : 'deny',
            ),
          ),
        );
      }
    });

    Future<String> save(String name, FakeHermesServer server) async =>
        (await admin.saveConnection(
          HermesConnectionEdit(
            name: name,
            baseUrl: server.baseUrl,
            apiKey: server.key,
          ),
        )).savedId!;
    bench.harbourId = await save('Harbour', harbour);
    bench.orchardId = await save('Orchard', orchard);
    await admin.activate(bench.harbourId);

    await readSettled(container, modelsProvider.future);
    final models = ModelsService(container);
    final agent = (await models.list()).models.firstWhere(
      (m) => m.id.startsWith('hermes:agent:'),
    );
    bench.model = agent.id;
    await models.select(agent.id);

    // The second chat there: the servers number their sessions alike, and
    // Orchard's first is to be another.
    late SendTurnAccepted first;
    for (final text in ['What is on today', 'When does the ferry leave']) {
      final done = finished.stream.first;
      first = await turns.send(SendTurn(text: text, model: agent.id));
      await done;
    }
    bench.chatId = first.chatId;
    // What the window shows and names.
    final held = await turns.holdForCall(
      chatId: first.chatId,
      model: agent.id,
    );
    final shown = held.scope.container.read(chatMessagesProvider);
    held.release();
    bench
      ..questionId = shown.firstWhere((m) => m.role == 'user').id
      ..answerId = shown.lastWhere((m) => m.role == 'assistant').id
      ..harbourRuns = harbour.runRequests.length;
    if (scopeGone) {
      // As the page reads it once the answer is in.
      await hermes.transcript(bench.harbourSession, reload: true);
      await pumpEventQueue();
    }
    await admin.activate(bench.orchardId);
    bench.answered = finished.stream.first;
    return bench;
  }

  /// Harbour is saved with another key, as when the user renews it.
  Future<void> renewHarbour({String? baseUrl}) {
    harbour.key = 'renewed-key';
    return admin.saveConnection(
      HermesConnectionEdit(
        id: harbourId,
        baseUrl: baseUrl ?? harbour.baseUrl,
        apiKey: harbour.key,
      ),
    );
  }

  Future<Object?> run(Future<Object?> Function(_Bench) action) =>
      action(this).then<Object?>((r) => r, onError: (Object e) => e);

  /// The words went to Harbour: a new message in the chat's session, an
  /// answer written again in one Harbour made for it.
  void expectOnHarbour({bool again = false}) {
    expect(harbour.runRequests, hasLength(harbourRuns + 1));
    final session = harbour.runRequests.last['session_id'];
    expect(harbour.sessions, contains(session));
    if (!again) expect(session, harbourSession);
    expect(orchard.runRequests, isEmpty);
  }

  /// They went to Orchard, in a session of its own, and nothing of Harbour's
  /// session with them.
  void expectOnOrchard() {
    expect(harbour.runRequests, hasLength(harbourRuns));
    final run = orchard.runRequests.single;
    expect(orchard.sessions, contains(run['session_id']));
    expect('$run', isNot(contains(harbourSession)));
  }

  String get harbourSession => chatId.substring('local:hermes_'.length);
}

void main() {
  final actions = <String, Future<Object?> Function(_Bench)>{
    'a typed message': (bench) => bench.turns.send(
      SendTurn(
        chatId: bench.chatId,
        text: 'And the last one',
        model: bench.model,
      ),
    ),
    'Regenerate': (bench) => bench.turns.regenerate(
      RegenerateTurn(
        chatId: bench.chatId,
        messageId: bench.answerId,
        model: bench.model,
      ),
    ),
    'an edited message': (bench) => bench.turns.edit(
      EditTurn(
        chatId: bench.chatId,
        messageId: bench.questionId,
        text: 'When does the train leave',
        model: bench.model,
      ),
    ),
  };

  for (final MapEntry(key: name, value: action) in actions.entries) {
    for (final accept in [true, false]) {
      final where = accept
          ? 'the chat\'s connection once the user switches'
          : 'a new session where the user stays';
      test('$name goes to $where', () async {
        final bench = await _Bench.start();
        bench.accept = accept;
        expect(await bench.run(action), isA<SendTurnAccepted>());
        await bench.answered;
        expect(bench.asked, ['Switch to Harbour?']);
        accept
            ? bench.expectOnHarbour(again: name != 'a typed message')
            : bench.expectOnOrchard();
      });
    }
  }

  for (final scopeGone in [false, true]) {
    test('after one more switch a message still offers to go back, '
        '${scopeGone ? 'long after its last answer' : 'right away'}', () async {
      final bench = await _Bench.start(scopeGone: scopeGone);
      final pier = await FakeHermesServer.start();
      addTearDown(pier.close);
      final saved = await bench.admin.saveConnection(
        HermesConnectionEdit(
          name: 'Pier',
          baseUrl: pier.baseUrl,
          apiKey: pier.key,
        ),
      );
      await bench.admin.activate(saved.savedId!);
      expect(
        await bench.run(actions['a typed message']!),
        isA<SendTurnAccepted>(),
      );
      await bench.answered;
      expect(bench.asked, ['Switch to Harbour?']);
      bench.expectOnHarbour();
      expect(pier.runRequests, isEmpty);
    });
  }

  for (final accept in [true, false]) {
    test('the first words of a call ask too, '
        '${accept ? 'switching' : 'staying'}', () async {
      final bench = await _Bench.start();
      bench.accept = accept;
      await bench.call(bench.chatId, bench.model, 'And the last one');
      expect(bench.asked, ['Switch to Harbour?']);
      accept ? bench.expectOnHarbour() : bench.expectOnOrchard();
    });
  }

  for (final accept in [true, false]) {
    test('long after its last answer it is the same, '
        '${accept ? 'switching' : 'staying'}', () async {
      final bench = await _Bench.start(scopeGone: true);
      bench.accept = accept;
      expect(
        await bench.run(actions['a typed message']!),
        isA<SendTurnAccepted>(),
      );
      await bench.answered;
      expect(bench.asked, ['Switch to Harbour?']);
      accept ? bench.expectOnHarbour() : bench.expectOnOrchard();
    });
  }

  for (final MapEntry(key: name, value: action) in actions.entries) {
    test('$name stays in the chat once its connection\'s key is '
        'renewed', () async {
      final bench = await _Bench.start();
      await bench.admin.activate(bench.harbourId);
      await bench.renewHarbour();
      expect(await bench.run(action), isA<SendTurnAccepted>());
      await bench.answered;
      expect(bench.asked, isEmpty);
      bench.expectOnHarbour(again: name != 'a typed message');
    });
  }

  test('opened again after its connection\'s key is renewed, it is read from '
      'Hermes', () async {
    final bench = await _Bench.start(scopeGone: true);
    await bench.admin.activate(bench.harbourId);
    await bench.renewHarbour();
    bench.answered.ignore();
    final stored = bench.harbour.messages[bench.harbourSession]!;
    stored.add({...stored.last, 'id': 'late', 'content': 'From pier two.'});
    final held = await bench.turns.holdForCall(
      chatId: bench.chatId,
      model: bench.model,
    );
    addTearDown(held.release);
    expect(
      held.scope.container.read(chatMessagesProvider).map((m) => m.content),
      contains(contains('From pier two.')),
    );
  });

  test('what is written in it and not sent is there with its own connection in '
      'use', () async {
    final bench = await _Bench.start(scopeGone: true);
    bench.answered.ignore();
    final ref = DraftRef(chatId: bench.chatId);
    await bench.drafts.save(
      DraftSave(chatId: bench.chatId, text: 'And the last ferry?'),
    );
    expect((await bench.drafts.get(ref)).text, 'And the last ferry?');
    await bench.admin.activate(bench.harbourId);
    await bench.hermes.transcript(bench.harbourSession, reload: true);
    expect((await bench.drafts.get(ref)).text, 'And the last ferry?');
  });

  test('it is known whose it is after its connection came and went again, with '
      'nothing of it read meanwhile', () async {
    final bench = await _Bench.start(scopeGone: true);
    bench.answered.ignore();
    final ref = DraftRef(chatId: bench.chatId);
    await bench.admin.activate(bench.harbourId);
    await bench.admin.activate(bench.orchardId);
    await bench.drafts.save(
      DraftSave(chatId: bench.chatId, text: 'And the last ferry?'),
    );
    await bench.renewHarbour();
    expect((await bench.drafts.get(ref)).text, 'And the last ferry?');
    await bench.admin.activate(bench.harbourId);
    expect((await bench.drafts.get(ref)).text, 'And the last ferry?');
  });

  test('typing in it is its connection\'s, also after its key is renewed, and '
      'not another\'s', () async {
    final bench = await _Bench.start();
    bench.answered.ignore();
    final connection = bench.hermes.connection;
    expect(connection.isElsewhere(bench.harbourSession), isTrue);
    await bench.admin.activate(bench.harbourId);
    await bench.renewHarbour();
    expect(connection.isElsewhere(bench.harbourSession), isFalse);
  });

  test('Continue in a Copy of it is refused, and works once its connection is '
      'back', () async {
    final bench = await _Bench.start();
    bench.answered.ignore();
    final there = bench.orchard.sessions.length;
    final copy = HermesContinue(chatId: bench.chatId, copy: true);
    await expectLater(
      bench.hermes.continueChat(copy),
      throwsA(
        isA<RpcError>().having(
          (e) => e.code,
          'code',
          ConduitErrorCodes.sessionExpired,
        ),
      ),
    );
    expect(bench.orchard.sessions, hasLength(there));
    await bench.admin.activate(bench.harbourId);
    final made = await bench.hermes.continueChat(copy);
    expect(bench.harbour.sessions, contains(made.id));
    expect(made.id, isNot(bench.harbourSession));
  });

  test('its connection\'s key renewed while another is in use: it is still '
      'offered', () async {
    final bench = await _Bench.start();
    await bench.renewHarbour();
    expect(
      await bench.run(actions['a typed message']!),
      isA<SendTurnAccepted>(),
    );
    await bench.answered;
    expect(bench.asked, ['Switch to Harbour?']);
    bench.expectOnHarbour();
  });

  for (final (moved, name) in [(false, 'Orchard'), (true, 'Harbour')]) {
    for (final MapEntry(key: what, value: action) in actions.entries) {
      for (final accept in [true, false]) {
        test('$what, its connection ${moved ? 'moved' : 'removed'}: '
            '${accept ? 'a new session on a yes' : 'nothing on a no'}',
            () async {
          final bench = await _Bench.start();
          bench.accept = accept;
          if (moved) {
            await bench.admin.deleteConnection(bench.orchardId);
            await bench.admin.activate(bench.harbourId);
            bench.orchard.key = 'renewed-key';
            await bench.renewHarbour(baseUrl: bench.orchard.baseUrl);
          } else {
            await bench.admin.deleteConnection(bench.harbourId);
          }
          List<int> had() => [
            for (final server in [bench.harbour, bench.orchard]) ...[
              server.sessions.length,
              server.runRequests.length,
              server.responseRequests.length,
            ],
          ];
          final before = had();
          final result = await bench.run(action);
          expect(bench.asked, ['Continue with $name?']);
          if (accept) {
            expect(result, isA<SendTurnAccepted>());
            await bench.answered;
            bench.expectOnOrchard();
          } else {
            bench.answered.ignore();
            expect(result, isA<RpcError>());
            expect(had(), before);
          }
        });
      }
    }
  }
}
