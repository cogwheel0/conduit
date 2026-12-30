@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:conduit_core/database/app_database.dart' show AppDatabase;
import 'package:conduit_core/database/database_provider.dart'
    show appDatabaseProvider, openWebUiCertifiedDatabaseServerProvider;
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show
        chatMessagesProvider,
        durableSend,
        isChatStreamingProvider,
        openWebUiChatSettingsAccessProvider;
import 'package:conduit_core/features/chat/providers/queued_completion_provider.dart'
    show queuedCompletionMutationAdmissionProvider;
import 'package:conduit_core/features/chat/providers/reasoning_effort_provider.dart';
import 'package:conduit_core/features/direct_connections/direct_connections.dart'
    show DirectModelId;
import 'package:conduit_core/models/chat_comparison.dart'
    show kMessageModelIdxMetadataKey;
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/openwebui_chat_settings.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/sync/clock.dart' show syncClockProvider;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:conduit_services/src/queued_completions_service.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_openai.dart';
import 'support/fake_owui_auth_server.dart';
import 'support/online.dart';
import 'support/step_clock.dart';
import 'support/window.dart';

/// Whether the account may change a chat's parameters, as the test sets it.
final class _Access extends Notifier<OpenWebUiChatSettingsAccess> {
  @override
  OpenWebUiChatSettingsAccess build() => OpenWebUiChatSettingsAccess.all;

  void set(OpenWebUiChatSettingsAccess value) => state = value;
}

final _access = NotifierProvider<_Access, OpenWebUiChatSettingsAccess>(
  _Access.new,
);

