@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/database_provider.dart'
    show appDatabaseProvider;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_owui_auth_server.dart';
import 'support/online.dart';

const _asked = ['When is high water?', 'Who lights the lamp?'];

/// The follow-up questions of an answer that has ended, which a slow model makes
/// long after it: a window that stays in the chat reads it again for them.
void main() {
  for (final (late, linger) in [
    ('soon after the turn', const Duration(minutes: 1)),
    ('once nothing holds the turn any more', Duration.zero),
  ]) {
    test(
      'suggestions that come $late are told to the window in the chat',
      () async {
        final before = TurnsService.lingerAfterTurn;
        TurnsService.lingerAfterTurn = linger;
        addTearDown(() => TurnsService.lingerAfterTurn = before);
        final folder = Directory.systemTemp.createTempSync('late-follow-ups');
        addTearDown(() => folder.deleteSync(recursive: true));
        final runtime = await startTestCore(
          folder,
          overrides: [onlineIsTheTests],
        );
        addTearDown(runtime.dispose);
        final container = runtime.container;
        final owui = await FakeOwuiAuthServer.start(
          users: const {
            'ada@example.com': (
              id: 'user-ada',
              name: 'Ada',
              password: 'pw-ada',
            ),
          },
        );
        addTearDown(owui.close);
        owui.models = const ['ebb-model'];
        final events = EventBus();
        final turns = TurnsService(container, events);
        addTearDown(turns.dispose);
        final accounts = AccountsService(
          container,
          events: events,
          turns: turns,
        );
        addTearDown(accounts.dispose);
        final auth = AuthService(container);
        addTearDown(auth.dispose);
        final chats = ChatsService(container, events: events)..turns = turns;
        addTearDown(chats.dispose);
        await accounts.add(
          AddAccount(
            server: ServerDraft(name: 'Quay', url: owui.url),
            force: true,
          ),
        );
        final opened = Completer<void>();
        container.listen(appDatabaseProvider, (_, database) {
          if (database != null && !opened.isCompleted) opened.complete();
        }, fireImmediately: true);
        await auth.loginWithPassword(
          const PasswordLogin(username: 'ada@example.com', password: 'pw-ada'),
        );
        await opened.future;

        final ended = Completer<void>();
        events.attach('window', (envelope) {
          if (envelope.event == ConduitEvents.turnFinished) ended.complete();
        });
        final sent = await turns.send(
          const SendTurn(text: 'Is the boat in?', model: 'ebb-model'),
        );
        events.subscribe('window', EventSubscription(scopes: [sent.chatId]));
        await ended.future;
        await turns.settled(sent.chatId);
        // The window has read the chat as it is without them.
        Future<List<String>> suggested() async => [
          for (final block in (await chats.get(
            sent.chatId,
          ))!.messages.last.blocks)
            if (block.kind == MessageBlockKind.followUps) ...?block.followUps,
        ];
        check(await suggested()).isEmpty();
        owui.chats.chatActive(sent.chatId, active: true);
        await pumpEventQueue();
        if (linger == Duration.zero) {
          while (turns.openMessages(sent.chatId) != null) {
            await pumpEventQueue();
          }
        }

        // The window reads the chat again at each notice. One of the chat list comes
        // by chance: what counts is one that names the chat.
        var shown = Completer<void>();
        var reading = Future<void>.value();
        events.attach('window', (envelope) {
          if (envelope.event != ConduitEvents.chatsChanged) return;
          final named = envelope.payload['chatId'] == sent.chatId;
          reading = reading.then((_) async {
            final now = await suggested();
            if (named && now.length == _asked.length && !shown.isCompleted) {
              shown.complete();
            }
          });
        });
        events.subscribe('window', EventSubscription(scopes: [sent.chatId]));
        // Open WebUI tells of them first.
        owui.chats.tell(sent.chatId, sent.assistantMessageId, {
          'type': 'chat:message:follow_ups',
          'data': {'follow_ups': _asked},
        });
        if (linger > Duration.zero) {
          await shown.future;
          shown = Completer<void>();
        }
        // Then it saves them, with no new date for the chat.
        final history =
            (owui.chats.stored[sent.chatId]!['chat'] as Map)['history'] as Map;
        ((history['messages'] as Map)[sent.assistantMessageId]
                as Map)['followUps'] =
            _asked;
        owui.chats.chatActive(sent.chatId, active: false);
        await shown.future;
        events.detach('window');
        await reading;
        check(await suggested()).deepEquals(_asked);
      },
    );
  }
}
