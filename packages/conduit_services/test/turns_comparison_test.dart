@TestOn('vm')
library;

import 'dart:io';

import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show chatMessagesProvider;
import 'package:conduit_core/models/chat_comparison.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show activeConversationProvider, openWebUiAuthSessionEpochProvider;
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
        // The whole text of the one over too, before its end.
        expect(ids(late, ConduitEvents.turnDelta), ['slot-0', 'slot-1']);
        expect(
          late
              .firstWhere((e) => e.event == ConduitEvents.turnStarted)
              .payload['over'],
          ['slot-$shown'],
        );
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

  /// A comparison of two columns in the app's open chat, still being written:
  /// what a window hears of it, and its first answer.
  Future<
    ({
      TurnsService turns,
      CoreRuntime runtime,
      void Function(String window, void Function(EventEnvelope) hears) follow,
      List<EventEnvelope> heard,
      void Function(ChatMessage first, ChatMessage second) show,
      ChatMessage Function(int slot) answer,
    })
  >
  comparing({bool followed = true, bool onDevice = false}) async {
    final dir = Directory.systemTemp.createTempSync('comparison');
    addTearDown(() => dir.delete(recursive: true));
    final runtime = await startTestCore(dir);
    addTearDown(runtime.dispose);
    final events = EventBus();
    final heard = <EventEnvelope>[];
    events.attach('window', heard.add);
    final turns = TurnsService(runtime.container, events, followsAppChat: true);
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
      metadata: {'parentId': question.id, kMessageModelIdxMetadataKey: slot},
    );
    final app = runtime.container;
    app
        .read(activeConversationProvider.notifier)
        .set(
          Conversation(
            id: 'wood',
            title: 'Garden',
            createdAt: now,
            updatedAt: now,
            messages: [question],
            // The core lets go of an account's chat with nobody signed in.
            metadata: {if (onDevice) 'backend': 'direct'},
          ),
        );
    if (followed) subscribeWindow(events, turns, 'window', ['wood']);
    void show(ChatMessage first, ChatMessage second) => app
        .read(chatMessagesProvider.notifier)
        .setMessages([question, first, second]);
    show(answer(0), answer(1));
    if (followed) expect(turns.isRunning('wood'), isTrue);
    return (
      follow: (String window, void Function(EventEnvelope) hears) {
        if (window != 'window') events.attach(window, hears);
        subscribeWindow(events, turns, window, ['wood']);
      },
      turns: turns,
      runtime: runtime,
      heard: heard,
      show: show,
      answer: answer,
    );
  }

  List<Object?> told(List<EventEnvelope> heard, String event, String field) => [
    for (final e in heard)
      if (e.event == event) e.payload[field],
  ];

  for (final streams in [true, false]) {
    test('a first column that waits on a saved tool prompt is not over: its '
        'answer goes on once the prompt is answered'
        '${streams ? '' : ', though not marked as being written'}', () async {
      final c = await comparing();
      const call = <String, dynamic>{
        'type': 'function_call',
        'call_id': 'call-dust',
        'name': 'dust_shelf',
        'arguments': '{}',
        'status': 'pending',
      };
      c.show(
        c.answer(0).copyWith(isStreaming: false, output: [call]),
        c.answer(1),
      );
      expect(told(c.heard, ConduitEvents.turnCompleted, 'messageId'), isEmpty);

      // Approved: the same message is written on, beside the other column.
      final approved = <String, dynamic>{
        ...call,
        'status': 'queued',
        'approved': true,
      };
      final resumed = c
          .answer(0)
          .copyWith(isStreaming: streams, output: [approved]);
      c.show(resumed, c.answer(1));
      expect(told(c.heard, ConduitEvents.turnCompleted, 'messageId'), isEmpty);
      // The other one ending does not end the turn under it.
      c.show(resumed, c.answer(1).copyWith(isStreaming: false));
      expect(told(c.heard, ConduitEvents.turnCompleted, 'messageId'), [
        'slot-1',
      ]);
      expect(c.turns.isRunning('wood'), isTrue);

      final whole = resumed.copyWith(
        isStreaming: false,
        content: 'Part, and the shelf is dusted.',
        output: [
          approved,
          const <String, dynamic>{
            'type': 'function_call_output',
            'call_id': 'call-dust',
          },
        ],
      );
      c.show(whole, c.answer(1).copyWith(isStreaming: false));
      expect(told(c.heard, ConduitEvents.turnCompleted, 'messageId'), [
        'slot-1',
        'slot-0',
      ]);
      expect(
        told(c.heard, ConduitEvents.turnCompleted, 'text').last,
        'Part, and the shelf is dusted.',
      );
      expect(c.turns.isRunning('wood'), isFalse);
    });
  }

  const open = <String, dynamic>{
    'type': 'function_call',
    'call_id': 'call-dust',
    'name': 'dust_shelf',
    'arguments': '{}',
    'status': 'requires_approval',
  };

  test(
    'any column that waits on a tool keeps the turn, and Stop ends it',
    () async {
      final c = await comparing(onDevice: true);
      c.show(
        c.answer(0).copyWith(isStreaming: false),
        c.answer(1).copyWith(isStreaming: false, output: [open]),
      );
      expect(told(c.heard, ConduitEvents.turnCompleted, 'messageId'), [
        'slot-0',
      ]);
      expect(told(c.heard, ConduitEvents.turnFinished, 'messageId'), isEmpty);
      await c.turns.stop('wood');
      expect(told(c.heard, ConduitEvents.turnFinished, 'messageId'), [
        'slot-0',
      ]);
      expect(c.turns.isRunning('wood'), isFalse);
    },
  );

  test('Stop on a column that waits on a tool ends that column', () async {
    final c = await comparing(onDevice: true);
    c.show(
      c.answer(0),
      c.answer(1).copyWith(isStreaming: false, output: [open]),
    );
    expect(told(c.heard, ConduitEvents.turnCompleted, 'messageId'), isEmpty);
    expect(await c.turns.stopAnswer('wood', 'slot-1'), isTrue);
    expect(told(c.heard, ConduitEvents.turnCompleted, 'messageId'), ['slot-1']);
    expect(c.turns.isRunning('wood'), isTrue);
  });

  // What Open WebUI's own stop leaves, with no result beside it.
  for (final status in ['rejected', 'incomplete']) {
    test('a column whose tool call was left $status is over', () async {
      final c = await comparing();
      c.show(
        c
            .answer(0)
            .copyWith(
              isStreaming: false,
              output: [
                {...open, 'status': status},
              ],
            ),
        c.answer(1),
      );
      expect(told(c.heard, ConduitEvents.turnCompleted, 'messageId'), [
        'slot-0',
      ]);
    });
  }

  test(
    'a first column\'s token counts that come after its end are told',
    () async {
      final c = await comparing();
      final over = c.answer(0).copyWith(isStreaming: false);
      c.show(over, c.answer(1));
      c.show(over.copyWith(usage: {'total_tokens': 7}), c.answer(1));
      // Read again with the same counts: nothing new.
      c.show(over.copyWith(usage: {'total_tokens': 7}), c.answer(1));
      expect(told(c.heard, ConduitEvents.turnCompleted, 'usage'), [
        null,
        {'total_tokens': 7},
      ]);
    },
  );

  test(
    'a window that comes after a comparison hears how each column ended',
    () async {
      final c = await comparing();
      c.show(
        c.answer(0).copyWith(isStreaming: false, content: 'Tree 0'),
        c.answer(1).copyWith(isStreaming: false, content: 'Tree 1'),
      );
      expect(c.turns.isRunning('wood'), isFalse);
      final late = <EventEnvelope>[];
      c.follow('late', late.add);
      expect(told(late, ConduitEvents.turnCompleted, 'text'), [
        'Tree 1',
        'Tree 0',
      ]);
    },
  );

  test('a first column whose text or error comes after its end is told again, '
      'and the turn ends by its message', () async {
    final c = await comparing();
    final over = c.answer(0).copyWith(isStreaming: false, content: '');
    c.show(over, c.answer(1));
    expect(told(c.heard, ConduitEvents.turnCompleted, 'text'), ['']);
    // The same message read again says nothing new.
    c.show(over.copyWith(), c.answer(1));
    expect(told(c.heard, ConduitEvents.turnCompleted, 'text'), ['']);

    final recovered = over.copyWith(content: 'Tree 0');
    c.show(recovered, c.answer(1));
    expect(told(c.heard, ConduitEvents.turnCompleted, 'text'), ['', 'Tree 0']);

    final failed = recovered.copyWith(
      error: const ChatMessageError(content: 'The model is busy.'),
    );
    c.show(failed, c.answer(1));
    expect(told(c.heard, ConduitEvents.turnFailed, 'partialText'), ['Tree 0']);

    // A window that comes now has the whole text before the failure, which
    // names it only where the window holds none.
    final late = <EventEnvelope>[];
    c.follow('late', late.add);
    final own = [
      for (final e in late)
        if (e.payload['messageId'] == 'slot-0') e,
    ];
    expect(own.map((e) => e.event), [
      ConduitEvents.turnStarted,
      ConduitEvents.turnDelta,
      ConduitEvents.turnBlocks,
      ConduitEvents.turnFailed,
    ]);
    expect(own[1].payload['text'], 'Tree 0');

    c.show(failed, c.answer(1).copyWith(isStreaming: false));
    expect(told(c.heard, ConduitEvents.turnFinished, 'ok'), [false]);
    expect(told(c.heard, ConduitEvents.turnFailed, 'messageId'), ['slot-0']);
  });

  test('the first window to follow a comparison hears the end of a column '
      'already over once', () async {
    final c = await comparing(followed: false);
    c.show(
      c.answer(0).copyWith(isStreaming: false, content: 'Tree 0'),
      c.answer(1),
    );
    c.follow('window', (_) {});
    expect(told(c.heard, ConduitEvents.turnCompleted, 'messageId'), ['slot-0']);
    // It did not wait for that one, and is told so with the start.
    expect(told(c.heard, ConduitEvents.turnStarted, 'over'), [
      ['slot-0'],
    ]);
  });

  test('an account change tells the end of every column still being written, '
      'and of none twice', () async {
    final c = await comparing();
    c.show(
      c.answer(0).copyWith(isStreaming: false, content: 'Tree 0'),
      c.answer(1),
    );
    expect(told(c.heard, ConduitEvents.turnCompleted, 'messageId'), ['slot-0']);
    final app = c.runtime.container;
    app.invalidate(openWebUiAuthSessionEpochProvider);
    app.read(openWebUiAuthSessionEpochProvider);
    await pumpEventQueue();
    expect(told(c.heard, ConduitEvents.turnFailed, 'messageId'), ['slot-1']);
    expect(told(c.heard, ConduitEvents.turnFinished, 'messageId'), ['slot-0']);
  });
}
