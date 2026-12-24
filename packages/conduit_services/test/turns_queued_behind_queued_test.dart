@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:conduit_core/database/app_database.dart'
    show MessagesCompanion, OutboxOp;
import 'package:conduit_core/database/daos/outbox_dao.dart'
    show OutboxKind, OutboxStatus, RequestCompletionPayload;
import 'package:conduit_core/database/daos/outbox_timed_deferral.dart'
    show kTimedDeferral;
import 'package:conduit_core/database/database_provider.dart'
    show appDatabaseProvider;
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show ChatSessionScope, chatMessagesProvider, isChatStreamingProvider;
import 'package:conduit_core/features/chat/providers/openwebui_chat_prompt_provider.dart'
    show openWebUiLivePromptProvider;
import 'package:conduit_core/models/chat_comparison.dart'
    show ComparisonGroupSnapshot, ComparisonSlotSnapshot;
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/connectivity_service.dart'
    show connectivityServiceProvider, isOnlineProvider;
import 'package:conduit_core/sync/clock.dart';
import 'package:conduit_core/sync/sync_engine.dart' show syncEngineProvider;
import 'package:conduit_core/sync/sync_triggers.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:conduit_services/src/queued_completions_service.dart';
import 'package:drift/drift.dart' show Value;
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart' hide test;
import 'package:test/test.dart' as package show test;

import 'support/core.dart';
import 'support/fake_owui_auth_server.dart';
import 'support/window.dart';

/// The outbox's clock: it moves only as a test passes time.
final class _OutboxClock implements SyncClock {
  int now = DateTime.now().millisecondsSinceEpoch ~/ 1000;

  @override
  int nowEpochSeconds() => now;
}

bool _underWay(OutboxOp op) => op.status == OutboxStatus.inFlight;

