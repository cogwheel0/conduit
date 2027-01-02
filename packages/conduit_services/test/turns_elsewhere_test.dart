@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:conduit_core/database/database_provider.dart'
    show appDatabaseProvider, openWebUiCertifiedDatabaseServerProvider;
import 'package:conduit_core/models/model.dart' as core;
import 'package:conduit_core/providers/answering_chats.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/socket_service.dart' show SocketService;
import 'package:conduit_core/sync/sync_engine.dart' show syncEngineProvider;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:conduit_services/src/queued_completions_service.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_owui_auth_server.dart';
import 'support/step_clock.dart';
import 'support/until.dart';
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

  /// The server says only once that a chat is answering, to whoever is connected
  /// by then.
  Future<void> connected() async {
    final done = Completer<void>();
    StreamSubscription<void>? health;
    void look(SocketService? socket) {
      if (socket != null && socket.isConnected && !done.isCompleted) {
        done.complete();
      }
    }

    final watch = runtime.container.listen(socketServiceProvider, (_, socket) {
      health?.cancel();
      health = socket?.healthStream.listen((_) => look(socket));
      look(socket);
    }, fireImmediately: true);
    await done.future;
    watch.close();
    await health?.cancel();
  }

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
    await connected();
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
  Future<void> until(bool Function() ok) =>
      clock.during(untilPublished(events, ok));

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

  for (final stopped in [false, true]) {
    test('the news of an answer asked elsewhere offers Stop while the chat is read'
        '${stopped ? ', and Stop then stops it' : ', and its words come as '
              'an answer being written'}', () async {
      final chats = ChatsService(
        runtime.container,
        events: events,
        temporary: turns.temporary,
      )..turns = turns;
      addTearDown(chats.dispose);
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

      // Its first read is out, and each later one waits for its own word.
      final first = Completer<void>();
      final second = Completer<void>();
      owui.chats
        ..chatReadAsked = Completer<void>()
        ..holdChatReads = first;
      final ends = askedElsewhere();
      ({bool answering, bool stop}) told() {
        final last = heard(ConduitEvents.queueChanged).last.payload;
        return (
          answering: last['answering'] == true,
          stop: last['stop'] == true,
        );
      }

      await until(() => heard(ConduitEvents.queueChanged).isNotEmpty);
      expect(told(), (answering: true, stop: true));
      final asked = await clock.during(turns.queueRead(chatId));
      expect((asked.answering, asked.stop), (true, true));
      // The windows are told before it is asked for: it is the one held here.
      await clock.during(owui.chats.chatReadAsked.future);
      expect(heard(ConduitEvents.turnStarted), isEmpty);

      if (stopped) {
        final stop = turns.stop(chatId);
        // Not once the chat has been read.
        while (owui.chats.stopped.isEmpty) {
          await pumpEventQueue();
        }
        owui.chats.holdChatReads = null;
        first.complete();
        await clock.during(stop);
        expect(owui.chats.stopped, isNotEmpty);
        expect(turns.isRunning(chatId), isFalse);
        expect(told().answering, isFalse);
        ends.complete();
        return;
      }

      // The chat is here with the answer's first words; what follows it still reads.
      owui.chats.holdChatReads = second;
      first.complete();
      ChatDetail? chat;
      while (chat?.messages.last.id != answerId()) {
        await clock.during(pumpEventQueue());
        chat = await clock.during(chats.get(chatId));
      }
      expect(heard(ConduitEvents.turnStarted), isEmpty);
      expect(chat!.messages.last.content, 'Eggs,');
      expect(chat.messages.last.streaming, isTrue);
      expect(told(), (answering: true, stop: true));

      // The server says so again of the same answer, as Open WebUI does.
      owui.chats.chatActive(chatId, active: true);
      await pumpEventQueue();
      second.complete();
      await started();
      // Its end is heard at once, and the chat is read late once more.
      final last = Completer<void>();
      owui.chats.holdChatReads = last;
      final listed = heard(ConduitEvents.chatsChanged).length;
      ends.complete();
      await pumpEventQueue();
      owui.chats
        ..say(chatId, answerId(), {'content': 'Eggs, flour.', 'done': true})
        ..chatActive(chatId, active: false);
      await until(() => heard(ConduitEvents.turnCompleted).isNotEmpty);
      await until(() => !told().answering);
      final before = heard(ConduitEvents.queueChanged).length;
      // The list tells of the end; what it tells in a short while it tells once.
      await until(() => heard(ConduitEvents.chatsChanged).length > listed);
      await clock.during(pumpEventQueue(times: 200));
      owui.chats.holdChatReads = null;
      last.complete();
      await clock.during(syncAtRest(runtime));
      expect(
        heard(ConduitEvents.queueChanged)
            .skip(before)
            .where((e) => e.payload['answering'] == true),
        isEmpty,
        reason: 'it is over',
      );
      final over = await clock.during(chats.get(chatId));
      expect(over!.messages.last.streaming, isFalse);
    });
  }

  test("a window's read that is out as an answer asked elsewhere ends has it to "
      'its end', () async {
    final chats = ChatsService(
      runtime.container,
      events: events,
      temporary: turns.temporary,
    )..turns = turns;
    addTearDown(chats.dispose);
    owui.chats.seed(chatId, userId: 'user-ada');
    show();
    final ends = askedElsewhere();
    await until(() => heard(ConduitEvents.turnStarted).isNotEmpty);

    final held = owui.chats.holdChatReads = Completer<void>();
    owui.chats.chatReadAsked = Completer<void>();
    runtime.container.invalidate(loadConversationProvider(chatId));
    final read = chats.get(chatId);
    await clock.during(owui.chats.chatReadAsked.future);
    // The server still makes a title under the answer's task, and is slow to say so.
    final tasks = owui.chats.holdTaskLists = Completer<void>();
    ends.complete();
    await pumpEventQueue();
    owui.chats.say(chatId, answerId(), {'content': 'Eggs, flour.', 'done': true});
    await until(() => heard(ConduitEvents.turnCompleted).isNotEmpty);
    final answer = (await clock.during(read))!.messages.last;
    expect((answer.content, answer.streaming), ('Eggs, flour.', false));
    for (final it in [held, tasks]) {
      it.complete();
    }
  });

  // The copy names who asked. A Conduit that asks stores its answer as running.
  for (final (copy, mark) in <(String, Map<String, Object>?)>[
    ('no copy is stored', null),
    ('the stored copy has the answer', const {}),
    ('the stored copy has the answer of a Conduit', const {'isStreaming': true}),
  ]) {
    for (final late in [false, if (mark != null) true]) {
      for (final (who, by) in [
        ('another person', 'user-bo'),
        ('this account', 'user-ada'),
      ]) {
        test('while the chat is read, Stop and the queue are offered only for an '
            'answer of its own: $who asked, $copy${late ? ', and the window comes '
                      'after that' : ''}', () async {
          final own = by == 'user-ada';
          owui.chats.seed(chatId, userId: 'user-ada');
          late final Completer<void> ends;
          if (mark != null) {
            ends = owui.chats.runElsewhere(chatId);
            stored().addAll({'user_id': by, ...mark});
            await clock.during(
              runtime.container
                  .read(syncEngineProvider.notifier)
                  .pullChatNow(chatId),
            );
          }
          if (!late) show();
          final read = Completer<void>();
          owui.chats
            ..chatReadAsked = Completer<void>()
            ..holdChatReads = read;
          if (mark == null) ends = owui.chats.runElsewhere(chatId);
          owui.chats.chatActive(chatId, active: true, by: by);
          // A sync can read the chat before the news is here: that is waited for.
          await answering();
          if (late) show();
          await clock.during(owui.chats.chatReadAsked.future);
          await pumpEventQueue();
          if (!late) {
            expect(
              heard(ConduitEvents.queueChanged)
                  .any((e) => e.payload['stop'] == true),
              own,
            );
          }
          expect(turns.hasScope(chatId), isFalse);
          final asked = await clock.during(turns.queueRead(chatId));
          expect((asked.stop, asked.offer), (own, own));
          owui.chats.holdChatReads = null;
          read.complete();
          await end(ends);
          await clock.during(syncAtRest(runtime));
        });
      }
    }
  }

  test('a message queued while a stored chat is read is once in its queue for '
      'who asks for that', () async {
    owui.chats.seed(chatId, userId: 'user-ada');
    await clock.during(
      runtime.container.read(syncEngineProvider.notifier).pullChatNow(chatId),
    );
    show();
    final read = Completer<void>();
    owui.chats
      ..chatReadAsked = Completer<void>()
      ..holdChatReads = read;
    final ends = askedElsewhere();
    // As above: a sync can read the chat before the news is here.
    await answering();
    await clock.during(owui.chats.chatReadAsked.future);
    owui.chats.holdChatReads = null;
    final queued = turns.queueAddStored(
      const QueueAdd(chatId: chatId, text: 'And the cellar?'),
    );
    expect(turns.hasScope(chatId), isFalse);
    final asked = await clock.during(turns.queueRead(chatId));
    expect([for (final draft in asked.drafts) draft.text], ['And the cellar?']);
    expect((asked.answering, asked.stop, asked.offer), (true, true, true));
    read.complete();
    await clock.during(queued);
    await end(ends);
    await until(() => owui.chats.completions.isNotEmpty);
    await clock.during(syncAtRest(runtime));
  });

  for (final runs in [true, false]) {
    test('a message written while the chat is read waits for that, and then '
        '${runs ? 'for the answer' : 'for nothing, as only a title is made'}', () async {
      SendTurn message(String text) =>
          SendTurn(chatId: chatId, model: 'kettle-model', text: text);
      owui.chats.seed(chatId, userId: 'user-ada');
      show();
      final read = Completer<void>();
      owui.chats
        ..chatReadAsked = Completer<void>()
        ..holdChatReads = read;
      final ends = owui.chats.runElsewhere(chatId);
      if (!runs) stored()['done'] = true;
      owui.chats.chatActive(chatId, active: true);
      // As above: a sync can read the chat before the news is here.
      await answering();
      await clock.during(owui.chats.chatReadAsked.future);
      owui.chats.holdChatReads = null;

      var settled = 0;
      final sent = turns.send(message('And the pantry?'))
        ..whenComplete(() => settled++).ignore();
      final queued = turns.queueAddStored(
        const QueueAdd(chatId: chatId, text: 'And the cellar?'),
      )..whenComplete(() => settled++).ignore();
      await clock.during(pumpEventQueue(times: 50));
      expect(settled, 0);
      expect(owui.chats.completions, isEmpty);
      // It is in the queue for whoever wrote it.
      List<Object?> waiting() => [
        for (final draft in heard(ConduitEvents.queueChanged).last.payload['drafts'] as List)
          (draft as Map)['text'],
      ];
      expect(waiting(), ['And the cellar?']);

      final refusedAsBusy = throwsA(
        isA<RpcError>().having((e) => e.code, 'code', ConduitErrorCodes.conflict),
      );
      read.complete();
      if (runs) {
        await expectLater(clock.during(sent), refusedAsBusy);
        final queue = await clock.during(queued);
        expect(queue.drafts.single.text, 'And the cellar?');
        expect(queue.drafts.single.frozen, isFalse);
        expect(waiting(), ['And the cellar?']);
        expect(owui.chats.completions, isEmpty);
        await end(ends);
        await until(() => owui.chats.completions.isNotEmpty);
        await clock.during(syncAtRest(runtime));
        expect(owui.chats.completions, hasLength(1));
      } else {
        // One that is sent goes out. There is no queue to go into: who wrote the
        // other has the words again.
        await expectLater(clock.during(queued), throwsA(isA<RpcError>()));
        expect(waiting(), isEmpty);
        await end(ends);
        await clock.during(sent);
        expect(owui.chats.completions, hasLength(1));
        await until(() => heard(ConduitEvents.turnCompleted).isNotEmpty);
      }
    });
  }

  for (final (what, second, read) in [
    ('a list of tasks', false, false),
    ('a list of tasks, at a second question,', true, false),
    ('a copy of the chat', false, true),
  ]) {
    test('$what made before the end of an answer asked elsewhere, and heard after it, '
        'does not have it written again', () async {
      final chats = ChatsService(
        runtime.container,
        events: events,
        temporary: turns.temporary,
      )..turns = turns;
      addTearDown(chats.dispose);
      owui.chats.seed(chatId, userId: 'user-ada');
      show();
      if (second) {
        final ends = askedElsewhere();
        await started();
        await end(ends);
        await until(() => heard(ConduitEvents.turnCompleted).isNotEmpty);
        await clock.during(syncAtRest(runtime));
        window.clear();
      }
      final list = owui.chats.lateTaskList = (
        asked: Completer<void>(),
        answer: Completer<void>(),
      );
      final ends = askedElsewhere();
      final answer = answerId();
      await clock.during(list.asked.future);
      // What the page reads once it knows that one runs.
      final copy = Completer<void>();
      if (read) {
        owui.chats
          ..chatReadAsked = Completer<void>()
          ..holdChatReads = copy;
        list.answer.complete();
        await clock.during(owui.chats.chatReadAsked.future);
        owui.chats.holdChatReads = null;
      }
      await end(ends);
      owui.chats.say(chatId, answer, {'content': 'Eggs, flour.', 'done': true});
      Future<ChatMessageDto> shown() async =>
          (await clock.during(chats.get(chatId)))!.messages.last;
      while ((await shown()).content != 'Eggs, flour.') {
        await clock.during(pumpEventQueue());
      }
      await clock.during(syncAtRest(runtime));
      window.clear();

      (read ? copy : list.answer).complete();
      await clock.during(pumpEventQueue(times: 400));
      await clock.during(syncAtRest(runtime));
      expect(heard(ConduitEvents.turnStarted), isEmpty);
      expect(
        heard(ConduitEvents.queueChanged)
            .where((e) => e.payload['answering'] == true),
        isEmpty,
      );
      expect(turns.isRunning(chatId), isFalse);
      final last = await shown();
      expect((last.id, last.content, last.streaming), (answer, 'Eggs, flour.', false));
    });
  }

  test('a copy of the chat made before the end of an answer asked elsewhere, and heard '
      'before a newer one, does not have it written on', () async {
    owui.chats.seed(chatId, userId: 'user-ada');
    show();
    final list = owui.chats.lateTaskList = (
      asked: Completer<void>(),
      answer: Completer<void>(),
    );
    final ends = askedElsewhere();
    final answer = answerId();
    await clock.during(list.asked.future);
    final copy = owui.chats.lateChatRead = (
      asked: Completer<void>(),
      answer: Completer<void>(),
    );
    list.answer.complete();
    await clock.during(copy.asked.future);
    // The server is as slow with the chat as it is once the answer is over.
    final newer = owui.chats.holdChatReads = Completer<void>();
    await end(ends);
    owui.chats.say(chatId, answer, {'content': 'Eggs, flour.', 'done': true});
    await clock.during(pumpEventQueue(times: 400));
    window.clear();

    copy.answer.complete();
    await clock.during(pumpEventQueue(times: 400));
    expect(heard(ConduitEvents.turnStarted), isEmpty);
    expect(
      heard(ConduitEvents.queueChanged)
          .where((e) => e.payload['answering'] == true),
      isEmpty,
    );
    expect(turns.isRunning(chatId), isFalse);
    expect(runtime.container.read(answeringChatIdsProvider), isEmpty);

    owui.chats.holdChatReads = null;
    newer.complete();
    await clock.during(syncAtRest(runtime));
    expect(turns.isRunning(chatId), isFalse);
    expect(runtime.container.read(answeringChatIdsProvider), isEmpty);
  });

  test('a chat whose server only makes a title is told as answering no longer '
      'than it is read', () async {
    owui.chats.seed(chatId, userId: 'user-ada');
    show();
    owui.chats.chatActive(chatId, active: true);
    await until(
      () => heard(ConduitEvents.queueChanged)
          .any((e) => e.payload['answering'] == false),
    );
    expect(
      [
        for (final e in heard(ConduitEvents.queueChanged))
          e.payload['answering'],
      ],
      [true, false],
    );
    expect(heard(ConduitEvents.turnStarted), isEmpty);
  });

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
    final answer = answerId();
    final stored = runtime.container
        .read(appDatabaseProvider)!
        .messagesDao
        .watchForChat(chatId)
        .firstWhere(
          (rows) =>
              rows.any((row) => row.id == answer && row.content == 'Eggs.'),
        );
    owui.chats.say(chatId, answer, {'content': 'Eggs.', 'done': true});
    await clock.during(stored);
    expect(reads[chatId], 1);
  });

  test('an answer asked for here is read as it ends, in a chat no window '
      'shows', () async {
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
    // By its stream and by the turn. Ended before its stream was attached, by the
    // rule for a left chat too.
    expect(reads[chatId], anyOf(2, 3));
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
