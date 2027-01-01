@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/providers/app_providers.dart' show modelsProvider;
import 'package:conduit_core/testing/still_time.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/step_clock.dart';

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
        final clock = StepClock();
        final turns = TurnsService(
          container,
          events,
          now: clock.now,
          pause: clock.pause,
        );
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

        final time = StillTime();
        final sent = await clock.during(
          time.run(
            () => turns.send(SendTurn(chatId: into, text: 'Show me code')),
          ),
        );
        check(told).contains(ConduitEvents.turnStarted);
        if (into != null) check(sent.chatId).equals(into);
        for (var word = 0; word < 3; word++) {
          time.tick();
          await pumpEventQueue();
        }
        check(over.isCompleted).isFalse();

        // A window that opens it now has it.
        check(await chats.get(sent.chatId)).isNotNull();
        check((await chats.list()).chats.map((chat) => chat.id))
            .contains(sent.chatId);

        // Before the next word.
        final stopped = time.run(() => turns.stop(sent.chatId));
        await pumpEventQueue();
        check(because: 'Stop ended it', over.isCompleted).isTrue();
        time.tick();
        await stopped;
        final chat = (await chats.get(sent.chatId))!;
        check(chat.messages.where((m) => m.role == 'user').single.content)
            .equals('Show me code');
      },
    );
  }
}
