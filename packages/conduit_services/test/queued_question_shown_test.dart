@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/push/providers/push_providers.dart'
    show hermesSessionWatchWithoutPush;
import 'package:conduit_core/providers/app_providers.dart' show modelsProvider;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_hermes_server.dart';
import 'support/window.dart';

/// A window draws its own message as it sends it, but not one that waited: it
/// has to be told to read the chat, which nothing stored here does for a chat
/// over Hermes' API server.
void main() {
  test(
    'a waiting message stands in its chat with its answer from the moment it '
    'goes out, over Hermes\' API server',
    () async {
      final temporary = Directory.systemTemp.createTempSync('hermes-waiting');
      addTearDown(() => temporary.deleteSync(recursive: true));
      final runtime = await startTestCore(
        temporary,
        overrides: hermesSessionWatchWithoutPush(),
      );
      addTearDown(runtime.dispose);
      final container = runtime.container;
      final server = await FakeHermesServer.start();
      addTearDown(server.close);
      final events = EventBus();
      final hermes = HermesService(container, events: events);
      final turns = TurnsService(container, events, hermes: hermes);
      addTearDown(turns.dispose);
      final chats = ChatsService(
        container,
        events: events,
        hermes: hermes,
        temporary: turns.temporary,
      )..turns = turns;
      addTearDown(chats.dispose);
      await hermes.saveSettings(
        HermesSettingsEdit(baseUrl: server.baseUrl, apiKey: server.key),
      );
      final agent = (await readSettled(
        container,
        modelsProvider.future,
      )).firstWhere((model) => model.id.startsWith('hermes:agent:')).id;

      const one = 'hold:ebb Low tide?';
      const two = 'hold:flood And high tide?';
      final heard = <EventEnvelope>[];
      // What a window has of its chat: read again whenever it is told to.
      final shown = <List<String>>[];
      final started = Completer<String>();
      final ended = Completer<void>();
      String? chat;
      String? first;
      Future<void> reads = Future.value();
      events.attach('window', (envelope) {
        heard.add(envelope);
        final said = envelope.payload;
        switch (envelope.event) {
          case ConduitEvents.chatsChanged:
            if (chat == null ||
                said['chatId'] != null && said['chatId'] != chat) {
              return;
            }
            reads = reads.then((_) async {
              final messages = (await chats.get(chat!))!.messages;
              shown.add([for (final message in messages) message.content]);
            });
          case ConduitEvents.turnStarted when said['messageId'] != first:
            if (first != null) started.complete('${said['messageId']}');
          case ConduitEvents.turnCompleted when said['messageId'] != first:
            if (!ended.isCompleted) ended.complete();
        }
      });
      // First of all: what is told as the services end is read by no window.
      addTearDown(() {
        events.detach('window');
        return reads;
      });
      final sent = await turns.send(SendTurn(text: one, model: agent));
      chat = sent.chatId;
      first = sent.assistantMessageId;
      subscribeWindow(events, turns, 'window', [chat]);
      await server.runHeld('ebb');
      turns.queueAdd(QueueAdd(chatId: chat, text: two));
      shown.clear();

      server.release('ebb');
      await started.future;
      await server.runHeld('flood');
      await pumpEventQueue();
      await reads;
      check(because: 'while its answer is written', shown).isNotEmpty();
      check(shown.last).length.equals(4);
      check(shown.last[2]).equals(two);

      // It is told so with the start, not once a word of the answer is there.
      final start = heard.indexWhere(
        (e) =>
            e.event == ConduitEvents.turnStarted &&
            e.payload['messageId'] != first,
      );
      final read = heard.indexWhere(
        (e) =>
            e.event == ConduitEvents.chatsChanged &&
            e.payload['chatId'] == chat,
        heard.indexWhere(
          (e) =>
              e.event == ConduitEvents.turnCompleted &&
              e.payload['messageId'] == first,
        ),
      );
      check(read).isLessThan(start);

      server.release('flood');
      await ended.future;
      await turns.settled(chat);
      await reads;
      check(shown.last.take(3))
          .deepEquals([shown.first.first, 'Low tide?', two]);
    },
  );
}