/// Retry Without Reasoning Effort on an answer waiting in the outbox, as the
/// phone's answer takes it: the picker's effort and the chat's saved one go
/// back to Automatic first, best effort, and the reply says whether they did.
void main() {
  late CoreRuntime runtime;
  late FakeOwuiAuthServer owui;
  late EventBus events;
  late TurnsService turns;
  late QueuedCompletionsService queued;
  late StepClock clock;
  // The window's completed turns, as `queuedAnswer` subscribes it.
  final completed = <String>[];
  // Runs inside a queue change's transaction, right before it writes.
  Future<void> Function()? beforeQueueWrite;

  const chatId = 'chat-heron';

  setUp(() async {
    beforeQueueWrite = null;
    completed.clear();
    final temporary = Directory.systemTemp.createTempSync('retry-queued');
    addTearDown(() => temporary.deleteSync(recursive: true));
    runtime = await startTestCore(
      temporary,
      overrides: [
        syncClockProvider.overrideWithValue(OutboxClock()),
        onlineIsTheTests,
        openWebUiChatSettingsAccessProvider.overrideWith(
          (ref) async => ref.watch(_access),
        ),
        queuedCompletionMutationAdmissionProvider.overrideWithValue(
          () async => beforeQueueWrite?.call(),
        ),
      ],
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
          // Its id says it takes a reasoning effort, so it is sent the
          // chat's saved one.
          ..models = const ['gpt-5'];
    addTearDown(owui.close);
    events = EventBus();
    final accounts = AccountsService(runtime.container, events: events);
    addTearDown(accounts.dispose);
    final auth = AuthService(runtime.container);
    addTearDown(auth.dispose);
    final added = await accounts.add(
      AddAccount(
        server: ServerDraft(name: 'Marsh', url: owui.url),
        force: true,
      ),
    );
    final accountId = added.accounts.activeAccountId!;
    await auth.loginWithPassword(
      const PasswordLogin(username: 'ada@example.com', password: 'pw-ada'),
    );
    await runtime.container.read(activeServerProvider.future);
    // As in turns_queue_test: a chat already on the server opens as the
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

  /// Sends into the chat while its server is away, with the picker and the
  /// chat opted in to a high effort: the answer that waits in the outbox.
  /// Not [tried], nothing of it was: the device was offline before.
  Future<String> queuedAnswer({bool tried = true}) async {
    final chats = owui.chats..seed(chatId, userId: 'user-ada');
    events.attach('probe', (envelope) {
      if (envelope.event == ConduitEvents.turnCompleted) {
        completed.add(TurnCompleted.fromJson(envelope.payload).messageId);
      }
    });
    await clock.during(
      turns.send(
        const SendTurn(chatId: chatId, model: 'gpt-5', text: 'Herons?'),
      ),
    );
    subscribeWindow(events, turns, 'probe', <String>[chatId]);
    await until(() => completed.isNotEmpty);

    final model = (await runtime.container.read(
      modelsProvider.future,
    )).singleWhere((model) => model.id == 'gpt-5');
    await setReasoningEffortForModel(runtime.container.read, model, 'high');
    final db = runtime.container.read(appDatabaseProvider)!;
    await db.chatsDao.patchChatParamsWithOutbox(
      chatId,
      set: const <String, dynamic>{'reasoning_effort': 'high'},
      updatedAt: 2,
    );

    chats.stopServer();
    if (!tried) await runtime.container.setOnline(false);
    final sent = await clock.during(
      turns.send(
        const SendTurn(chatId: chatId, model: 'gpt-5', text: 'And egrets?'),
      ),
    );
    if (tried) {
      await clock.during(
        db.outboxDao
            .watchChatQueuesWithCompletions(chatId: chatId)
            .firstWhere((ops) => ops.any((op) => op.attempts > 0)),
      );
    }
    await runtime.container.setOnline(false);
    await until(() => queued.isQueued(chatId, sent.assistantMessageId));
    return sent.assistantMessageId;
  }

  String pickNow() => reasoningEffortForModel(
    runtime.container.read,
    runtime.container
        .read(modelsProvider)
        .value!
        .singleWhere((model) => model.id == 'gpt-5'),
  );

  Future<Object?> savedOnChat() async => (await runtime.container
      .read(appDatabaseProvider)!
      .chatsDao
      .getChatParams(chatId))?['reasoning_effort'];

  /// The effort the answer's own request will be sent again with.
  Future<Object?> frozenInRequest(AppDatabase db, String answerId) async {
    final ops = await db.outboxDao
        .watchChatQueuesWithCompletions(chatId: chatId)
        .first;
    final op = ops.singleWhere(
      (op) => (jsonDecode(op.payload) as Map)['assistantMessageId'] == answerId,
    );
    return ((jsonDecode(op.payload) as Map)['chatSettings']
        as Map)['params']['reasoning_effort'];
  }

  test('Retry Without Reasoning Effort clears the picker\'s effort and the '
      'chat\'s before it sends the answer again without one', () async {
    final answerId = await queuedAnswer();
    expect(pickNow(), 'high');
    expect(await savedOnChat(), 'high');

    final retried = await clock.during(
      turns.retryQueued(
        QueuedTurnRef(
          chatId: chatId,
          messageId: answerId,
          withoutReasoningEffort: true,
        ),
      ),
    );

    expect(pickNow(), kAutomaticReasoningEffort);
    expect(await savedOnChat(), isNull);
    final db = runtime.container.read(appDatabaseProvider)!;
    expect(await frozenInRequest(db, answerId), kAutomaticReasoningEffort);
    expect(retried, const RetryQueuedResult());
  });

  test('a chat effort that cannot be cleared is said, and the answer is still '
      'sent again without one', () async {
    final answerId = await queuedAnswer();
    runtime.container.read(_access.notifier).set(
      OpenWebUiChatSettingsAccess.denied,
    );

    final retried = await clock.during(
      turns.retryQueued(
        QueuedTurnRef(
          chatId: chatId,
          messageId: answerId,
          withoutReasoningEffort: true,
        ),
      ),
    );

    expect(pickNow(), kAutomaticReasoningEffort);
    expect(await savedOnChat(), 'high');
    final db = runtime.container.read(appDatabaseProvider)!;
    expect(await frozenInRequest(db, answerId), kAutomaticReasoningEffort);
    expect(retried, const RetryQueuedResult(effortCleared: false));
  });

  for (final (arrives, tried) in [(true, true), (false, true), (false, false)]) {
    test('Retry while the chat\'s change before the answer is being sent, '
        '${tried ? 'again' : 'for the first time'}, which '
        '${arrives ? 'arrives' : 'does not arrive'}: the answer goes out, '
        'once', () async {
      final answerId = await queuedAnswer(tried: tried);
      final chats = owui.chats
        ..dropHeldChats = !arrives
        ..chatSaveAsked = Completer<void>();
      final saving = chats.holdChatSaves = Completer<void>();
      chats.startServer();
      await runtime.container.setOnline(true);
      await clock.during(chats.chatSaveAsked.future);

      final retrying = turns.retryQueued(
        QueuedTurnRef(chatId: chatId, messageId: answerId),
      );
      await pumpEventQueue();
      chats.holdChatSaves = null;
      saving.complete();

      expect(await clock.during(retrying), const RetryQueuedResult());
      await until(() => completed.contains(answerId));
      expect(chats.completions.where((asked) => asked['id'] == answerId),
          hasLength(1));
    });
  }

  test('Retry on an answer taken back while the chat\'s change is being sent '
      'says that it waits no more, and nothing is asked', () async {
    final answerId = await queuedAnswer();
    final chats = owui.chats..chatSaveAsked = Completer<void>();
    final saving = chats.holdChatSaves = Completer<void>();
    chats.startServer();
    await runtime.container.setOnline(true);
    await clock.during(chats.chatSaveAsked.future);
    final retrying = expectLater(
      clock.during(
        turns.retryQueued(QueuedTurnRef(chatId: chatId, messageId: answerId)),
      ),
      throwsA(
        isA<RpcError>().having(
          (e) => e.code,
          'code',
          ConduitErrorCodes.notFound,
        ),
      ),
    );
    await pumpEventQueue();
    await runtime.container
        .read(appDatabaseProvider)!
        .chatsDao
        .cancelQueuedCompletion(chatId, assistantMessageId: answerId);
    chats.holdChatSaves = null;
    saving.complete();
    await retrying;
    expect(chats.completions.where((asked) => asked['id'] == answerId), isEmpty);
  });

  test('a plain Retry leaves both efforts as they are', () async {
    final answerId = await queuedAnswer();

    final retried = await clock.during(
      turns.retryQueued(QueuedTurnRef(chatId: chatId, messageId: answerId)),
    );

    expect(pickNow(), 'high');
    expect(await savedOnChat(), 'high');
    expect(retried, const RetryQueuedResult());
  });

  test('a message to a Direct model is refused while an answer waits for the '
      'server, and nothing is written', () async {
    await queuedAnswer();
    final provider = await FakeOpenAi.start();
    addTearDown(provider.close);
    final direct = DirectService(runtime.container);
    final saved = await direct.save(
      DirectConnectionEdit(
        name: 'Shed',
        kind: DirectKind.openai,
        baseUrl: provider.baseUrl,
        manualModelIds: const ['fake-model'],
      ),
    );
    final model = DirectModelId.encode(
      saved.connections.single.id,
      'fake-model',
    );
    final db = runtime.container.read(appDatabaseProvider)!;
    final before = await db.messagesDao.idsForChat(chatId);

    await expectLater(
      clock.during(
        turns.send(
          SendTurn(chatId: chatId, model: model, text: 'And storks?'),
        ),
      ),
      throwsA(
        isA<RpcError>().having((e) => e.args['reason'], 'reason', 'generating'),
      ),
    );

    expect(await db.messagesDao.idsForChat(chatId), before);
    // One that waits in the outbox itself goes behind the answer.
    await clock.during(
      turns.send(
        const SendTurn(chatId: chatId, model: 'gpt-5', text: 'And storks?'),
      ),
    );
    expect(await db.messagesDao.idsForChat(chatId), hasLength(before.length + 2));
  });

  // Tailscale back, the drain claims the answer after Cancel looked it up
  // and before it removes it: nothing is removed, and the answer, going out
  // now, is still followed as the queued turn it was.
  test(
    'a Cancel that loses the answer to the drain stops it, and it is not sent',
    () async {
      final answerId = await queuedAnswer();
      expect(queued.wasQueued(chatId, answerId), isTrue);
      final db = runtime.container.read(appDatabaseProvider)!;
      int? answerSeq;
      beforeQueueWrite = () async {
        beforeQueueWrite = null;
        // What the drain does: the chat's earlier ops go, then the answer's.
        while (true) {
          final claimed = await db.outboxDao.claimNextRunnable(
            nowEpochSeconds: 1 << 40,
            busyChatIds: const <String>{},
          );
          if (claimed == null || claimed.payload.contains(answerId)) {
            answerSeq = claimed?.seq;
            break;
          }
          await db.outboxDao.markDone(claimed.seq);
        }
      };

      final removed = await clock.during(
        turns.removeQueued(QueuedTurnRef(chatId: chatId, messageId: answerId)),
      );

      expect(removed, const OkResult(ok: true));

      // The attempt it lost to fails, and the server is back: every later one
      // reads the mark, and sends nothing.
      expect((await db.outboxDao.opBySeq(answerSeq!))!.payload, contains('"stopped":true'));
      await db.outboxDao.markOfflineDeferred(answerSeq!, nextAttemptAt: 0);
      final asked = owui.chats.completions.length;
      owui.chats.startServer();
      await runtime.container.setOnline(true);
      await db.outboxDao.watchOpBySeq(answerSeq!).firstWhere((op) => op == null);
      expect(owui.chats.completions, hasLength(asked));
      expect(completed, isNot(contains(answerId)));
    },
  );

  test('an answer that waited for its server goes out by itself: what a window '
      'reads and hears of it', () async {
    final chats = ChatsService(
      runtime.container,
      events: events,
      queued: queued,
    )..turns = turns;
    addTearDown(chats.dispose);
    final answerId = await queuedAnswer();
    Future<Map<String, dynamic>> answer() async {
      final read = await clock.during(chats.get(chatId));
      final message = read!.messages.singleWhere((m) => m.id == answerId);
      final json = jsonDecode(jsonEncode(message)) as Map<String, dynamic>;
      return {
        'content': json['content'],
        'streaming': json['streaming'],
        'queued': ?json['queued'],
      };
    }

    final waits = await answer();
    final heard = <Map<String, Object?>>[];
    addTearDown(
      events.tap((event, _, payload) {
        const turn = {
          ConduitEvents.turnStarted,
          ConduitEvents.turnCompleted,
          ConduitEvents.turnFinished,
        };
        if (turn.contains(event) && payload['messageId'] == answerId) {
          heard.add({'event': event, 'payload': jsonDecode(jsonEncode(payload))});
        }
      }),
    );
    owui.chats.startServer();
    await runtime.container.setOnline(true);
    await until(
      () => heard.any((e) => e['event'] == ConduitEvents.turnFinished),
    );
    await clock.during(turns.settled(chatId));

    final told = jsonEncode({
      'waits': waits,
      'heard': heard,
      'answered': await answer(),
    }).replaceAll(answerId, 'answer').replaceAll(chatId, 'chat-a');
    final shared =
        jsonDecode(
              File(
                '../conduit_core/test/fixtures/waited_answer.json',
              ).readAsStringSync(),
            )
            as Map<String, dynamic>;
    expect(jsonDecode(told), {...shared}..remove('about'));
  });

  test('a comparison that waited in the outbox is followed with every column '
      'once it goes out', () async {
    final chats = owui.chats..seed(chatId, userId: 'user-ada');
    // The account's model, as one picked or offered by default: without one
    // no comparison is taken.
    runtime.container
        .read(selectedModelProvider.notifier)
        .set(const Model(id: 'gpt-5', name: 'gpt-5'));
    final started = <TurnStarted>[];
    final ended = <String>[];
    final waiting = <String>[];
    events.attach('probe', (envelope) {
      switch (envelope.event) {
        case ConduitEvents.turnStarted:
          started.add(TurnStarted.fromJson(envelope.payload));
        case ConduitEvents.turnCompleted || ConduitEvents.turnFailed:
          ended.add(envelope.payload['messageId']! as String);
        case ConduitEvents.turnFinished when envelope.payload['queued'] == true:
          waiting.add(envelope.payload['messageId']! as String);
      }
    });
    await clock.during(
      turns.send(
        const SendTurn(chatId: chatId, model: 'gpt-5', text: 'Herons?'),
      ),
    );
    subscribeWindow(events, turns, 'probe', <String>[chatId]);
    await until(() => ended.isNotEmpty);

    chats.stopServer();
    final sent = await clock.during(
      turns.send(
        const SendTurn(
          chatId: chatId,
          model: 'gpt-5',
          compareModels: <String>['gpt-5', 'gpt-5'],
          text: 'And egrets?',
        ),
      ),
    );
    final main = sent.assistantMessageId;
    final db = runtime.container.read(appDatabaseProvider)!;
    await clock.during(
      db.outboxDao
          .watchChatQueuesWithCompletions(chatId: chatId)
          .firstWhere((ops) => ops.any((op) => op.attempts > 0)),
    );
    await runtime.container.setOnline(false);
    await until(() => queued.isQueued(chatId, main));
    final columns = <String>[
      for (final m in turns.openMessages(chatId)!)
        if (m.metadata?[kMessageModelIdxMetadataKey] is int) m.id,
    ];
    expect(columns, hasLength(2));
    // As it began to wait, each column ended queued, or a window that was
    // told of it would show it streaming. Told after it counts as queued.
    // Its request can wait before the turn starts: no window is told then.
    final told = started.any((s) => s.messageId == main);
    if (told) await until(() => waiting.length >= columns.length);
    expect(waiting, told ? unorderedEquals(columns) : isEmpty);
    started.clear();
    ended.clear();

    chats.startServer();
    await runtime.container.setOnline(true);
    await until(() => started.any((s) => s.messageId == main));

    final turn = started.singleWhere((s) => s.messageId == main);
    expect(<String>{main, ...turn.companionIds}, columns.toSet());
    await until(() => ended.toSet().containsAll(columns));
  });

  test('a Cancel that removes the answer stops following it', () async {
    final answerId = await queuedAnswer();

    final removed = await clock.during(
      turns.removeQueued(QueuedTurnRef(chatId: chatId, messageId: answerId)),
    );

    expect(removed, const OkResult(ok: true));
    expect(queued.wasQueued(chatId, answerId), isFalse);
    expect(turns.isRunning(chatId), isFalse);
  });

  // As the phone runs it: New Chat, the app's own composer, then the page.
  test('a chat started from the app\'s empty page takes the id the server '
      'gives it, its first answer finishes, and the next message goes '
      'there', () async {
    final app = runtime.container;
    holdAppChat(runtime);
    app
        .read(selectedModelProvider.notifier)
        .set((await app.read(modelsProvider.future)).single);
    final service = TurnsService(
      app,
      events,
      now: clock.now,
      pause: clock.pause,
      queued: queued,
      followsAppChat: true,
    );
    addTearDown(service.dispose);
    events.attach('probe', (envelope) {
      if (envelope.event == ConduitEvents.turnCompleted) {
        completed.add(TurnCompleted.fromJson(envelope.payload).messageId);
      }
    });
    expect(app.read(activeConversationProvider), isNull);

    await clock.during(durableSend(app, 'Herons?', null));
    // Its request is done once the outbox lets go of it. Before that, a
    // stored copy from while it was written can show it running again.
    final db = app.read(appDatabaseProvider)!;
    await clock.during(
      db.select(db.outboxOps).watch().firstWhere((ops) => ops.isEmpty),
    );
    final idle = Completer<void>();
    void check() {
      // Asked last: a read can tell the listeners, and so run this within.
      if (app.read(chatMessagesProvider).last.content == owui.chats.answer &&
          !app.read(isChatStreamingProvider) &&
          !idle.isCompleted) {
        idle.complete();
      }
    }

    for (final watch in [
      app.listen(chatMessagesProvider, (_, _) => check()),
      app.listen(isChatStreamingProvider, (_, _) => check()),
    ]) {
      addTearDown(watch.close);
    }
    check();
    await clock.during(idle.future);

    final id = owui.chats.stored.keys.single;
    expect(app.read(activeConversationProvider)!.id, id);

    subscribeWindow(events, service, 'probe', <String>[id]);
    final next = await clock.during(
      service.send(
        SendTurn(chatId: id, text: 'And egrets?', openChat: true),
      ),
    );
    await until(() => completed.contains(next.assistantMessageId));
    expect(owui.chats.completions.map((asked) => asked['chat_id']), [id, id]);
    expect(owui.chats.stored.keys, [id]);
  });
}
