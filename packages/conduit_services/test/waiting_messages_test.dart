@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:conduit_core/database/database_provider.dart'
    show appDatabaseProvider, openWebUiCertifiedDatabaseServerProvider;
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/connectivity_service.dart'
    show isOnlineProvider;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:conduit_services/src/queued_completions_service.dart';
import 'package:test/test.dart';

import 'support/fake_owui_auth_server.dart';
import 'support/core.dart';
import 'support/step_clock.dart';
import 'support/window.dart';

/// Messages sent one after the other while the server was away, in a chat it
/// has, against a fake Open WebUI that keeps parents as 0.14.3 does.
void main() {
  late CoreRuntime runtime;
  late FakeOwuiAuthServer owui;
  late EventBus events;
  late TurnsService turns;
  late QueuedCompletionsService queued;
  late StepClock clock;

  setUp(() async {
    final temporary = Directory.systemTemp.createTempSync('turns-queue');
    addTearDown(() => temporary.deleteSync(recursive: true));
    runtime = await startTestCore(temporary);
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
    // A chat already on the server opens as the account's once its user is
    // bound. Certification starts that bind right after it is announced,
    // queued on storage's lock: a registry read made after the
    // announcement's own work (a microtask) is queued behind it.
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

  /// Reports the network [online] or not, as the window does, and completes
  /// once the core reads it so.
  Future<void> reportNetwork({required bool online}) {
    final read = Completer<void>();
    final watch = runtime.container.listen<bool>(isOnlineProvider, (_, next) {
      if (next == online && !read.isCompleted) read.complete();
    });
    runtime.reportNetwork(online: online);
    return read.future.whenComplete(watch.close);
  }

  for (final shown in [true, false]) {
    test('each follows the answer to the one before, in a chat '
        '${shown ? 'on screen' : 'nothing shows'}', () async {
      owui.version = '0.14.3';
      await runtime.container.read(apiServiceProvider)!.getBackendConfig();
      const chatId = 'chat-harbour';
      final chats = owui.chats..seed(chatId, userId: 'user-ada');
      Future<SendTurnAccepted> send(String text) => clock.during(
        turns.send(SendTurn(chatId: chatId, model: 'kettle-model', text: text)),
      );
      final first = await send('Is the net dry?');
      subscribeWindow(events, turns, 'probe', <String>[chatId]);
      await until(
        () =>
            !turns.isRunning(chatId) &&
            turns.openMessages(chatId)!.last.content == chats.answer,
      );

      chats.stopServer();
      await reportNetwork(online: false);
      final second = await send('Second with the net');
      // Until that one waits, the chat counts as answering and takes no other.
      await until(
        () =>
            !turns.isRunning(chatId) &&
            queued.isQueued(chatId, second.assistantMessageId),
      );
      final third = await send('Third with the oar');
      if (!shown) subscribeWindow(events, turns, 'probe', const <String>[]);

      final db = runtime.container.read(appDatabaseProvider)!;
      Future<void> asksLeft(int count) => clock.during(
        (db.select(
          db.outboxOps,
        )..where((op) => op.chatId.equals(chatId))).watch().firstWhere(
          (ops) =>
              ops.where((op) => op.kind == 'requestCompletion').length <= count,
        ),
      );
      chats.startServer();
      runtime.reportNetwork(online: true);
      await asksLeft(1);
      if (shown) {
        // The last answer is being written; the one before it is there.
        final written = chats.holdStream = Completer<void>();
        chats.taskStarted = Completer<void>();
        await clock.during(chats.taskStarted.future);
        await until(() {
          final before = turns
              .openMessages(chatId)!
              .singleWhere((m) => m.id == second.assistantMessageId);
          return before.content == chats.answer && !before.isStreaming;
        });
        expect(turns.openMessages(chatId)!.last.isStreaming, isTrue);
        written.complete();
      }
      await asksLeft(0);
      await until(() => !turns.isRunning(chatId));

      final order = [
        for (final turn in [first, second, third]) ...[
          turn.userMessageId,
          turn.assistantMessageId,
        ],
      ];
      final stored =
          ((chats.stored[chatId]!['chat'] as Map)['history'] as Map)['messages']
              as Map;
      expect(
        {for (final id in order) id: (stored[id] as Map)['parentId']},
        {for (final (i, id) in order.indexed) id: i == 0 ? null : order[i - 1]},
      );
      final page = await ChatsService(
        runtime.container,
        events: events,
      ).get(chatId);
      expect([for (final message in page!.messages) message.id], order);
    });
  }
}
