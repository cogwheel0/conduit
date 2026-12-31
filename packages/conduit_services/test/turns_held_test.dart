@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show isChatStreamingProvider;
import 'package:conduit_core/database/database_provider.dart'
    show openWebUiCertifiedDatabaseServerProvider;
import 'package:conduit_core/models/chat_comparison.dart';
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

  /// What [window] heard of answers [ids] starting and ending.
  List<(String, String, bool)> endsOf(
    List<EventEnvelope> window,
    Iterable<String> ids,
  ) => [
    for (final e in window)
      if ((e.event == ConduitEvents.turnStarted ||
              e.event == ConduitEvents.turnFinished) &&
          ids.contains(e.payload['messageId']))
        (e.event, e.payload['messageId'] as String, e.payload['held'] == true),
  ];

  /// The answer ids of the request the server held in [chatId].
  List<String> heldAnswers(Map<String, dynamic> asked) => [
    for (final target in asked['message_ids'] as List<Object?>? ?? const [])
      (target! as Map<String, dynamic>)['message_id'] as String,
    if (asked['message_ids'] == null) asked['id'] as String,
  ];

  /// [send] in [chatId] once an answer runs there elsewhere (and [shows]
  /// has it on screen); its own drain takes it ([drainsInTurn]), so that the
  /// server holds it before it returns, the delete of its empty answers held
  /// while a window
  /// that comes then subscribes: returns what it was sent as and what that
  /// window heard.
  Future<(SendTurnAccepted, List<EventEnvelope>, Completer<void>)> held(
    String chatId,
    TurnsService service,
    SendTurn send, {
    Future<void> Function()? shows,
  }) async {
    final chats = owui.chats;
    final elsewhere = chats.runElsewhere(chatId);
    await shows?.call();
    await clock.during(syncAtRest(runtime));
    final deletes = chats.holdMessageDeletes = Completer<void>();
    final sending = clock.during(service.send(send));
    await clock.during(chats.messageDeleteAsked.future);
    final late = <EventEnvelope>[];
    events.attach('late', late.add);
    subscribeWindow(events, service, 'late', <String>[chatId]);
    chats.holdMessageDeletes = null;
    deletes.complete();
    return (await sending, late, elsewhere);
  }

  test('a window that opens a chat late hears which columns are over of a '
      'comparison that runs beside the app\'s open chat', () async {
    const chatId = 'chat-tea-tray';
    final chats = owui.chats..seed(chatId, userId: 'user-ada');
    final app = TurnsService(
      runtime.container,
      events,
      now: clock.now,
      pause: clock.pause,
      queued: queued,
      followsAppChat: true,
    );
    addTearDown(app.dispose);
    final window = <EventEnvelope>[];
    events.attach('window', window.add);
    final stream = chats.holdStream = Completer<void>();
    // Not the app's open chat yet: it runs in a scope of its own.
    await clock.during(
      app.send(
        const SendTurn(
          chatId: chatId,
          model: 'kettle-model',
          compareModels: <String>['kettle-model', 'kettle-model'],
          text: 'Which cup?',
        ),
      ),
    );
    subscribeWindow(events, app, 'window', <String>[chatId]);
    bool ends(EventEnvelope e) =>
        e.event == ConduitEvents.turnCompleted ||
        e.event == ConduitEvents.turnFailed;
    await until(() => window.any(ends));
    final over = window.firstWhere(ends);
    expect(app.isRunning(chatId), isTrue);

    runtime.container.invalidate(loadConversationProvider(chatId));
    runtime.container
        .read(activeConversationProvider.notifier)
        .set(
          await readSettled(
            runtime.container,
            loadConversationProvider(chatId).future,
          ),
        );
    final late = <EventEnvelope>[];
    events.attach('late', late.add);
    subscribeWindow(events, app, 'late', <String>[chatId]);
    final own = [
      for (final e in late)
        if (e.payload['messageId'] == over.payload['messageId'] &&
            e.event != ConduitEvents.turnStarted)
          e.event,
    ];
    expect(own, [ConduitEvents.turnBlocks, over.event]);
    expect(
      late
          .singleWhere((e) => e.event == ConduitEvents.turnStarted)
          .payload['over'],
      [over.payload['messageId']],
    );

    stream.complete();
    await clock.during(app.settled(chatId));
  });

  test('a message held in the app\'s open chat never starts there, for a '
      'window that came while its empty answer\'s delete was out or one '
      'there before, ends held once, and its chat is announced once it '
      'shows the question held', () async {
    const chatId = 'chat-tea-caddy';
    owui.chats.seed(chatId, userId: 'user-ada');
    // The app opens the chat as the server has it.
    Future<void> openInApp() async {
      await runtime.container
          .read(syncEngineProvider.notifier)
          .pullChatNow(chatId);
      runtime.container.invalidate(loadConversationProvider(chatId));
      runtime.container
          .read(activeConversationProvider.notifier)
          .set(
            await readSettled(
              runtime.container,
              loadConversationProvider(chatId).future,
            ),
          );
    }

    // An app's container has one service: this one would tell the chat's
    // answers as another device's.
    await turns.dispose();
    await openInApp();
    final app = TurnsService(
      runtime.container,
      events,
      now: clock.now,
      pause: clock.pause,
      queued: queued,
      followsAppChat: true,
    );
    addTearDown(app.dispose);
    final window = <EventEnvelope>[];
    events.attach('window', window.add);
    subscribeWindow(events, app, 'window', <String>[chatId]);
    final first = await clock.during(
      app.send(
        const SendTurn(
          chatId: chatId,
          text: 'Is the kettle on?',
          openChat: true,
        ),
      ),
    );
    await until(
      () => window.any(
        (e) =>
            e.event == ConduitEvents.turnCompleted &&
            e.payload['messageId'] == first.assistantMessageId,
      ),
    );

    // What a window reads of the chat once an announcement reaches it.
    final shown = <bool>[];
    final untap = events.tap((event, _, payload) {
      if (event != ConduitEvents.chatsChanged || payload['chatId'] != chatId) {
        return;
      }
      scheduleMicrotask(
        () => shown.add(app.openMessages(chatId)!.last.isHeldByServer),
      );
    });
    addTearDown(untap);

    // The phone's page doesn't know of that answer. Else it follows it, and
    // nothing is sent meanwhile: the test below.
    owui.chats.taskListsFail = true;
    final (sent, late, elsewhere) = await held(
      chatId,
      app,
      const SendTurn(chatId: chatId, text: 'And the pantry?', openChat: true),
      shows: openInApp,
    );
    final main = sent.assistantMessageId;
    await until(() => !app.openMessages(chatId)!.any((m) => m.id == main));

    final ended = [(ConduitEvents.turnFinished, main, true)];
    expect(endsOf(window, [main]), ended);
    expect(endsOf(late, [main]), ended);
    await until(() => app.openMessages(chatId)!.last.isHeldByServer);
    expect(shown, contains(true));
    elsewhere.complete();
  });

  test('a message for the app\'s open chat is refused while the page follows an '
      'answer of another device, and goes once it has ended', () async {
    const chatId = 'chat-tea-caddy';
    owui.chats.seed(chatId, userId: 'user-ada');
    final app = TurnsService(
      runtime.container,
      events,
      now: clock.now,
      pause: clock.pause,
      queued: queued,
      followsAppChat: true,
    );
    addTearDown(app.dispose);
    final elsewhere = owui.chats.runElsewhere(chatId);
    await runtime.container
        .read(syncEngineProvider.notifier)
        .pullChatNow(chatId);
    Future<void> streams(bool wanted) {
      final done = Completer<void>();
      final watch = runtime.container.listen(isChatStreamingProvider, (_, now) {
        if (now == wanted && !done.isCompleted) done.complete();
      }, fireImmediately: true);
      addTearDown(watch.close);
      return clock.during(done.future);
    }

    runtime.container
        .read(activeConversationProvider.notifier)
        .set(
          await readSettled(
            runtime.container,
            loadConversationProvider(chatId).future,
          ),
        );
    await streams(true);
    const message = SendTurn(
      chatId: chatId,
      text: 'And the pantry?',
      openChat: true,
    );
    await expectLater(
      clock.during(app.send(message)),
      throwsA(
        isA<RpcError>()
            .having((e) => e.code, 'code', ConduitErrorCodes.conflict)
            .having((e) => e.args['reason'], 'reason', 'generating'),
      ),
    );
    expect(owui.chats.completions, isEmpty);
    expect(owui.chats.heldCompletions, isEmpty);

    elsewhere.complete();
    await streams(false);
    await clock.during(app.send(message));
    expect(owui.chats.completions, hasLength(1));
    expect(owui.chats.heldCompletions, isEmpty);
  });

  test('a comparison the server holds before it starts ends each of its '
      'answers held, once, and none starts', () async {
    const chatId = 'chat-tea-tray';
    owui.chats.seed(chatId, userId: 'user-ada');
    final window = <EventEnvelope>[];
    events.attach('window', window.add);
    final first = await clock.during(
      turns.send(
        const SendTurn(
          chatId: chatId,
          model: 'kettle-model',
          text: 'Is the kettle on?',
        ),
      ),
    );
    subscribeWindow(events, turns, 'window', <String>[chatId]);
    await until(
      () => window.any(
        (e) =>
            e.event == ConduitEvents.turnCompleted &&
            e.payload['messageId'] == first.assistantMessageId,
      ),
    );

    final (sent, late, elsewhere) = await held(
      chatId,
      turns,
      const SendTurn(
        chatId: chatId,
        model: 'kettle-model',
        compareModels: <String>['kettle-model', 'kettle-model'],
        text: 'And the pantry?',
      ),
    );
    final main = sent.assistantMessageId;
    final answers = heldAnswers(owui.chats.heldCompletions.single);
    expect(answers, hasLength(2));
    expect(answers, contains(main));
    final others = answers.where((id) => id != main);
    final ended = [
      for (final id in others) (ConduitEvents.turnFinished, id, true),
      (ConduitEvents.turnFinished, main, true),
    ];
    await until(
      () => !turns.openMessages(chatId)!.any((m) => answers.contains(m.id)),
    );
    expect(endsOf(window, answers), ended);
    expect(endsOf(late, answers), ended);
    elsewhere.complete();
  });
}
