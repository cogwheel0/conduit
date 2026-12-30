@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/providers/app_providers.dart' show modelsProvider;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:test/test.dart';

import 'support/core.dart';

/// What a window is told of a message in the demo, whose answers the core writes
/// itself.
void main() {
  for (final into in [null, 'demo-conv-1']) {
    test(
      'the answer to one in ${into == null ? 'a new' : 'the welcome'} chat is '
      'told as it begins, and Stop ends it',
      () async {
        final folder = Directory.systemTemp.createTempSync('demo-send');
        addTearDown(() => folder.deleteSync(recursive: true));
        final runtime = await startTestCore(folder);
        addTearDown(runtime.dispose);
        final container = runtime.container;
        final events = EventBus();
        final auth = AuthService(container, events: events);
        addTearDown(auth.dispose);
        await auth.setReviewerMode(enabled: true);
        await container.read(modelsProvider.future);
        final turns = TurnsService(container, events);
        addTearDown(turns.dispose);
        final chats = ChatsService(container, events: events)..turns = turns;
        addTearDown(chats.dispose);
        final told = <String>[];
        final over = Completer<void>();
        addTearDown(
          events.tap((event, _, _) {
            if (event.startsWith('turn.')) told.add(event);
            if (event == ConduitEvents.turnFinished && !over.isCompleted) {
              over.complete();
            }
          }),
        );

        final sent = await turns.send(
          SendTurn(chatId: into, text: 'Show me code'),
        );
        check(told).contains(ConduitEvents.turnStarted);
        check(over.isCompleted).isFalse();
        if (into != null) check(sent.chatId).equals(into);

        // A window that opens it now has it.
        check(await chats.get(sent.chatId)).isNotNull();
        check((await chats.list()).chats.map((chat) => chat.id))
            .contains(sent.chatId);

        await turns.stop(sent.chatId);
        await over.future;
        final chat = (await chats.get(sent.chatId))!;
        check(chat.messages.where((m) => m.role == 'user').single.content)
            .equals('Show me code');
      },
    );
  }
}
