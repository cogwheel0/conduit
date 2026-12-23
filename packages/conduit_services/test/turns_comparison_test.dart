@TestOn('vm')
library;

import 'dart:io';

import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show chatMessagesProvider;
import 'package:conduit_core/models/chat_comparison.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show activeConversationProvider;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/window.dart';

void main() {
  for (final shown in [0, 1]) {
    test(
      'comparison settles when the server reloads slot $shown as the current answer',
      () async {
        final dir = Directory.systemTemp.createTempSync('comparison');
        addTearDown(() => dir.delete(recursive: true));
        final runtime = await startTestCore(dir);
        addTearDown(runtime.dispose);
        final events = EventBus();
        final heard = <EventEnvelope>[];
        events.attach('window', heard.add);
        final turns = TurnsService(
          runtime.container,
          events,
          followsAppChat: true,
        );
        addTearDown(turns.dispose);
        final now = DateTime.utc(2026, 1, 1);
        final question = ChatMessage(
          id: 'question',
          role: 'user',
          timestamp: now,
          content: 'Trees',
        );
        ChatMessage answer(int slot) => ChatMessage(
          id: 'slot-$slot',
          role: 'assistant',
          timestamp: now,
          content: 'Part',
          isStreaming: true,
          model: 'model-$slot',
          metadata: {
            'parentId': question.id,
            kMessageModelIdxMetadataKey: slot,
          },
        );
        final chat = Conversation(
          id: 'wood',
          title: 'Garden',
          createdAt: now,
          updatedAt: now,
          messages: [question],
        );
        runtime.container.read(activeConversationProvider.notifier).set(chat);
        subscribeWindow(events, turns, 'window', [chat.id]);
        final notifier = runtime.container.read(chatMessagesProvider.notifier);
        notifier.setMessages([question, answer(0), answer(1)]);
        expect(turns.isRunning(chat.id), isTrue);
        final other = 1 - shown;
        void reload({required bool writing, bool shownWriting = false}) {
          notifier.setMessages([
            question,
            answer(shown).copyWith(
              isStreaming: false,
              content: shownWriting ? 'Part' : 'Tree $shown',
              metadata: {
                ...?answer(shown).metadata,
                if (writing)
                  kMessageUnfinishedAnswersMetadataKey: [
                    'slot-$other',
                    if (shownWriting) 'slot-$shown',
                  ],
              },
              versions: [
                ChatMessageVersion(
                  id: 'slot-$other',
                  timestamp: now,
                  modelIdx: other,
                  content: writing ? 'Part' : 'Tree $other',
                ),
              ],
            ),
          ]);
        }

        reload(writing: true, shownWriting: true);
        expect(
          heard.where((e) => e.event == ConduitEvents.turnCompleted),
          isEmpty,
        );
        // The column that ended says so by itself, the chat still answering.
        reload(writing: true);
        expect(turns.isRunning(chat.id), isTrue);
        List<Object?> ids(List<EventEnvelope> to, String event) => [
          for (final e in to)
            if (e.event == event) e.payload['messageId'],
        ];
        expect(ids(heard, ConduitEvents.turnCompleted), ['slot-$shown']);
        expect(ids(heard, ConduitEvents.turnFinished), isEmpty);
        // A window that opens the chat now hears which column is over.
        final late = <EventEnvelope>[];
        events.attach('late', late.add);
        subscribeWindow(events, turns, 'late', [chat.id]);
        expect(ids(late, ConduitEvents.turnStarted), ['slot-0']);
        expect(ids(late, ConduitEvents.turnDelta), ['slot-$other']);
        expect(ids(late, ConduitEvents.turnCompleted), ['slot-$shown']);
        heard.removeWhere((e) => e.event != ConduitEvents.turnCompleted);
        reload(writing: false);
        expect(ids(heard, ConduitEvents.turnFinished), ['slot-0']);
        expect(ids(heard, ConduitEvents.turnBlocks), [
          'slot-$other',
        ], reason: 'nothing more of the column already over');
        expect(turns.isRunning(chat.id), isFalse);
        final ended = heard.where(
          (e) => e.event == ConduitEvents.turnCompleted,
        );
        expect(
          ended.map((e) => e.payload['text']),
          unorderedEquals(['Tree 0', 'Tree 1']),
        );
      },
    );
  }
}
