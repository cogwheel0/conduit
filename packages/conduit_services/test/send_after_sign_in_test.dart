@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_owui_auth_server.dart';

/// The moment after a sign-in: it has ended, and what an earlier account may
/// have left in the store is still being cleared.
void main() {
  const chatId = 'chat-kiln';
  final actions = <String, Future<Object?> Function(TurnsService, ChatsService)>{
    'a message is sent': (turns, _) => turns.send(
      const SendTurn(
        chatId: chatId,
        model: 'kettle-model',
        text: 'Is the kiln on?',
      ),
    ),
    'a chat is opened': (_, chats) async {
      final chat = await chats.get(chatId);
      check(chat)
          .isNotNull()
          .has((c) => c.summary.title, 'title')
          .equals('Kiln log');
      return chat;
    },
  };
  // Chats of another store: nothing there waits for this one.
  final elsewhere = <String, Future<Object?> Function(TurnsService, ChatsService)>{
    'a chat kept on this device': (_, chats) => chats.get('direct-local:kiln'),
    // Its own store isn't open either: the answer is that it can't be read.
    'a chat of LibreChat, which has the chats': (_, chats) =>
        chats.get(chatId).then<Object?>((chat) => chat).onError<RpcError>((_, _) => null),
  };
  for (final MapEntry(key: name, value: action) in {
    ...actions,
    ...elsewhere,
  }.entries) {
    final waits = actions.containsKey(name);
    test('$name ${waits ? 'once the account\'s store is open' : 'at once'}',
        () async {
      final temporary = Directory.systemTemp.createTempSync('after-sign-in');
      addTearDown(() => temporary.deleteSync(recursive: true));
      final clearing = Completer<void>();
      final cleared = Completer<void>();
      addTearDown(() => cleared.isCompleted ? null : cleared.complete());
      final runtime = await startTestCore(
        temporary,
        overrides: [
          openWebUiDatabasePurgeProvider.overrideWithValue((_) {
            if (!clearing.isCompleted) clearing.complete();
            return cleared.future;
          }),
          if (name.contains('LibreChat'))
            primaryAccountKindProvider.overrideWithValue(
              PrimaryAccountKind.libreChat,
            ),
        ],
      );
      addTearDown(runtime.dispose);
      final container = runtime.container;
      final owui =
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
      final events = EventBus();
      final accounts = AccountsService(container, events: events);
      addTearDown(accounts.dispose);
      final auth = AuthService(container);
      addTearDown(auth.dispose);
      final turns = TurnsService(container, events);
      addTearDown(turns.dispose);
      final chats = ChatsService(container, events: events)..turns = turns;
      addTearDown(chats.dispose);
      owui.chats.seed(chatId, userId: 'user-ada', title: 'Kiln log');

      await accounts.add(
        AddAccount(server: ServerDraft(name: 'Lab', url: owui.url)),
      );
      await auth.loginWithPassword(
        const PasswordLogin(username: 'ada@example.com', password: 'pw-ada'),
      );
      await clearing.future;
      check(container.read(appDatabaseProvider)).isNull();

      var ended = false;
      final acting = action(turns, chats).whenComplete(() => ended = true);
      acting.ignore();
      if (waits) {
        await pumpEventQueue(times: 200);
        check(ended).isFalse();
      } else {
        await acting;
      }
      cleared.complete();
      if (waits) await acting;
    });
  }
}
