@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/models/model.dart' show Model;
import 'package:conduit_core/providers/app_providers.dart' show modelsProvider;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_hermes_server.dart';
import 'support/window.dart';

/// Hermes writes lines for its own app's widgets into an answer. A window gets
/// them readable wherever it takes the answer from, and Hermes gets its own
/// words back. What Hermes thought stands before the words it led to, as the
/// thinking of any other backend.
void main() {
  test(
    'a question Hermes writes reads as one, from the first word on',
    () async {
      final temporary = Directory.systemTemp.createTempSync('hermes-lines');
      addTearDown(() => temporary.deleteSync(recursive: true));
      final runtime = await startTestCore(temporary);
      addTearDown(runtime.dispose);
      final server = await FakeHermesServer.start();
      addTearDown(server.close);
      final events = EventBus();
      final hermes = HermesService(runtime.container, events: events);
      final turns = TurnsService(
        runtime.container,
        events,
        uiRequests: UiRequestsService(events),
        hermes: hermes,
      );
      addTearDown(turns.dispose);
      final chats = ChatsService(
        runtime.container,
        events: events,
        hermes: hermes,
      );
      addTearDown(chats.dispose);
      final texts = <String>[];
      var ended = Completer<TurnCompleted>();
      events.attach('window', (envelope) {
        switch (envelope.event) {
          case ConduitEvents.turnDelta:
            texts.add(TurnDelta.fromJson(envelope.payload).text);
          case ConduitEvents.turnBlocks:
            texts.addAll([
              for (final block in TurnBlocks.fromJson(envelope.payload).blocks)
                ?block.markdown,
            ]);
          case ConduitEvents.turnCompleted:
            ended.complete(TurnCompleted.fromJson(envelope.payload));
        }
      });
      await hermes.saveSettings(
        HermesSettingsEdit(baseUrl: server.baseUrl, apiKey: server.key),
      );
      final agent = Completer<Model>();
      final watch = runtime.container.listen<AsyncValue<List<Model>>>(
        modelsProvider,
        (_, next) {
          final model = next.value
              ?.where((m) => m.id.startsWith('hermes:agent:'))
              .firstOrNull;
          if (model != null && !agent.isCompleted) agent.complete(model);
        },
        fireImmediately: true,
      );
      final model = (await agent.future).id;
      watch.close();

      const line = '::choice{title="Which tide?" options="High|Low=low"}';
      const read = 'Echo:\n\n**Which tide?**\n\n- High\n- Low';
      final sent = await turns.send(SendTurn(text: line, model: model));
      subscribeWindow(events, turns, 'window', <String>[sent.chatId]);
      check((await ended.future).text).equals(read);
      check(texts).isNotEmpty();
      check(texts.where((text) => text.contains('::'))).isEmpty();

      await turns.settled(sent.chatId);
      final messages = (await chats.get(sent.chatId))!.messages;
      final answer = messages.last;
      check(answer.content).equals(read);
      check(answer.answer?.question)
          .equals(const AnswerQuestionDto(options: ['High', 'Low']));
      check([
        for (final block in answer.blocks) block.markdown,
      ]).deepEquals([read]);
      // The question is the person's own words.
      check(messages.first.content).equals(line);
      final copied = await chats.copyText(
        MessageCopyRef(chatId: sent.chatId, messageIds: [answer.id]),
      );
      check(copied.text).equals(read);
      check((await chats.answerFor(sent.chatId, answer.id)).content)
          .equals(read);

      ended = Completer<TurnCompleted>();
      await turns.send(
        SendTurn(text: 'High', model: model, chatId: sent.chatId),
      );
      await ended.future;
      check('${server.runRequests.last}').contains('Echo: $line');
      await turns.settled(sent.chatId);
      check([
        for (final message in (await chats.get(sent.chatId))!.messages)
          ?message.answer?.question,
      ]).isEmpty();

      ended = Completer<TurnCompleted>();
      await turns.send(
        SendTurn(
          text: '::multiselect{title="Which tides?" options="High|Low"}',
          model: model,
          chatId: sent.chatId,
        ),
      );
      await ended.future;
      await turns.settled(sent.chatId);
      check((await chats.get(sent.chatId))!.messages.last.answer?.question).equals(
        const AnswerQuestionDto(options: ['High', 'Low'], several: true),
      );

      // The agent says it back, thinking and all.
      ended = Completer<TurnCompleted>();
      final said = await turns.send(
        SendTurn(
          text: '<think>Which tide?</think>High.',
          model: model,
          chatId: sent.chatId,
        ),
      );
      await ended.future;
      await turns.settled(sent.chatId);
      for (final (withThinking, text) in [
        (false, 'Echo: High.'),
        (true, 'Echo:\n\n> **Thinking**\n>\n> Which tide?\n\nHigh.'),
      ]) {
        final copied = await chats.copyText(
          MessageCopyRef(
            chatId: sent.chatId,
            messageIds: [said.assistantMessageId],
            withThinking: withThinking,
          ),
        );
        check(copied.text).equals(text);
      }

      ended = Completer<TurnCompleted>();
      await turns.send(
        SendTurn(text: 'think: tides', model: model, chatId: sent.chatId),
      );
      final whole = (await ended.future).text;
      check(whole.indexOf('The moon decides.'))
          .isLessThan(whole.indexOf('Echo: think: tides'));
      check(whole).contains('The moon decides.');
      await turns.settled(sent.chatId);
      final thought = (await chats.get(sent.chatId))!.messages.last;
      check([for (final block in thought.blocks) block.kind]).deepEquals([
        MessageBlockKind.reasoning,
        MessageBlockKind.text,
      ]);
      // Copy gives the words alone, Copy with Thinking the thought before them.
      for (final (withThinking, text) in [
        (false, 'Echo: think: tides'),
        (
          true,
          '> **Thinking**\n>\n> The moon decides.\n\nEcho: think: tides',
        ),
      ]) {
        final copied = await chats.copyText(
          MessageCopyRef(
            chatId: sent.chatId,
            messageIds: [thought.id],
            withThinking: withThinking,
          ),
        );
        check(copied.text).equals(text);
      }
    },
  );
}
