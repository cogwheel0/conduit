import 'package:conduit_protocol/conduit_protocol.dart';

/// The samples of a chat's messages, spread into `protocolFixtures` where
/// they have always stood.
final Map<String, Object> messageFixtures = <String, Object>{
  'chatMessageAnswerParts': const ChatMessageDto(
    id: 'msg-a3',
    role: 'assistant',
    content: 'There are 12 markers.',
    timestampMs: 1758412800000,
    parentId: 'msg-a2',
    answerParts: <String>['msg-a1', 'msg-a2', 'msg-a3'],
    regenerateFrom: 'msg-a2',
  ),
  'chatMessageServerWritten': const ChatMessageDto(
    id: 'msg-s1',
    role: 'user',
    content: '[ASYNC SUBAGENT COMPLETE - deleg_ab12cd34]',
    timestampMs: 1758412800000,
    parentId: 'msg-a1',
    serverWritten: ServerWrittenKind.subagent,
    serverRows: <ServerWrittenRowDto>[
      ServerWrittenRowDto(
        kind: ServerWrittenKind.subagent,
        outcome: SubAgentOutcome.finished,
        title: 'Count markers',
        duration: '12.3s',
        body: 'There are 12 markers.',
        chatId: 'chat-deleg_ab12cd34',
      ),
      ServerWrittenRowDto(
        kind: ServerWrittenKind.timer,
        body: 'Check the tide gauge.',
      ),
      ServerWrittenRowDto(
        kind: ServerWrittenKind.process,
        outcome: SubAgentOutcome.failed,
        title: 'make test',
        exitCode: 2,
        body: '1 test failed.',
      ),
      ServerWrittenRowDto(
        kind: ServerWrittenKind.process,
        outcome: SubAgentOutcome.lost,
        title: 'tail -f build.log',
      ),
    ],
  ),
  // One the server wrote that no row reads: the mark alone says so.
  'chatTreeNodeServerWritten': const ChatTreeNode(
    id: 'msg-s1',
    parentId: 'msg-2',
    role: 'user',
    preview: '[ASYNC SUBAGENT COMPLETE - deleg_ab12cd34]',
    timestampMs: 1758412800000,
    serverWritten: ServerWrittenKind.subagent,
  ),
  'serverWrittenRowDto': const ServerWrittenRowDto(
    kind: ServerWrittenKind.message,
    title: 'Tide planning',
    body: 'The ferry leaves at nine.',
  ),
  'chatMessage': const ChatMessageDto(
    id: 'msg-1',
    role: 'assistant',
    content: 'The outbox drains oldest-first.',
    timestampMs: 1758412800000,
    model: 'gpt-4o',
    modelName: 'GPT-4o',
    answerParts: <String>['msg-0', 'msg-1'],
    streaming: true,
    hidden: true,
    contextSummary: 'The crew agreed on the north berth.',
    sources: <ChatSourceDto>[
      ChatSourceDto(
        label: 'Sync design notes',
        url: 'https://example.com/sync',
      ),
    ],
    usage: ChatUsageDto(generationTokens: 7, totalSeconds: 0.5),
    rating: 1,
    queued: QueuedCompletionDto(offline: true),
    blocks: <MessageBlockDto>[
      MessageBlockDto(
        kind: MessageBlockKind.text,
        markdown: 'The outbox drains oldest-first.',
      ),
      MessageBlockDto(
        kind: MessageBlockKind.sources,
        sources: <ChatSourceDto>[
          ChatSourceDto(
            label: 'Sync design notes',
            url: 'https://example.com/sync',
          ),
        ],
      ),
    ],
  ),
  'messageBlockFailure': const MessageBlockDto(
    kind: MessageBlockKind.error,
    error: 'Ollama has a problem right now. Try again later.',
    type: 'failure.serverProblem',
    errorName: 'Home Ollama',
    serverWords: 'The model is still loading.',
  ),
  'messageBlockFileRefused': const MessageBlockDto(
    kind: MessageBlockKind.error,
    error: 'tides.pdf is larger than 8 MB. Attach a smaller file.',
    type: 'fileTooLarge',
    errorName: 'tides.pdf',
    errorLimit: 8,
  ),
};
