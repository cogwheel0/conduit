@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:conduit_core/database/database_provider.dart'
    show openWebUiCertifiedDatabaseServerProvider;
import 'package:conduit_core/models/model.dart' as core;
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:conduit_services/src/queued_completions_service.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_owui_auth_server.dart';
import 'support/step_clock.dart';

/// An answer stopped before its first word has none for the server's copy to
/// show: the chat's next message does not wait to see any there.
void main() {
  late CoreRuntime runtime;
  late FakeOwuiAuthServer owui;
  late EventBus events;
  late TurnsService turns;
  late QueuedCompletionsService queued;
  late StepClock clock;

  setUp(() async {
    // Waited for only by what looks for an answer the stored copy lacks.
    final delays = TurnsService.syncRetryDelays;
    TurnsService.syncRetryDelays = const <Duration>[Duration(hours: 1)];
    addTearDown(() => TurnsService.syncRetryDelays = delays);
    final temporary = Directory.systemTemp.createTempSync(
      'turns-wordless-stop',
    );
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

  /// Asks 'Answer slow' in [chatId], and returns once the server runs it
  /// with no word written.
  Future<void> askSlow(String chatId) async {
    final chats = owui.chats
      ..seed(chatId, userId: 'user-ada')
      ..taskStarted = Completer<void>()
      ..holdFirstWord = Completer<void>();
    await clock.during(
      turns.send(
        SendTurn(chatId: chatId, model: 'kettle-model', text: 'Answer slow'),
      ),
    );
    await clock.during(chats.taskStarted.future);
    await until(() => turns.queueGet(chatId).offer);
  }

  List<Object?> asked() => <Object?>[
    for (final completion in owui.chats.completions)
      (completion['user_message'] as Map?)?['content'],
  ];

  test('Stop & Send before the first word sends the message at once', () async {
    const chatId = 'chat-kitchen';
    await askSlow(chatId);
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
      expect(asked(), <String>['Answer slow', 'And the south side?']);
    },
  );

  /// The stopped answer's text in the save the chat's next message sent.
  Object? savedOfStopped(Map<String, dynamic> save) =>
      ((save['history'] as Map)['messages'] as Map).values
          .cast<Map<String, dynamic>>()
          .firstWhere((message) => message['role'] == 'assistant')['content'];

  for (final late in [false, true]) {
    test('words of a stopped answer that only the server had are read before '
        'the next message, ${late ? 'also when saved after' : 'saved with'} '
        'its answer to the stop', () async {
      if (late) TurnsService.syncRetryDelays = const <Duration>[Duration.zero];
      const chatId = 'chat-larder';
      await askSlow(chatId);
      final chats = owui.chats..textOfStopped = (text: 'The', late: late);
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
      await sending;
      await until(() => !turns.isRunning(chatId) && asked().length == 2);
      expect(savedOfStopped(chats.lastSave!), 'The');
    });
  }
}
