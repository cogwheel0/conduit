@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:conduit_core/database/database_provider.dart'
    show openWebUiCertifiedDatabaseServerProvider;
import 'package:conduit_core/database/local_conversation_loader.dart'
    show readStoredConversation;
import 'package:conduit_core/models/model.dart' as core;
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/sync/sync_engine.dart' show syncEngineProvider;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:conduit_services/src/queued_completions_service.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_owui_auth_server.dart';
import 'support/step_clock.dart';
import 'support/window.dart';

/// A message Open WebUI holds until a reply running in its chat ends never
/// becomes a turn: Open WebUI's own client takes every answer of it away at
/// once and shows the question waiting. The windows hear each answer end
/// held, once, and nothing start; the chat is announced once it shows that.
void main() {
  late CoreRuntime runtime;
  late FakeOwuiAuthServer owui;
  late EventBus events;
  late TurnsService turns;
  late QueuedCompletionsService queued;
  late StepClock clock;

  setUp(() async {
    final temporary = Directory.systemTemp.createTempSync('turns-held');
    addTearDown(() => temporary.deleteSync(recursive: true));
    runtime = await startTestCore(
      temporary,
      outboxDrainGate: drainsInTurn(() => runtime),
    );
    addTearDown(runtime.dispose);
    owui =
        await FakeOwuiAuthServer.start(
            users: const {
              'ada@example.com': (
                id: 'user-ada',
                name: 'Ada',
                password: 'pw-ada',
              ),
            },
          )
          ..models = const ['kettle-model'];
    addTearDown(owui.close);
    events = EventBus();
    final accounts = AccountsService(runtime.container, events: events);
    addTearDown(accounts.dispose);
    final auth = AuthService(runtime.container);
    addTearDown(auth.dispose);
    final added = await accounts.add(
      AddAccount(
        server: ServerDraft(name: 'Lab', url: owui.url),
        force: true,
      ),
    );
    final accountId = added.accounts.activeAccountId!;
    await auth.loginWithPassword(
      const PasswordLogin(username: 'ada@example.com', password: 'pw-ada'),
    );
    await runtime.container.read(activeServerProvider.future);
    // As in turns_queue_test.dart: a chat on the server opens as the
    // account's once its user is bound.
    final storage = runtime.container.read(optimizedStorageServiceProvider);
    final bound = Completer<void>();
    final watch = runtime.container.listen<Object?>(
      openWebUiCertifiedDatabaseServerProvider,
      (_, _) => Future<void>.microtask(() async {
        final registry = await storage.getOpenWebUiRegistryStrict();
        if (registry.account(accountId)?.userId != null && !bound.isCompleted) {
          bound.complete();
        }
      }),
      fireImmediately: true,
    );
    addTearDown(watch.close);
    await bound.future;
    clock = StepClock();
    queued = QueuedCompletionsService(runtime.container, events);
    addTearDown(queued.dispose);
    turns = TurnsService(
      runtime.container,
      events,
      now: clock.now,
      pause: clock.pause,
      queued: queued,
    );
    addTearDown(turns.dispose);
    runtime.container
        .read(selectedModelProvider.notifier)
        .set(const core.Model(id: 'kettle-model', name: 'kettle-model'));
  });

  /// Completes once [ok] holds: checked now, and after each event the
  /// daemon sends, with the clock moving meanwhile.
  Future<void> until(bool Function() ok) {
    if (ok()) return Future<void>.value();
    final done = Completer<void>();
    late final void Function() untap;
    untap = events.tap((_, _, _) {
      if (done.isCompleted || !ok()) return;
      // The check can publish an event itself, whose tap completed [done].
      if (done.isCompleted) return;
      done.complete();
      scheduleMicrotask(untap);
    });
    return clock.during(done.future);
  }

  const chatId = 'chat-tea-caddy';
  late List<EventEnvelope> window;

  /// A window that shows the chat.
  void show() {
    window = <EventEnvelope>[];
    events.attach('window', window.add);
    subscribeWindow(events, turns, 'window', <String>[chatId]);
  }

  /// Another device asks in the chat: what ends its answer.
  Completer<void> askedElsewhere() {
    final ends = owui.chats.runElsewhere(chatId);
    owui.chats.chatActive(chatId, active: true);
    return ends;
  }

  /// The server's word that the chat is answering has come.
  Future<void> answering() {
    final done = Completer<void>();
    final watch = runtime.container.listen(activeChatIdsProvider, (_, now) {
      if (now.contains(chatId) && !done.isCompleted) done.complete();
    }, fireImmediately: true);
    return clock.during(done.future).whenComplete(watch.close);
  }

  String answerId() =>
      ((owui.chats.stored[chatId]!['chat'] as Map)['history']
              as Map)['currentId']
          as String;

  /// The answer is over, with the task that wrote it.
  Future<void> end(Completer<void> ends) async {
    ends.complete();
    await pumpEventQueue();
    owui.chats.chatActive(chatId, active: false);
  }

  Iterable<EventEnvelope> heard(String event) =>
      window.where((e) => e.event == event);

  for (final (what, before) in [
    ('a chat a window shows', _Before.shown),
    ('a chat opened while it is written', _Before.nothing),
    ('a chat that an answer of ours was just written in', _Before.answered),
  ]) {
    test('an answer another device asks for is a turn in $what', () async {
      owui.chats.seed(chatId, userId: 'user-ada');
      if (before != _Before.nothing) show();
      if (before == _Before.answered) {
        final ours = await clock.during(
          turns.send(
            const SendTurn(
              chatId: chatId,
              model: 'kettle-model',
              text: 'Is the kettle on?',
            ),
          ),
        );
        await until(
          () => heard(ConduitEvents.turnCompleted)
              .any((e) => e.payload['messageId'] == ours.assistantMessageId),
        );
        await clock.during(syncAtRest(runtime));
        window.clear();
      }
      final ends = askedElsewhere();
      final answer = answerId();
      if (before == _Before.nothing) {
        await answering();
        show();
      }
      await until(() => heard(ConduitEvents.turnStarted).isNotEmpty);
      expect(
        heard(ConduitEvents.turnStarted).single.payload['messageId'],
        answer,
      );
      expect(turns.answersAnAccountChangeEnds, isFalse);

      owui.chats.say(chatId, answer, {'content': 'Eggs, milk'});
      await until(
        () =>
            heard(ConduitEvents.turnDelta)
                .any((e) => '${e.payload['text']}'.contains('milk')),
      );
      // Ours waits for it, as for an answer of ours.
      await expectLater(
        clock.during(
          turns.send(
            const SendTurn(
              chatId: chatId,
              model: 'kettle-model',
              text: 'And the pantry?',
            ),
          ),
        ),
        throwsA(
          isA<RpcError>().having(
            (e) => e.args['reason'],
            'reason',
            'generating',
          ),
        ),
      );
      final asked = owui.chats.completions.length;

      await end(ends);
      await until(() => heard(ConduitEvents.turnCompleted).isNotEmpty);
      expect(
        heard(ConduitEvents.turnCompleted).single.payload['text'],
        'Eggs, flour.',
      );
      expect(heard(ConduitEvents.turnStarted), hasLength(1));
      expect(owui.chats.completions, hasLength(asked));
      expect(owui.chats.stopped, isEmpty);
    });
  }

  /// The answer [askedElsewhere] began, in the server's chat.
  Map<String, dynamic> stored() =>
      (((owui.chats.stored[chatId]!['chat'] as Map)['history']
                  as Map)['messages']
              as Map)[answerId()]
          as Map<String, dynamic>;

  /// Its question goes to a second model too, whose answer is not done.
  void compared() {
    final history =
        (owui.chats.stored[chatId]!['chat'] as Map)['history'] as Map;
    final messages = history['messages'] as Map<String, dynamic>;
    final first = stored()..['modelIdx'] = 0;
    messages['second-answer'] = <String, dynamic>{
      ...first,
      'id': 'second-answer',
      'modelIdx': 1,
      'content': 'Flour,',
      'done': false,
    };
    ((messages[first['parentId']] as Map)['childrenIds'] as List).add(
      'second-answer',
    );
    first.addAll({'content': 'Eggs.', 'done': true});
  }

  Future<void> started() =>
      until(() => heard(ConduitEvents.turnStarted).isNotEmpty);

  for (final (what, shape, live) in [
    (
      'that its device marks as streaming',
      () => stored()['isStreaming'] = true,
      true,
    ),
    // The other's words come with its end.
    ('of which the shown one is done', compared, false),
  ]) {
    test('an answer $what is followed in a chat already open here', () async {
      owui.chats.seed(chatId, userId: 'user-ada');
      show();
      await clock.during(
        turns.send(
          const SendTurn(
            chatId: chatId,
            model: 'kettle-model',
            text: 'Is the kettle on?',
          ),
        ),
      );
      await until(() => heard(ConduitEvents.turnCompleted).isNotEmpty);
      await clock.during(syncAtRest(runtime));
      window.clear();
      final ends = owui.chats.runElsewhere(chatId);
      shape();
      owui.chats.chatActive(chatId, active: true);
      await started();
      expect(turns.isRunning(chatId), isTrue);
      if (live) {
        owui.chats.say(chatId, answerId(), {'content': 'Eggs, milk'});
        await until(
          () =>
              heard(ConduitEvents.turnDelta)
                  .any((e) => '${e.payload['text']}'.contains('milk')),
        );
      }
      await end(ends);
      await until(() => heard(ConduitEvents.turnCompleted).isNotEmpty);
      expect(heard(ConduitEvents.turnStarted), hasLength(1));
    });
  }

  test('an answer that starts while the chat still counts as answering is '
      'followed', () async {
    owui.chats.seed(chatId, userId: 'user-ada');
    show();
    // Done, while its task goes on: it makes a title.
    askedElsewhere();
    owui.chats.say(chatId, answerId(), {'content': 'Eggs.', 'done': true});
    await answering();
    await clock.during(syncAtRest(runtime));
    await pumpEventQueue();
    window.clear();

    askedElsewhere();
    await started();
    expect(
      heard(ConduitEvents.turnStarted).single.payload['messageId'],
      answerId(),
    );
  });

  test(
    'one that starts before the last one is over here is followed next',
    () async {
      owui.chats.seed(chatId, userId: 'user-ada');
      show();
      final first = askedElsewhere();
      final before = answerId();
      await started();
      final second = askedElsewhere();
      final next = answerId();
      owui.chats.say(chatId, before, {'content': 'Eggs.', 'done': true});
      first.complete();
      await until(
        () =>
            heard(ConduitEvents.turnStarted)
                .any((e) => e.payload['messageId'] == next),
      );
      await end(second);
      await until(() => !turns.isRunning(chatId));
      expect(heard(ConduitEvents.turnStarted), hasLength(2));
    },
  );

  test("another person's answer in a shared chat is no turn here", () async {
    owui.chats.seed(chatId, userId: 'user-ada');
    owui.chats.runElsewhere(chatId);
    stored()['user_id'] = 'user-bea';
    owui.chats.chatActive(chatId, active: true);
    await answering();
    show();
    await clock.during(syncAtRest(runtime));
    await clock.during(pumpEventQueue(times: 200));
    expect(heard(ConduitEvents.turnStarted), isEmpty);
  });

  test('a window that comes while the chat is looked at has it looked at '
      'once', () async {
    owui.chats.seed(chatId, userId: 'user-ada');
    askedElsewhere();
    await answering();
    events.attach('second', (_) {});
    var looks = 0;
    final looked = Completer<void>();
    owui.onRequest = (request) {
      if (request != 'GET /api/tasks/chat/$chatId') return;
      looks++;
      if (!looked.isCompleted) looked.complete();
    };
    final answers = owui.chats.holdTaskLists = Completer<void>();
    show();
    await clock.during(looked.future);
    subscribeWindow(events, turns, 'second', const <String>[chatId]);
    await clock.during(syncAtRest(runtime));
    await clock.during(pumpEventQueue(times: 200));
    expect(looks, 1);
    owui.chats.holdTaskLists = null;
    answers.complete();
    await started();
    expect(heard(ConduitEvents.turnStarted), hasLength(1));
  });

  test('an address change neither counts nor stops it', () async {
    owui.chats.seed(chatId, userId: 'user-ada');
    show();
    askedElsewhere();
    await started();
    expect(turns.addressAnswering, isFalse);
    expect(turns.addressAnswers, isEmpty);
    await clock.during(turns.stopAddressAnswers());
    expect(owui.chats.stopped, isEmpty);
    expect(turns.isRunning(chatId), isTrue);
  });

  test('a chat opened before the answer came is opened on it', () async {
    owui.chats.seed(chatId, userId: 'user-ada');
    // Read here as it was, as a window that lists it does.
    await clock.during(
      runtime.container.read(syncEngineProvider.notifier).pullChatNow(chatId),
    );
    final kept = runtime.container.listen(
      loadConversationProvider(chatId),
      (_, _) {},
    );
    addTearDown(kept.close);
    await clock.during(
      readSettled(runtime.container, loadConversationProvider(chatId).future),
    );
    show();
    askedElsewhere();
    await started();
    expect(
      heard(ConduitEvents.turnStarted).single.payload['messageId'],
      answerId(),
    );
  });

  test('what the server does after an answer is no turn', () async {
    owui.chats.seed(chatId, userId: 'user-ada');
    // The answer is done, and the task goes on: it makes a title.
    askedElsewhere();
    owui.chats.say(chatId, answerId(), {'content': 'Eggs.', 'done': true});
    await answering();
    show();
    await clock.during(syncAtRest(runtime));
    await pumpEventQueue();
    expect(heard(ConduitEvents.turnStarted), isEmpty);
    expect(turns.isRunning(chatId), isFalse);
  });

  test('Stop ends an answer of another device', () async {
    owui.chats.seed(chatId, userId: 'user-ada');
    show();
    askedElsewhere();
    await until(() => heard(ConduitEvents.turnStarted).isNotEmpty);
    await clock.during(turns.stop(chatId));
    expect(owui.chats.stopped, hasLength(1));
    expect(turns.isRunning(chatId), isFalse);
  });

  test('an answer another device asks for in a chat no window shows is read '
      'once as it ends', () async {
    owui.chats.seed(chatId, userId: 'user-ada');
    askedElsewhere();
    await answering();
    await clock.during(syncAtRest(runtime));
    final reads = owui.chats.chatReads..clear();
    owui.chats.say(chatId, answerId(), {'content': 'Eggs.', 'done': true});
    String? words;
    for (var i = 0; i < 100 && words != 'Eggs.'; i++) {
      await clock.during(pumpEventQueue());
      final chat = await readStoredConversation(runtime.container, chatId);
      words = chat?.messages.last.content;
    }
    expect(words, 'Eggs.');
    expect(reads[chatId], 1);
  });

  test('an answer asked for here is read by its turn alone as it ends, in a '
      'chat no window shows', () async {
    owui.chats.seed(chatId, userId: 'user-ada');
    await clock.during(syncAtRest(runtime));
    final reads = owui.chats.chatReads;
    window = <EventEnvelope>[];
    events.attach('window', window.add);
    reads.clear();
    await clock.during(
      turns.send(
        const SendTurn(
          chatId: chatId,
          model: 'kettle-model',
          text: 'Is the kettle on?',
        ),
      ),
    );
    await until(() => heard(ConduitEvents.turnFinished).isNotEmpty);
    await clock.during(turns.settled(chatId));
    // Once by its stream and once by the turn, as without the other's rule.
    expect(reads[chatId], 2);
  });

  test('ours alone are stopped as these services end', () async {
    owui.chats.seed(chatId, userId: 'user-ada');
    show();
    askedElsewhere();
    await until(() => heard(ConduitEvents.turnStarted).isNotEmpty);
    await clock.during(turns.dispose());
    expect(owui.chats.stopped, isEmpty);
  });
}

enum _Before { shown, nothing, answered }
