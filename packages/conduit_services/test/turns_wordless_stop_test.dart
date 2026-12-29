@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:conduit_core/database/database_provider.dart'
    show appDatabaseProvider, openWebUiCertifiedDatabaseServerProvider;
import 'package:conduit_core/models/model.dart' as core;
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:conduit_services/src/queued_completions_service.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_owui_auth_server.dart';
import 'support/step_clock.dart';
import 'support/window.dart';

/// An answer stopped before its first word has none for the server's copy to
/// show: the chat's next message does not wait to see any there.
void main() {
  late CoreRuntime runtime;
  late FakeOwuiAuthServer owui;
  late EventBus events;
  late TurnsService turns;
  late QueuedCompletionsService queued;
  late StepClock clock;

  /// Run in the moment a server is given to save a stopped answer.
  void Function()? meanwhile;

  /// While set, what is stored here goes to the server only once it completes.
  Completer<void>? savesHeld;
  late Future<void> Function() savesInTurn;

  setUp(() async {
    // Waited for only by what looks for an answer the stored copy lacks.
    final delays = TurnsService.syncRetryDelays;
    TurnsService.syncRetryDelays = const <Duration>[Duration(hours: 1)];
    addTearDown(() => TurnsService.syncRetryDelays = delays);
    final temporary = Directory.systemTemp.createTempSync(
      'turns-wordless-stop',
    );
    addTearDown(() => temporary.deleteSync(recursive: true));
    savesInTurn = drainsInTurn(() => runtime);
    runtime = await startTestCore(
      temporary,
      outboxDrainGate: () async {
        await savesHeld?.future;
        await savesInTurn();
      },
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
          // One answer of a comparison is an admin's to stop.
          ..role = 'admin'
          ..models = const ['kettle-model'];
    addTearDown(owui.close);
    // No sync cycle reads or saves a chat beside the test, not even the one
    // the sign-in below starts.
    owui.chats.holdChatLists = Completer<void>();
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
      pause: (duration) {
        final run = meanwhile;
        if (duration != const Duration(seconds: 1) || run == null) {
          return clock.pause(duration);
        }
        meanwhile = null;
        run();
        return Future<void>.value();
      },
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

  /// Asks 'Answer slow' in [chatId], and returns once the server runs it
  /// with no word written, or with one still on its way here ([unheard]).
  Future<SendTurnAccepted> askSlow(
    String chatId, {
    bool unheard = false,
  }) async {
    final chats = owui.chats
      ..seed(chatId, userId: 'user-ada')
      ..taskStarted = Completer<void>()
      ..firstWordUnheard = unheard;
    if (unheard) {
      chats.holdStream = Completer<void>();
    } else {
      chats.holdFirstWord = Completer<void>();
    }
    final sent = await clock.during(
      turns.send(
        SendTurn(chatId: chatId, model: 'kettle-model', text: 'Answer slow'),
      ),
    );
    await clock.during(chats.taskStarted.future);
    await until(() => turns.queueGet(chatId).offer);
    return sent;
  }

  List<Object?> asked() => <Object?>[
    for (final completion in owui.chats.completions)
      (completion['user_message'] as Map?)?['content'],
  ];

  /// What each turn's end says of its answer: whether it was stopped empty.
  List<Object?> endedEmpty() {
    final empty = <Object?>[];
    addTearDown(
      events.tap((event, _, payload) {
        if (event != ConduitEvents.turnFinished) return;
        empty.add(payload['stoppedEmpty']);
      }),
    );
    return empty;
  }

  for (final (what, unheard) in [('is written', false), ('is here', true)]) {
    test(
      'Stop & Send before the first word $what sends the message at once',
      () async {
        const chatId = 'chat-kitchen';
        await askSlow(chatId, unheard: unheard);
        final queue = turns.queueAdd(
          QueueAdd(chatId: chatId, text: 'And the north side?'),
        );
        final now = await clock.during(
          turns.queueSendNow(
            QueueDraftRef(chatId: chatId, draftId: queue.drafts.single.id),
          ),
        );
        expect(now.outcome, 'admitted');
        await until(() => !turns.isRunning(chatId) && asked().length == 2);
        expect(asked(), <String>['Answer slow', 'And the north side?']);
      },
    );
  }

  test('a stop of a task the server lost in a restart finishes no answer, as '
      'on Open WebUI', () async {
    const chatId = 'chat-scullery';
    await askSlow(chatId, unheard: true);
    owui.chats
      ..stopServer()
      ..startServer();
    final client = HttpClient();
    addTearDown(client.close);
    final request = await client.postUrl(
      Uri.parse('${owui.url}/api/tasks/stop/task-1'),
    );
    request.headers.set(
      'authorization',
      'Bearer ${owui.sessionFor('ada@example.com')}',
    );
    final response = await request.close();
    await response.drain<void>();
    expect(response.statusCode, HttpStatus.ok);
    final history =
        (owui.chats.stored[chatId]!['chat'] as Map)['history'] as Map;
    expect(
      (history['messages'] as Map).values,
      contains(containsPair('done', false)),
    );
  });

  test('Stop & Send before the request has gone out sends the message at '
      'once', () async {
    const chatId = 'chat-cellar';
    final chats = owui.chats..seed(chatId, userId: 'user-ada');
    final saves = chats.holdChatSaves = Completer<void>();
    final sending = turns.send(
      const SendTurn(
        chatId: chatId,
        model: 'kettle-model',
        text: 'Answer slow',
      ),
    );
    await until(() => turns.queueGet(chatId).offer);
    expect(chats.completions, isEmpty);
    final queue = turns.queueAdd(
      QueueAdd(chatId: chatId, text: 'And the north side?'),
    );
    final now = clock.during(
      turns.queueSendNow(
        QueueDraftRef(chatId: chatId, draftId: queue.drafts.single.id),
      ),
    );
    // Stopped once it no longer shows as answering, whatever was read first.
    await until(() => !turns.queueGet(chatId).answering);
    chats.holdChatSaves = null;
    saves.complete();
    await clock.during(sending);
    expect((await now).outcome, 'admitted');
    await until(() => !turns.isRunning(chatId) && asked().isNotEmpty);
    expect(asked(), <String>['And the north side?']);
  });

  test('a send stopped before anything of it went out counts as taken, and '
      'ends with its question alone', () async {
    const chatId = 'chat-porch';
    final chats = owui.chats..seed(chatId, userId: 'user-ada');
    final held = savesHeld = Completer<void>();
    final finished = <(Object?, Object?, Object?)>[];
    addTearDown(
      events.tap((event, _, payload) {
        if (event != ConduitEvents.turnFinished) return;
        finished.add((
          payload['messageId'],
          payload['ok'],
          payload['stoppedEmpty'],
        ));
      }),
    );
    final sending = clock.during(
      turns.send(
        const SendTurn(
          chatId: chatId,
          model: 'kettle-model',
          text: 'Answer slow',
        ),
      ),
    );
    final database = runtime.container.read(appDatabaseProvider)!;
    Future<void> requested(bool there) => clock.during(
      database
          .select(database.outboxOps)
          .watch()
          .firstWhere(
            (ops) => ops.any((op) => op.kind == 'requestCompletion') == there,
          ),
    );
    await requested(true);
    final stopping = clock.during(turns.stop(chatId));
    await requested(false);
    savesHeld = null;
    held.complete();
    final sent = await sending;
    await stopping;

    // Neither a notice nor a Shortcut takes it for an answer.
    expect(finished, [(sent.assistantMessageId, true, true)]);
    expect(chats.completions, isEmpty);
    final rows = await database.messagesDao.getForChat(chatId);
    expect(rows.map((row) => row.id), [sent.userMessageId]);
  });

  test('a message sent after a Stop before the request has gone out goes at '
      'once', () async {
    const chatId = 'chat-attic';
    final chats = owui.chats..seed(chatId, userId: 'user-ada');
    final saves = chats.holdChatSaves = Completer<void>();
    final sending = turns.send(
      const SendTurn(
        chatId: chatId,
        model: 'kettle-model',
        text: 'Answer slow',
      ),
    );
    await until(() => turns.queueGet(chatId).offer);
    expect(chats.completions, isEmpty);
    final stopping = clock.during(turns.stop(chatId));
    await until(() => !turns.queueGet(chatId).answering);
    chats.holdChatSaves = null;
    saves.complete();
    await clock.during(sending);
    await stopping;
    await clock.during(
      turns.send(
        const SendTurn(
          chatId: chatId,
          model: 'kettle-model',
          text: 'And the south side?',
        ),
      ),
    );
    await until(() => !turns.isRunning(chatId) && asked().isNotEmpty);
    expect(asked(), <String>['And the south side?']);
  });

  test(
    'a message sent after a Stop before the first word goes at once',
    () async {
      const chatId = 'chat-pantry';
      final empty = endedEmpty();
      await askSlow(chatId);
      await clock.during(turns.stop(chatId));
      await clock.during(
        turns.send(
          const SendTurn(
            chatId: chatId,
            model: 'kettle-model',
            text: 'And the south side?',
          ),
        ),
      );
      await until(() => !turns.isRunning(chatId));
      expect(empty, <bool>[true, false]);
      expect(asked(), <String>['Answer slow', 'And the south side?']);
    },
  );

  for (final (:saved, :late, :once) in [
    (saved: 'saved with', late: false, once: false),
    (saved: 'readable only once, saved with', late: false, once: true),
    (saved: 'also when saved after', late: true, once: false),
  ]) {
    test('words of a stopped answer that only the server had are read before '
        'the next message, $saved its answer to the stop', () async {
      const chatId = 'chat-larder';
      await askSlow(chatId);
      final chats = owui.chats..textOfStopped = (text: 'The', late: late);
      if (late) meanwhile = () {};
      if (once) {
        chats
          ..chatReadsToPass = 1
          ..dropHeldChats = true
          ..holdChatReads = (Completer<void>()..complete());
      }
      final asking = chats.admissionAsked = Completer<void>();
      final admitted = chats.holdAdmission = Completer<void>();
      final answered = chats.holdStop = Completer<void>();
      final stopping = clock.during(turns.stop(chatId));
      await until(() => !turns.queueGet(chatId).answering);
      final sending = clock.during(
        turns.send(
          const SendTurn(
            chatId: chatId,
            model: 'kettle-model',
            text: 'And the south side?',
          ),
        ),
      );
      answered.complete();
      await stopping;
      await clock.during(asking.future);
      // As the next message is asked: here, and in the chat on the server
      // that it is answered from.
      final question = chats.completions.last['user_message'] as Map;
      final db = runtime.container.read(appDatabaseProvider)!;
      final here = (await db.messagesDao.getForChat(chatId))
          .singleWhere((message) => message.id == question['parentId']);
      final there =
          ((chats.stored[chatId]!['chat'] as Map)['history'] as Map)['messages']
              as Map;
      expect(
        (here.content, (there[question['parentId']] as Map)['content']),
        ('The', 'The'),
      );
      admitted.complete();
      await sending;
      await until(() => !turns.isRunning(chatId) && asked().length == 2);
    });
  }

  /// Asks two models in [chatId], and returns once a word of the second's
  /// answer is here, unless it is to be [wordless], and none of the first's.
  Future<SendTurnAccepted> compare(
    String chatId, {
    bool wordless = false,
  }) async {
    final chats = owui.chats
      ..seed(chatId, userId: 'user-ada')
      ..comparesByHand = true
      ..taskStarted = Completer<void>();
    final sent = await clock.during(
      turns.send(
        SendTurn(
          chatId: chatId,
          model: 'kettle-model',
          compareModels: const <String>['kettle-model', 'kettle-model'],
          text: 'Which cup?',
        ),
      ),
    );
    await clock.during(chats.taskStarted.future);
    if (wordless) return sent;
    final heard = Completer<void>();
    events.attach('probe', (e) {
      if (e.event == ConduitEvents.turnDelta &&
          e.payload['messageId'] == chats.compared[1] &&
          e.payload['text'] == 'The' &&
          !heard.isCompleted) {
        heard.complete();
      }
    });
    subscribeWindow(events, turns, 'probe', <String>[chatId]);
    chats.say(chatId, chats.compared[1], {'content': 'The'});
    await clock.during(heard.future);
    return sent;
  }

  /// Stops the first answer alone: there is nothing to stop until its task
  /// is known here, which the request's own answer tells.
  Future<void> stopFirst(String chatId) async {
    final first = owui.chats.compared[0];
    for (var tries = 0; tries < 100; tries++) {
      if (await clock.during(turns.stopAnswer(chatId, first))) return;
      await clock.during(pumpEventQueue());
    }
    fail('The first answer never had a task to stop.');
  }

  /// Stores the first answer in [chatId] as finished with [text], as Open
  /// WebUI does with a stopped one.
  void finishFirst(String chatId, String text) {
    final row = owui.chats.stored[chatId]!
      ..update('updated_at', (at) => (at as int) + 1);
    final history = (row['chat'] as Map)['history'] as Map;
    ((history['messages'] as Map)[owui.chats.compared[0]] as Map).addAll(
      <String, Object>{'content': text, 'done': true},
    );
  }

  test('an answer stopped on another device before its first word is told as '
      'none', () async {
    const chatId = 'chat-loft';
    final empty = endedEmpty();
    final sent = await askSlow(chatId);
    owui.chats.cancel(chatId, sent.assistantMessageId, const []);
    await until(() => !turns.isRunning(chatId));
    expect(empty, <bool>[true]);
  });

  for (final elsewhere in [false, true]) {
    for (final wordless in [false, true]) {
      test('a comparison stopped${elsewhere ? ' on another device' : ''} '
          '${wordless ? 'before any answer has a word' : 'with one word'} '
          '${wordless ? 'has none' : 'has an answer'}', () async {
        const chatId = 'chat-stairs';
        final empty = endedEmpty();
        await compare(chatId, wordless: wordless);
        if (elsewhere) {
          final [first, second] = owui.chats.compared;
          owui.chats
            ..cancel(chatId, first, const [])
            ..cancel(chatId, second, [
              if (!wordless)
                {
                  'type': 'message',
                  'content': [
                    {'type': 'output_text', 'text': 'The'},
                  ],
                },
            ]);
        } else {
          await clock.during(turns.stop(chatId));
        }
        await until(() => !turns.isRunning(chatId));
        expect(empty, <bool>[wordless]);
      });
    }
  }

  /// Ends the second answer, and sends the chat's next message.
  Future<void> endAndAskOn(String chatId) async {
    final chats = owui.chats..comparesByHand = false;
    chats.say(chatId, chats.compared[1], {
      'done': true,
      'content': 'The blue cup.',
    });
    await until(() => !turns.isRunning(chatId));
    await clock.during(
      turns.send(
        SendTurn(chatId: chatId, model: 'kettle-model', text: 'And a saucer?'),
      ),
    );
    await until(() => !turns.isRunning(chatId));
    expect(asked(), <String>['Which cup?', 'And a saucer?']);
  }

  for (final elsewhere in [false, true]) {
    test('a first answer stopped before its first word'
        '${elsewhere ? ' on another device' : ''} does not hold up the '
        'message after its comparison', () async {
      const chatId = 'chat-dresser';
      await compare(chatId);
      final first = owui.chats.compared[0];
      if (elsewhere) {
        finishFirst(chatId, '');
        owui.chats.cancel(chatId, first, const []);
      } else {
        await stopFirst(chatId);
        finishFirst(chatId, '');
      }
      await endAndAskOn(chatId);
    });
  }

  test(
    'words of a stopped first answer that the server saves late are read '
    'before the next message, though it is stored here as finished',
    () async {
      const chatId = 'chat-shelf';
      await compare(chatId);
      final chats = owui.chats;
      // No save of the chat meets the server's: one asks the stop again, which
      // finishes the answer there, and writes over what it did not yet read.
      final saves = savesHeld = Completer<void>();
      void release() {
        savesHeld = null;
        if (!saves.isCompleted) saves.complete();
      }

      addTearDown(release);
      await clock.during(savesInTurn());
      await stopFirst(chatId);
      final db = runtime.container.read(appDatabaseProvider)!;
      await clock.during(
        db
            .select(db.outboxOps)
            .watch()
            .firstWhere((ops) => ops.any((op) => op.kind == 'updateChat')),
      );
      meanwhile = () {
        finishFirst(chatId, 'The');
        release();
      };
      await endAndAskOn(chatId);
      expect(meanwhile, isNull);
      // There and here: the saves since need not name it.
      final first = chats.compared[0];
      final chat = chats.stored[chatId]!['chat'] as Map;
      final messages = (chat['history'] as Map)['messages'] as Map;
      expect((messages[first] as Map)['content'], 'The');
      expect((await db.messagesDao.getMessage(chatId, first))!.content, 'The');
    },
  );
}