/// Two messages sent offline in a chat started from the app's empty page,
/// through the services as the phone composes them.
void main() {
  late CoreRuntime runtime;
  late ProviderContainer app;
  late FakeOwuiAuthServer owui;
  late EventBus events;
  late TurnsService turns;
  late QueuedCompletionsService queued;
  late ChatsService chats;
  late String chatId;
  late String first;
  late String second;
  late _OutboxClock clock;
  var ops = const <OutboxOp>[];
  final changes = StreamController<void>.broadcast();
  tearDownAll(changes.close);

  /// Completes once [ok] holds: checked now and on every change of the
  /// transcript, the outbox or the connection, and every event sent.
  Future<void> until(String what, bool Function() ok) async {
    if (ok()) return;
    await changes.stream
        .firstWhere((_) => ok())
        .timeout(
          const Duration(seconds: 8),
          onTimeout: () => fail('never: $what'),
        );
  }

  /// Runs [body] with no wait between the reads of a look for an accepted
  /// answer (two seconds each), in what it starts too.
  Future<void> withoutLookDelay(Future<void> Function() body) => runZoned(
    body,
    zoneSpecification: ZoneSpecification(
      createTimer: (_, parent, zone, wait, then) => parent.createTimer(
        zone,
        wait == const Duration(seconds: 2) ? Duration.zero : wait,
        then,
      ),
    ),
  );

  /// Asks for the server now, not at the core's next check of it.
  Future<void> reachServer() async {
    while (!app.read(isOnlineProvider)) {
      await app.read(connectivityServiceProvider).checkNow();
      await pumpEventQueue();
    }
  }

  /// [until], with the outbox's clock moved on to each wait as it is asked for.
  Future<void> passUntil(String what, bool Function() ok) async {
    final from = clock.now;
    while (!ok()) {
      if (clock.now - from > 600) {
        final left = [for (final op in ops) (op.kind, op.status, op.lastError)];
        fail('not within ten minutes: $what, with $left');
      }
      await reachServer();
      final due = [for (final op in ops) ?op.nextAttemptAt];
      if (due.isEmpty || ops.any(_underWay)) {
        await until(
          what,
          () =>
              ok() ||
              !ops.any(_underWay) && ops.any((op) => op.nextAttemptAt != null),
        );
        continue;
      }
      clock.now = due.fold(clock.now, math.max);
      await app.read(syncEngineProvider.notifier).drainOutbox();
      await pumpEventQueue();
    }
  }

  List<ChatMessage> page() => app.read(chatMessagesProvider);
  ChatMessage shown(String id) => page().singleWhere((m) => m.id == id);
  bool asked(String id) => owui.chats.completions.any((c) => c['id'] == id);
  bool answeredOnServer(String id) {
    final chat = owui.chats.stored[chatId]?['chat'] as Map?;
    final message = ((chat?['history'] as Map?)?['messages'] as Map?)?[id];
    return message is Map && message['done'] == true;
  }

  bool putOff() => ops.any((op) => op.lastError == kTimedDeferral);

  Future<String> send(String text) async => (await turns.send(
    SendTurn(
      chatId: app.read(activeConversationProvider)?.id,
      text: text,
      model: 'gpt-5',
      openChat: true,
    ),
  )).assistantMessageId;

  Future<void> prepare() async {
    final temporary = Directory.systemTemp.createTempSync('queued-behind');
    addTearDown(() => temporary.deleteSync(recursive: true));
    ops = const <OutboxOp>[];
    clock = _OutboxClock();
    runtime = await startTestCore(
      temporary,
      overrides: [syncClockProvider.overrideWithValue(clock)],
    );
    addTearDown(runtime.dispose);
    app = runtime.container;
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
          ..models = const ['gpt-5'];
    addTearDown(owui.close);
    events = EventBus();
    final accounts = AccountsService(app, events: events);
    addTearDown(accounts.dispose);
    final auth = AuthService(app);
    addTearDown(auth.dispose);
    await accounts.add(
      AddAccount(
        server: ServerDraft(name: 'Marsh', url: owui.url),
        force: true,
      ),
    );
    await auth.loginWithPassword(
      const PasswordLogin(username: 'ada@example.com', password: 'pw-ada'),
    );
    await app.read(activeServerProvider.future);

    holdAppChat(runtime);
    app.listen(syncTriggersProvider, (_, _) {});
    final services = ProtocolServices(
      events: events,
      system: SystemService(
        paths: testDaemonPaths,
        platform: 'ios',
        daemonVersion: '0.0.0-test',
        requestStop: (_) {},
      ),
      ports: ProtocolHostPorts(
        window: await WindowPorts.open(),
        sharesAppContainer: true,
      ),
    );
    addTearDown(services.dispose);
    addTearDown(services.closeTransports);
    services.attach(app);
    turns = services.turns;
    queued = services.queuedCompletions;
    chats = services.chats;
    void changed() => changes.add(null);
    addTearDown(events.tap((_, _, _) => changed()));
    events.attach('window', (_) => changed());
    app
      ..listen(chatMessagesProvider, (_, _) => changed())
      ..listen(isChatStreamingProvider, (_, _) => changed())
      ..listen(isOnlineProvider, (_, _) => changed())
      ..listen(openWebUiLivePromptProvider, (_, _) => changed())
      ..listen(appDatabaseProvider, (_, _) => changed())
      ..listen(activeConversationProvider, (_, chat) {
        if (chat != null) {
          subscribeWindow(events, turns, 'window', <String>[chat.id]);
        }
        changed();
      });
    app
        .read(selectedModelProvider.notifier)
        .set((await app.read(modelsProvider.future)).single);

    // A sign-in opens the account's store again: a send before that has no
    // outbox.
    await until(
      'the store is open',
      () => app.read(appDatabaseProvider) != null,
    );
    // One finished answer, then two messages sent with the server away.
    final opening = await send('Herons?');
    await until('the first answer finished', () {
      final id = app.read(activeConversationProvider)?.id;
      return id != null &&
          !id.startsWith('local:') &&
          page().any((m) => m.id == opening && m.content.isNotEmpty) &&
          !app.read(isChatStreamingProvider) &&
          !turns.isRunning(id);
    });
    chatId = app.read(activeConversationProvider)!.id;
    final db = app.read(appDatabaseProvider)!;
    final watch = db.outboxDao
        .watchChatQueuesWithCompletions(chatId: chatId)
        .listen((rows) {
          ops = rows;
          changed();
        });
    addTearDown(watch.cancel);
    owui.chats.stopServer();
    runtime.reportNetwork(online: false);
    first = await send('And egrets?');
    await until(
      'the first shows queued',
      () =>
          queued.isQueued(chatId, first) && !app.read(isChatStreamingProvider),
    );
    second = await send('And ibis?');
    await until(
      'the second shows queued',
      () => queued.isQueued(chatId, second),
    );
  }

  setUp(() => withoutLookDelay(prepare));

  Future<void> backOnline() async {
    owui.chats.startServer();
    runtime.reportNetwork(online: true);
    await reachServer();
  }

  void test(String name, Future<void> Function() body) =>
      package.test(name, () => withoutLookDelay(body));

  test('two answers queued behind each other both go out, in order, and the '
      'chat takes the next message', () async {
    await backOnline();
    await passUntil(
      'both answered',
      () => answeredOnServer(first) && answeredOnServer(second) && ops.isEmpty,
    );
    await until(
      'the page shows both',
      () => !shown(first).isStreaming && !turns.isRunning(chatId),
    );

    expect(shown(first).isStreaming, isFalse);
    expect(shown(first).content, owui.chats.answer);
    expect(shown(second).content, owui.chats.answer);
    expect(
      [
        for (final completion in owui.chats.completions)
          if ([first, second].contains(completion['id'])) completion['id'],
      ],
      [first, second],
    );
    expect(turns.isRunning(chatId), isFalse);
    expect(
      (await turns.send(
        SendTurn(chatId: chatId, text: 'And storks?', openChat: true),
      )).assistantMessageId,
      isNotEmpty,
    );
  });

  // #2289. No stream of this device's takes the form.
  for (final (where, session) in [('app', false), ('window', true)]) {
    test('a form the first of two queued answers asks for shows in the $where '
        'that has the chat open, and can be answered', () async {
      var open = app;
      if (session) {
        final scope = ChatSessionScope.open(app);
        addTearDown(scope.dispose);
        open = scope.container;
        open
          ..listen(chatMessagesProvider, (_, _) {})
          ..listen(openWebUiLivePromptProvider, (_, _) => changes.add(null));
        final chat = app.read(activeConversationProvider)!;
        final messages = page();
        open.read(activeConversationProvider.notifier).set(chat);
        open.read(chatMessagesProvider.notifier).setMessages(messages);
        app.read(activeConversationProvider.notifier).clear();
      }
      final rest = owui.chats.holdStream = Completer<void>();
      await backOnline();
      await until('the first is put off', putOff);
      owui.chats.askForm(chatId, first);
      await until(
        'the form shows',
        () => open.read(openWebUiLivePromptProvider)?.conversationId == chatId,
      );
      expect(owui.chats.formAnswers, isEmpty);
      expect(asked(second), isFalse);

      open.read(openWebUiLivePromptProvider.notifier).respondElicitation(
        open.read(openWebUiLivePromptProvider)!.prompt.identity,
        const {
          'action': 'accept',
          'content': {'hide': 'North'},
        },
      );
      await until('it is answered', () => owui.chats.formAnswers.isNotEmpty);
      expect(owui.chats.formAnswers.single, contains('North'));
      rest.complete();
      await passUntil(
        'both answered',
        () =>
            answeredOnServer(first) && answeredOnServer(second) && ops.isEmpty,
      );
    });
  }

  test('an earlier answer stored as running, with no request behind it, is not '
      'told as being written', () async {
    app.read(activeConversationProvider.notifier).clear();
    final db = app.read(appDatabaseProvider)!;
    final stored = (await db.messagesDao.getForChat(chatId))
        .firstWhere((row) => row.role == 'assistant');
    await (db.update(db.messages)..where((t) => t.id.equals(stored.id))).write(
      MessagesCompanion(
        payload: Value(
          jsonEncode({
            ...(jsonDecode(stored.payload) as Map<String, dynamic>)
              ..remove('done'),
            'isStreaming': true,
          }),
        ),
      ),
    );
    expect(
      (await chats.get(chatId))!.messages.where((message) => message.streaming),
      isEmpty,
    );
  });

  test('Cancel on a comparison as its request goes stops it, whichever column '
      'is named', () async {
    for (final id in [first, second]) {
      await turns.removeQueued(QueuedTurnRef(chatId: chatId, messageId: id));
    }
    const columns = ['column-1', 'column-2'];
    await app
        .read(appDatabaseProvider)!
        .outboxDao
        .enqueue(
          kind: OutboxKind.requestCompletion,
          chatId: chatId,
          payload: RequestCompletionPayload(
            assistantMessageId: columns.first,
            model: 'gpt-5',
            submitted: true,
            comparison: ComparisonGroupSnapshot(
              userMessageId: 'question',
              slots: [
                for (final (index, id) in columns.indexed)
                  ComparisonSlotSnapshot(
                    assistantMessageId: id,
                    model: 'gpt-5',
                    modelIdx: index,
                  ),
              ],
            ),
          ).toJson(),
        );
    app.read(chatMessagesProvider.notifier).setMessages([
      for (final id in columns)
        ChatMessage(
          id: id,
          role: 'assistant',
          content: '',
          timestamp: DateTime(2026),
          isStreaming: true,
        ),
    ]);
    await until('the outbox has it', () => ops.isNotEmpty);
    await pumpEventQueue();

    expect(
      (await turns.removeQueued(
        QueuedTurnRef(chatId: chatId, messageId: columns.first),
      )).ok,
      isTrue,
    );
    expect(page().where((message) => message.isStreaming), isEmpty);
  });

  test('Cancel on the last of two queued answers in a chat that is not open '
      'leaves the first to go', () async {
    // The app shows another page: the services open the chat for the request.
    app.read(activeConversationProvider.notifier).clear();
    await pumpEventQueue();
    expect(
      (await turns.removeQueued(
        QueuedTurnRef(chatId: chatId, messageId: second),
      )).ok,
      isTrue,
    );
    await until('the last is gone', () => !queued.isQueued(chatId, second));
    expect(queued.isQueued(chatId, first), isTrue);

    await backOnline();
    await passUntil(
      'the first answered',
      () => answeredOnServer(first) && ops.isEmpty,
    );
    expect(asked(second), isFalse);
  });

  test('with the last of two queued answers cancelled, the first is written '
      'to its end', () async {
    expect(
      (await turns.removeQueued(
        QueuedTurnRef(chatId: chatId, messageId: second),
      )).ok,
      isTrue,
    );
    final rest = owui.chats.holdStream = Completer<void>();
    await backOnline();
    // The server is still writing: it has sent the first word.
    await until('the first word shows', () => shown(first).content.isNotEmpty);
    await pumpEventQueue();
    final live = turns.isRunning(chatId);
    final told = [
      for (final message in (await chats.get(chatId))!.messages)
        if (message.streaming) message.id,
    ];
    rest.complete();
    await passUntil(
      'the first answered',
      () => answeredOnServer(first) && ops.isEmpty,
    );
    await until(
      'the page shows it',
      () => !shown(first).isStreaming && !turns.isRunning(chatId),
    );

    expect(shown(first).content, owui.chats.answer);
    expect(live, isTrue, reason: 'Stop is offered while it is written');
    expect(told, [first], reason: 'and the windows are told which it is');
    expect(turns.isRunning(chatId), isFalse);
    expect(asked(second), isFalse);
  });

  test(
    'Stop on the first of two queued answers as it is written ends that one, '
    'and the second still goes',
    () async {
      owui.chats.holdStream = Completer<void>();
      await backOnline();
      await until(
        'the first word shows',
        () => shown(first).content.isNotEmpty,
      );
      owui.chats.holdStream = null;
      // What a window that reads the chat is told of the two.
      final read = (await chats.get(chatId))!.messages;
      expect(
        [
          for (final id in [first, second])
            read.singleWhere((message) => message.id == id).streaming,
        ],
        [true, false],
      );

      await turns.stop(chatId);
      expect(shown(first).isStreaming, isFalse);
      await passUntil(
        'the second answered',
        () => answeredOnServer(second) && ops.isEmpty,
      );
      await until(
        'the page shows it',
        () => !shown(second).isStreaming && !turns.isRunning(chatId),
      );
      expect(shown(second).content, owui.chats.answer);
      expect(shown(first).content, 'The');
    },
  );

  test('Cancel on the first of two queued answers removes it when the outbox '
      'is trying it and the attempt then fails', () async {
    // The connection returns for a moment: the outbox takes the first.
    final reply = owui.chats.holdAdmission = Completer<void>();
    final taken = owui.chats.admissionAsked = Completer<void>();
    await backOnline();
    await taken.future;

    // The tap on the row the page still draws.
    Object? cancelled;
    try {
      cancelled = await turns.removeQueued(
        QueuedTurnRef(chatId: chatId, messageId: first),
      );
    } on RpcError catch (error) {
      cancelled = error;
    }

    // The attempt fails: the server and the connection are gone again.
    owui.chats.stopServer();
    runtime.reportNetwork(online: false);
    reply.complete();
    await until(
      'the second waits again',
      () => queued.isQueued(chatId, second),
    );
    await pumpEventQueue();

    expect(
      queued.isQueued(chatId, first),
      isFalse,
      reason: 'it was cancelled, and Cancel answered $cancelled',
    );
    expect(cancelled, isA<OkResult>().having((r) => r.ok, 'ok', isTrue));
    await backOnline();
    await passUntil(
      'the second answered',
      () => answeredOnServer(second) && ops.isEmpty,
    );
    expect(owui.chats.completions.where((c) => c['id'] == first), hasLength(1));
    expect(shown(first).isStreaming, isFalse);
  });
}
