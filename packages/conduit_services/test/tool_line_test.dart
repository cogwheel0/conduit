@TestOn('vm')
library;

import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show chatMessagesProvider;
import 'package:conduit_core/features/tools/providers/tools_providers.dart'
    show ToolsList, toolsListProvider;
import 'package:conduit_core/models/chat_comparison.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/tool.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show activeConversationProvider;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/window.dart';

const _chatId = 'local:harbour';

/// Whether the server says that the tool wants a sign-in.
var _wants = true;

final class _Tools extends ToolsList {
  static List<Tool> get _all => [
    Tool(id: 'server:mcp:ferry', name: 'Ferry desk', needsSignIn: _wants),
  ];

  @override
  Future<List<Tool>> build() async => _all;

  /// The core asks again as an answer without a tool has ended.
  @override
  Future<bool> refresh() async {
    state = AsyncData(_all);
    return true;
  }

  void show({required bool needsSignIn}) {
    _wants = needsSignIn;
    state = AsyncData(_all);
  }
}

/// The server's line in an answer it gave without a tool, told as that tool's
/// while the person is not signed in to it: in a chat that is read, and in an
/// answer while it is written.
void main() {
  test('the line names the tool, and the sign-in until the person has signed in',
      () async {
    _wants = true;
    final folder = Directory.systemTemp.createTempSync('tool-line');
    addTearDown(() => folder.deleteSync(recursive: true));
    final runtime = await startTestCore(
      folder,
      overrides: [toolsListProvider.overrideWith(_Tools.new)],
    );
    addTearDown(runtime.dispose);
    final container = runtime.container;
    final events = EventBus();
    final heard = <EventEnvelope>[];
    events.attach('window', heard.add);
    final turns = TurnsService(container, events, followsAppChat: true);
    addTearDown(turns.dispose);
    final chats = ChatsService(
      container,
      events: events,
      temporary: turns.temporary,
    )..turns = turns;
    addTearDown(chats.dispose);

    final tools = container.read(toolsListProvider.notifier) as _Tools;
    await container.read(toolsListProvider.future);
    await pumpEventQueue();
    final now = DateTime.utc(2026);
    ChatMessage answer({required bool writing}) => ChatMessage(
      id: 'a1',
      role: 'assistant',
      timestamp: now,
      content: 'It leaves at six.',
      isStreaming: writing,
      model: 'harbor-model',
      metadata: const {'parentId': 'q1'},
      statusHistory: const [
        ChatStatusUpdate(
          action: 'tool_connection',
          description: "Failed to connect to MCP server 'ferry'",
          done: true,
        ),
        ChatStatusUpdate(
          action: 'tool_connection',
          description: "Failed to connect to MCP server 'lamp'",
          done: true,
        ),
      ],
    );
    final question = ChatMessage(
      id: 'q1',
      role: 'user',
      timestamp: now,
      content: 'When does the ferry leave?',
    );
    container
        .read(activeConversationProvider.notifier)
        .set(
          Conversation(
            // Without an account, only a chat of the device stays open.
            id: _chatId,
            metadata: const {'backend': 'direct'},
            title: 'Ferry',
            createdAt: now,
            updatedAt: now,
            messages: [question],
          ),
        );
    subscribeWindow(events, turns, 'window', [_chatId]);
    final messages = container.read(chatMessagesProvider.notifier);

    List<String?> lines(List<MessageBlockDto> blocks) => [
      for (final block in blocks)
        for (final line in block.statuses ?? const <MessageStatusDto>[])
          switch (line.phrase) {
            StatusPhrase.toolLeftOut => line.tool,
            StatusPhrase.sentWithoutTool => 'without ${line.tool}',
            _ => null,
          },
    ];
    Future<List<String?>> read() async =>
        lines((await chats.get(_chatId))!.messages.last.blocks);
    const told = 'Ferry desk';
    const without = 'without Ferry desk';
    const String? plain = null;

    tools.show(needsSignIn: true);
    messages.setMessages([question, answer(writing: true)]);
    messages.setMessages([question, answer(writing: false)]);
    final written = TurnBlocks.fromJson(
      heard.lastWhere((e) => e.event == ConduitEvents.turnBlocks).payload,
    );
    check(lines(written.blocks)).deepEquals([told, plain]);
    List<Object?> changed() => [
      for (final event in heard)
        if (event.event == ConduitEvents.chatsChanged) event.payload['chatId'],
    ];
    check(await read()).deepEquals([told, plain]);
    heard.clear();
    tools.show(needsSignIn: true);
    check(changed()).isEmpty();
    // Signed in: what is still true, and the windows read their chats anew.
    tools.show(needsSignIn: false);
    check(changed()).deepEquals([null]);
    check(await read()).deepEquals([without, plain]);
    // The tool can be out of reach for somebody signed in: the server's words.
    messages.setMessages([
      question,
      answer(writing: false).copyWith(id: 'a2'),
    ]);
    check(await read()).deepEquals([plain, plain]);
    messages.setMessages([question, answer(writing: false)]);
    // And once a sign-in is over.
    heard.clear();
    tools.show(needsSignIn: true);
    check(changed()).deepEquals([null]);
    check(await read()).deepEquals([told, plain]);

    // A column that is over, beside one that is still written.
    ChatMessage column(int slot, {required bool writing}) =>
        answer(writing: writing).copyWith(
          id: 'slot-$slot',
          metadata: {'parentId': 'q1', kMessageModelIdxMetadataKey: slot},
        );
    for (final over in [0, 1]) {
      messages.setMessages([question]);
      messages.setMessages([
        question,
        for (final slot in [0, 1]) column(slot, writing: true),
      ]);
      messages.setMessages([
        question,
        for (final slot in [0, 1]) column(slot, writing: slot != over),
      ]);
      Map<String, List<String?>> columns(List<EventEnvelope> to) => {
        for (final event in to)
          if (event.event == ConduitEvents.turnBlocks)
            TurnBlocks.fromJson(event.payload).messageId: lines(
              TurnBlocks.fromJson(event.payload).blocks,
            ),
      };
      check(columns(heard)['slot-$over']).isNotNull().deepEquals([told, plain]);
      Map<String, List<String?>> inALaterWindow() {
        final late = <EventEnvelope>[];
        events.attach('late', late.add);
        subscribeWindow(events, turns, 'late', [_chatId]);
        events.detach('late');
        return columns(late);
      }

      check(inALaterWindow()).deepEquals({
        'slot-0': [told, plain],
        'slot-1': [told, plain],
      });
      heard.clear();
      tools.show(needsSignIn: false);
      check(columns(heard)['slot-$over'])
          .isNotNull()
          .deepEquals([without, plain]);
      check(inALaterWindow()).deepEquals({
        'slot-0': [without, plain],
        'slot-1': [without, plain],
      });
      tools.show(needsSignIn: true);
      check(columns(heard)['slot-$over']).isNotNull().deepEquals([told, plain]);
      messages.setMessages([
        question,
        for (final slot in [0, 1]) column(slot, writing: false),
      ]);
      heard.clear();
    }
  });
}
