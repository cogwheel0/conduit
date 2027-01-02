import 'dart:convert';
import 'dart:io';

import 'package:conduit_core/features/chat/views/assistant_message_blocks.dart';
import 'package:conduit_core/features/chat/views/chat_status_display.dart';
import 'package:conduit_core/features/direct_connections/services/direct_left_out_attachments.dart'
    show kAttachmentsLeftOutAction;
import 'package:conduit_core/features/hermes/models/hermes_error_surface.dart';
import 'package:conduit_core/features/hermes/models/hermes_inline_diff.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/services/openwebui_response_stream.dart';
import 'package:conduit_core/services/structured_output.dart';
import 'package:conduit_core/services/structured_output_renderer.dart';
import 'package:conduit_core/utils/openwebui_source_parser.dart';
import 'package:conduit_markdown/conduit_markdown.dart';
import 'package:test/test.dart';

/// The display blocks an assistant answer turns into for a plain markdown
/// renderer: what the mobile app draws, in its order, and the same frame by
/// frame while it streams.
void main() {
  const reasoning =
      '<details type="reasoning" done="true" duration="4">\n'
      '<summary>Thought for 4 seconds</summary>\n'
      'The reader wants tide times, which cost \$0 to look up.\n'
      '</details>';
  const toolCall =
      '<details type="tool_calls" done="true" id="call_t1" name="tide_table" '
      'arguments="{&quot;harbour&quot;:&quot;Port Wren&quot;}" '
      'result="&quot;High water 06:12&quot;">\n'
      '<summary>Tool Executed</summary>\n'
      '</details>';
  const answer =
      'High water is at 06:12 [1], and the range is \$h = 2.4\$ m [2]. '
      'A chart costs \$5.';

  ChatMessage mixed({bool streaming = false, String? content}) => ChatMessage(
    id: 'msg-a1',
    role: 'assistant',
    content: content ?? '$reasoning\n\n$toolCall\n\n$answer',
    timestamp: DateTime.utc(2026, 11, 8),
    isStreaming: streaming,
    files: const <Map<String, dynamic>>[
      {
        'type': 'image',
        'id': 'file-chart',
        'url': '/api/v1/files/file-chart/content',
        'name': 'chart.png',
      },
    ],
    output: const <Map<String, dynamic>>[
      {
        'type': 'function_call',
        'call_id': 'show-1',
        'name': 'display_file',
        'arguments': '{}',
      },
      {
        'type': 'function_call_output',
        'call_id': 'show-1',
        'output':
            '{"type":"file","exists":true,"source":"open_webui",'
            '"path":"/api/v1/files/file-notes/content","name":"notes.pdf",'
            '"content_type":"application/pdf"}',
      },
    ],
    statusHistory: <ChatStatusUpdate>[
      const ChatStatusUpdate(
        action: 'web_search_queries_generated',
        queries: <String>['port wren tides', ' port wren tides '],
        done: true,
      ),
      const ChatStatusUpdate(
        action: 'sources_retrieved',
        count: 2,
        urls: <String>['https://example.com/tides'],
        items: <ChatStatusItem>[
          ChatStatusItem(title: 'Tide basics', link: 'https://example.org/a'),
        ],
        done: true,
      ),
      const ChatStatusUpdate(description: 'Hidden', hidden: true, done: true),
      // A file a tool changed, as Hermes reports it.
      ChatStatusUpdate(
        description: 'Edited',
        hidden: true,
        done: true,
        items: [
          hermesInlineDiffItem(
            'a/demo/chart.py → b/demo/chart.py\n'
            '@@ -1 +1 @@\n'
            '-plot()\n'
            '+plot(tides)\n',
          ),
        ],
      ),
    ],
    codeExecutions: const <ChatCodeExecution>[
      ChatCodeExecution(
        id: 'exec-1',
        name: 'chart.py',
        language: 'python',
        code: 'plot(tides)',
        result: ChatCodeExecutionResult(output: 'saved'),
      ),
      ChatCodeExecution(id: 'exec-2', code: 'pending()'),
    ],
    sources: const <ChatSourceReference>[
      ChatSourceReference(id: 's1', title: 'Tide tables'),
      ChatSourceReference(id: 's2', title: 'Harbour notes'),
    ],
    followUps: const <String>[
      ' Why two tides? ',
      '',
      'Show a chart',
      'More',
      'x',
    ],
    error: const ChatMessageError(content: 'The search quota ran out.'),
  );

  String kinds(List<AssistantBlock> blocks) => [
    for (final block in blocks)
      switch (block) {
        AssistantFilesBlock() => 'files',
        AssistantEmbedsBlock() => 'embeds',
        AssistantStatusBlock() => 'status',
        AssistantMarkdownBlock(:final block) => block.kind.name,
        AssistantArtifactsBlock() => 'artifacts',
        AssistantMadeItemsBlock() => 'items',
        AssistantHermesShownBlock() => 'hermesShown',
        AssistantErrorBlock() => 'error',
        AssistantCodeExecutionBlock() => 'codeExecution',
        AssistantChangedFilesBlock() => 'changedFiles',
        AssistantSourcesBlock() => 'sources',
        AssistantFollowUpsBlock() => 'followUps',
        AssistantCompactionBlock(:final stage) => 'compaction:${stage.name}',
        AssistantPluginDrawingBlock() => 'pluginDrawing',
      },
  ].join(' ');

  group('a Hermes answer', () {
    ChatMessage hermes() => ChatMessage(
      id: 'h1',
      role: 'assistant',
      content: 'I edited the notes.',
      timestamp: DateTime.utc(2026, 11, 11),
      statusHistory: [
        ChatStatusUpdate(
          action: 'tool',
          done: true,
          items: [
            hermesInlineDiffItem(
              'a/demo/notes.md → b/demo/notes.md\n'
              '@@ -1,2 +1,2 @@\n'
              ' Line one\n'
              '-Line two\n'
              '+Line two, edited\n',
            ),
          ],
        ),
      ],
      error: const ChatMessageError(content: 'Rate limit exceeded'),
      metadata: {
        kHermesErrorSurfaceMeta: {
          ...const HermesErrorSurface(
            layer: HermesErrorLayer.provider,
            code: 'rate_limit',
            retryable: true,
          ).toJson(),
          'error': 'Rate limit exceeded',
        },
      },
    );

    test('lists the files its tools changed', () {
      final blocks = assistantMessageBlocks(hermes(), streaming: false);
      final changed = blocks.whereType<AssistantChangedFilesBlock>().single;
      expect(changed.files.single.path, 'demo/notes.md');
      expect(
        (changed.files.single.added, changed.files.single.removed),
        (1, 1),
      );
    });

    test('carries the failure as Hermes classified it', () {
      final error = assistantMessageBlocks(
        hermes(),
        streaming: false,
      ).whereType<AssistantErrorBlock>().single;
      expect(error.hermes?.code, 'rate_limit');
      expect(error.hermes?.kind, HermesErrorKind.rateLimit);
    });

    test('an earlier version keeps neither', () {
      final message = hermes();
      final blocks = assistantVersionBlocks(
        ChatMessageVersion(
          id: 'v1',
          content: message.content,
          timestamp: message.timestamp,
          error: message.error,
        ),
      );
      expect(blocks.whereType<AssistantChangedFilesBlock>(), isEmpty);
      expect(blocks.whereType<AssistantErrorBlock>().single.hermes, isNull);
    });
  });

  group('a finished answer', () {
    final blocks = assistantMessageBlocks(mixed());

    test('comes out in the mobile app\'s order', () {
      expect(
        kinds(blocks),
        'files status reasoning toolCalls text error codeExecution '
        'codeExecution changedFiles sources followUps',
      );
    });

    test('shows its own files, then the files the model showed', () {
      final files = (blocks[0] as AssistantFilesBlock).files;
      expect(files.map((f) => f['name']), <String>['chart.png', 'notes.pdf']);
    });

    test('groups files as the mobile app shows them: images, videos, rest', () {
      final files =
          (assistantMessageBlocks(
                    ChatMessage(
                      id: 'msg-files',
                      role: 'assistant',
                      content: 'Here they are.',
                      timestamp: DateTime.utc(2026, 11, 8),
                      files: const <Map<String, dynamic>>[
                        {'type': 'file', 'id': 'f1', 'name': 'tides.pdf'},
                        {'type': 'image', 'id': 'f2', 'name': 'chart.png'},
                        {
                          'type': 'file',
                          'id': 'f3',
                          'name': 'swell.mp4',
                          'content_type': 'video/mp4',
                        },
                        {'type': 'file', 'id': 'f4', 'name': 'notes.txt'},
                        {'type': 'image', 'id': 'f5', 'name': 'map.png'},
                      ],
                    ),
                  ).first
                  as AssistantFilesBlock)
              .files;
      expect(files.map((f) => f['name']), <String>[
        'chart.png',
        'map.png',
        'swell.mp4',
        'tides.pdf',
        'notes.txt',
      ]);
    });

    test('reads its status lines as Open WebUI words them', () {
      final status = blocks[1] as AssistantStatusBlock;
      expect(status.pending, isFalse);
      expect(status.toolSummary, isNull);
      expect(status.lines.map((l) => l.description), <String>[
        'Searching',
        'Retrieved 2 sources',
      ]);
      expect(status.lines.first.queries, <String>['port wren tides']);
      expect(status.lines.last.links, const <StatusLink>[
        StatusLink(url: 'https://example.org/a', title: 'Tide basics'),
        StatusLink(url: 'https://example.com/tides'),
      ]);
    });

    test('splits and normalises the content', () {
      final reasoningBlock =
          (blocks[2] as AssistantMarkdownBlock).block as ReasoningMessageBlock;
      expect(reasoningBlock.title.kind, ReasoningTitleKind.thoughtFor);
      expect(reasoningBlock.title.seconds, 4);
      // Reasoning is markdown too: its prose dollar is escaped.
      expect(reasoningBlock.body, contains(r'cost \$0'));

      final tools =
          (blocks[3] as AssistantMarkdownBlock).block as ToolCallsMessageBlock;
      expect(tools.calls.single.name, 'tide_table');
      expect(tools.calls.single.arguments, '{"harbour":"Port Wren"}');
      expect(tools.calls.single.result, '"High water 06:12"');

      final text = (blocks[4] as AssistantMarkdownBlock).block;
      expect(
        (text as TextMessageBlock).markdown,
        r'High water is at 06:12 [1](conduit-cite:1), and the range is '
        r'$h = 2.4$ m [2](conduit-cite:2). A chart costs \$5.',
      );
    });

    test('carries the error, the code executions and the sources', () {
      final error = blocks[5] as AssistantErrorBlock;
      expect(error.text, 'The search quota ran out.');
      expect(error.toolsUnsupported, isFalse);

      final ran = blocks[6] as AssistantCodeExecutionBlock;
      expect(ran.execution.name, 'chart.py');
      expect((ran.done, ran.isError), (true, false));
      final running = blocks[7] as AssistantCodeExecutionBlock;
      expect(running.done, isFalse);

      // Marker n cites sources[n - 1], as the mobile chips do.
      final sources = blocks[9] as AssistantSourcesBlock;
      expect(sources.sources.map((s) => s.title), <String>[
        'Tide tables',
        'Harbour notes',
      ]);
    });

    test('offers at most three trimmed follow-ups', () {
      expect((blocks[10] as AssistantFollowUpsBlock).followUps, <String>[
        'Why two tides?',
        'Show a chart',
        'More',
      ]);
    });
  });

  group('a streaming answer', () {
    test('holds back an unfinished section and waits on follow-ups', () {
      final partial = mixed(
        streaming: true,
        content:
            '$reasoning\n\nHigh water is at 06:12 [1].\n\n'
            '<details type="tool_calls" done="false" id="call_t2" '
            'name="tide_table">',
      );
      // An answer with an error has failed, not streaming; mobile's phase
      // rule.
      expect(kinds(assistantMessageBlocks(partial)), endsWith('followUps'));
      final blocks = assistantMessageBlocks(partial.copyWith(error: null));
      expect(
        kinds(blocks),
        'files status reasoning text codeExecution codeExecution changedFiles '
        'sources',
      );
      final text = (blocks[3] as AssistantMarkdownBlock).block;
      expect(
        (text as TextMessageBlock).markdown,
        'High water is at 06:12 [1](conduit-cite:1).',
      );
    });

    test('what the request left out stands on its own after the timeline', () {
      final shown = assistantMessageBlocks(
        ChatMessage(
          id: 'msg-l',
          role: 'assistant',
          content: '',
          timestamp: DateTime.utc(2026, 11, 8),
          statusHistory: const <ChatStatusUpdate>[
            ChatStatusUpdate(
              action: kAttachmentsLeftOutAction,
              description: 'No heron',
              done: true,
            ),
            ChatStatusUpdate(description: 'Searching', done: false),
          ],
          isStreaming: true,
        ),
      ).cast<AssistantStatusBlock>();
      expect(
        [for (final block in shown) block.lines.single.description],
        ['Searching', 'No heron'],
      );
      expect([for (final block in shown) block.pending], [true, false]);
    });

    test('keeps every status while running, and shimmers on the last', () {
      final message = ChatMessage(
        id: 'msg-s',
        role: 'assistant',
        content: '',
        timestamp: DateTime.utc(2026, 11, 8),
        isStreaming: true,
        statusHistory: const <ChatStatusUpdate>[
          ChatStatusUpdate(description: 'Searching the web', done: false),
        ],
      );
      final running = assistantMessageBlocks(message);
      expect(kinds(running), 'status');
      final status = running.single as AssistantStatusBlock;
      expect(status.pending, isTrue);
      expect(status.lines.single.description, 'Searching the web');

      // Settled with no update done, the last one stays, not shimmering.
      final settled = assistantMessageBlocks(
        message.copyWith(isStreaming: false),
      );
      expect((settled.single as AssistantStatusBlock).pending, isFalse);
    });

    test('groups Hermes tools under one summary', () {
      final message = ChatMessage(
        id: 'msg-h',
        role: 'assistant',
        content: '',
        timestamp: DateTime.utc(2026, 11, 8),
        isStreaming: true,
        statusHistory: const <ChatStatusUpdate>[
          ChatStatusUpdate(action: 'hermes_tool_terminal', done: true),
          ChatStatusUpdate(action: 'hermes_tool_terminal', done: true),
          ChatStatusUpdate(action: 'hermes_tool_web_search', done: false),
        ],
      );
      final status =
          assistantMessageBlocks(message).single as AssistantStatusBlock;
      expect(status.toolSummary, 'terminal (2), web_search');
      expect(status.pending, isTrue);
    });

    test('names an unnamed Hermes tool in the host\'s words', () {
      final message = ChatMessage(
        id: 'msg-h',
        role: 'assistant',
        content: '',
        timestamp: DateTime.utc(2026, 11, 8),
        isStreaming: true,
        statusHistory: const <ChatStatusUpdate>[
          ChatStatusUpdate(action: 'hermes_tool_terminal', done: true),
          ChatStatusUpdate(action: 'hermes_tool_opaque', done: true),
        ],
      );
      final status =
          assistantMessageBlocks(message, unnamedTool: 'Werkzeug').single
              as AssistantStatusBlock;
      expect(status.toolSummary, contains('Werkzeug'));
      expect(status.toolSummary, isNot(contains('tool')));
    });
  });

  test('a compaction the server ran shows in its place among the content, '
      'as the web client shows it', () {
    Map<String, dynamic> compaction(Object? status, [Object? summary]) => {
      'type': 'open_webui:context_compaction',
      'id': 'cc',
      'status': ?status,
      'summary': ?summary,
    };
    final call = <String, dynamic>{
      'type': 'function_call',
      'id': 'c1',
      'call_id': 'c1',
      'name': 'tide_clock',
      'arguments': '{}',
      'status': 'completed',
    };
    final result = <String, dynamic>{
      'type': 'function_call_output',
      'call_id': 'c1',
      'output': [
        {'type': 'input_text', 'text': '06:12'},
      ],
    };
    Map<String, dynamic> text(String words) => {
      'type': 'message',
      'id': 'm-$words',
      'role': 'assistant',
      'content': [
        {'type': 'output_text', 'text': words},
      ],
    };
    // (output, streaming, the blocks, and the summary of the compaction)
    final cases = <String, (List<Map<String, dynamic>>, bool, String, String?)>{
      'inside a tool loop, done, with its summary': (
        [
          call,
          result,
          compaction('completed', 'Earlier, in short.'),
          text('Both agree.'),
        ],
        false,
        'toolCalls compaction:done text',
        'Earlier, in short.',
      ),
      'before the answer, failed': (
        [compaction('failed'), text('Kept it all.')],
        false,
        'compaction:failed text',
        '',
      ),
      'running while the answer is written': (
        [compaction('in_progress')],
        true,
        'compaction:running',
        '',
      ),
      'running on a finished answer: hidden, as on the web': (
        [compaction('in_progress'), text('Stopped.')],
        false,
        'text',
        null,
      ),
      'an unknown status reads as done': (
        [compaction('whatever', 'S.'), text('Go.')],
        false,
        'compaction:done text',
        'S.',
      ),
      'a summary that is not text is none': (
        [
          compaction('completed', {'x': 1}),
          text('Go.'),
        ],
        false,
        'compaction:done text',
        '',
      ),
    };
    for (final MapEntry(key: name, value: (output, streaming, shown, summary))
        in cases.entries) {
      final message = ChatMessage(
        id: 'msg-cc',
        role: 'assistant',
        content: renderStructuredOutputBlocks(
          parseOpenWebUIStructuredOutput(output),
        ),
        timestamp: DateTime.utc(2026, 12, 5),
        isStreaming: streaming,
        output: output,
      );
      final blocks = assistantMessageBlocks(message, streaming: streaming);
      expect(kinds(blocks), shown, reason: name);
      final compactions = blocks.whereType<AssistantCompactionBlock>();
      expect(compactions.singleOrNull?.summary, summary, reason: name);
    }

    // Content that is not what the output renders is left as it is.
    final other = ChatMessage(
      id: 'msg-cc2',
      role: 'assistant',
      content: 'Read another way.',
      timestamp: DateTime.utc(2026, 12, 5),
      output: [compaction('failed'), text('Kept it all.')],
    );
    expect(kinds(assistantMessageBlocks(other)), 'text');

    // While the answer is written, its text runs ahead of the output copied
    // onto the message (a text delta is not a structural event): the
    // compaction stays in place and the new words go after it. Content
    // that is not what the output renders is still drawn as it is.
    final copied = [
      call,
      result,
      compaction('completed', 'Earlier, in short.'),
      text('Both'),
    ];
    final ahead = applyOpenWebUIResponseStreamEvent(copied, {
      'type': 'response.output_text.delta',
      'item_id': 'm-Both',
      'delta': ' clocks agree.',
    });
    ChatMessage writing(String content, {bool streaming = true}) => ChatMessage(
      id: 'msg-cc3',
      role: 'assistant',
      content: content,
      timestamp: DateTime.utc(2026, 12, 5),
      isStreaming: streaming,
      output: copied,
    );
    final shown = renderStructuredOutputBlocks(
      parseOpenWebUIStructuredOutput(ahead),
    );
    final live = assistantMessageBlocks(writing(shown), streaming: true);
    expect(kinds(live), 'toolCalls compaction:done text');
    expect(
      ((live.last as AssistantMarkdownBlock).block as TextMessageBlock)
          .markdown,
      'Both clocks agree.',
    );
    expect(
      kinds(assistantMessageBlocks(writing(shown, streaming: false))),
      'toolCalls text',
    );
    expect(
      kinds(assistantMessageBlocks(writing('Edited here.'), streaming: true)),
      'text',
    );
  });

  test('a link by reference gets its address once the definition arrives, in '
      'a block that was closed before', () {
    final live = StreamingContentBlocks();
    String shown(String content, {bool streaming = true}) => live
        .blocks(content, sourceNumbers: const [], streaming: streaming)
        .whereType<TextMessageBlock>()
        .map((block) => block.markdown)
        .join('\n\n');
    const answer = 'See [the table][t].\n\nMore words.\n\nThe end.\n\n';
    expect(shown(answer), startsWith('See [the table][t].'));
    for (final streaming in [true, false]) {
      expect(
        shown('$answer[t]: https://a.example/table\n', streaming: streaming),
        'See [the table](https://a.example/table).\n\nMore words.\n\nThe end.',
      );
    }
  });

  test('a streaming answer with a compaction re-reads only the text after '
      'it, frame by frame', () {
    final output = <Map<String, dynamic>>[
      {
        'type': 'message',
        'id': 'm1',
        'role': 'assistant',
        'content': [
          {'type': 'output_text', 'text': 'First, the tides.'},
        ],
      },
      {
        'type': 'open_webui:context_compaction',
        'id': 'cc',
        'status': 'completed',
        'summary': 'Tides, in short.',
      },
      {
        'type': 'message',
        'id': 'm2',
        'role': 'assistant',
        'content': [
          {'type': 'output_text', 'text': 'Then the ferry.'},
        ],
      },
    ];
    final rendered = renderStructuredOutputBlocks(
      parseOpenWebUIStructuredOutput(output),
    );
    final live = StreamingContentBlocks();
    List<AssistantBlock> frame(String more) => assistantMessageBlocks(
      ChatMessage(
        id: 'msg-cc4',
        role: 'assistant',
        content: '$rendered$more',
        timestamp: DateTime.utc(2026, 12, 5),
        isStreaming: true,
        output: output,
      ),
      streaming: true,
      live: live,
    );
    final first = frame(' It leaves at nine.\n\nIt is late.\n\nAnd');
    final second = frame(' It leaves at nine.\n\nIt is late.\n\nAnd then.');
    expect(kinds(second), 'text compaction:done text');
    // The text before the compaction was read once, and kept.
    expect(identical(first.first, second.first), isTrue);
    // The text after it is read on as it grows, from where it closed.
    expect(live.closedLength, greaterThan(0));
  });

  test('an answer drawn as text is cut at its compactions, also while the '
      'text is a frame behind the output', () {
    Map<String, dynamic> text(String words) => {
      'type': 'message',
      'id': 'm-$words',
      'role': 'assistant',
      'content': [
        {'type': 'output_text', 'text': words},
      ],
    };
    Map<String, dynamic> compaction(String status, [String? summary]) => {
      'type': 'open_webui:context_compaction',
      'id': 'cc',
      'status': status,
      'summary': ?summary,
    };
    String render(List<Map<String, dynamic>> output) =>
        renderStructuredOutputBlocks(parseOpenWebUIStructuredOutput(output));
    final compactions = AnswerCompactions();
    List<String> pieces(
      String content,
      List<Map<String, dynamic>>? output, {
      bool streaming = true,
    }) => [
      for (final piece in compactions.piecesOf(
        content,
        output,
        streaming: streaming,
      ))
        piece.text?.trim() ??
            '${piece.compaction!.stage.name}:${piece.compaction!.summary}',
    ];

    final running = [text('Tides first.'), compaction('in_progress')];
    final done = [text('Tides first.'), compaction('completed', 'In short.')];
    final more = [...done, text('Then the ferry.')];
    expect(pieces(render(running), running), ['Tides first.', 'running:']);
    expect(pieces(render(done), done), ['Tides first.', 'done:In short.']);
    // The output has the next words, the page's text not yet.
    expect(pieces(render(done), more), ['Tides first.', 'done:In short.']);
    expect(pieces('${render(more)} At', more), [
      'Tides first.',
      'done:In short.',
      'Then the ferry. At',
    ]);
    expect(pieces(render(more), more, streaming: false), [
      'Tides first.',
      'done:In short.',
      'Then the ferry.',
    ]);
    // Stopped while it ran: the web client hides it too.
    expect(pieces(render(running), running, streaming: false), [
      'Tides first.',
    ]);
    expect(pieces('Edited here.', more, streaming: false), ['Edited here.']);
    // The answer has no output any more: nothing of it is kept.
    expect(pieces(render(done), done), ['Tides first.', 'done:In short.']);
    expect(pieces(render(done), null), ['Tides first.']);
    expect(pieces('Plain.', null), ['Plain.']);
    expect(pieces(' ', null), isEmpty);
  });

  test('an earlier version shows its own parts and no status', () {
    final version = ChatMessageVersion(
      id: 'msg-v0',
      content: 'An older answer [1].',
      timestamp: DateTime.utc(2026, 11, 7),
      sources: const <ChatSourceReference>[ChatSourceReference(id: 's1')],
      followUps: const <String>['Again?'],
    );
    final blocks = assistantVersionBlocks(version);
    expect(kinds(blocks), 'text sources followUps');
    expect(
      ((blocks.first as AssistantMarkdownBlock).block as TextMessageBlock)
          .markdown,
      'An older answer [1](conduit-cite:1).',
    );
  });

  test('a citation past the sources stays text, as on mobile', () {
    final message = ChatMessage(
      id: 'msg-c',
      role: 'assistant',
      content: 'One [1], two [2].',
      timestamp: DateTime.utc(2026, 11, 8),
      sources: const <ChatSourceReference>[ChatSourceReference(id: 's1')],
    );
    final text =
        (assistantMessageBlocks(message).first as AssistantMarkdownBlock).block
            as TextMessageBlock;
    expect(text.markdown, 'One [1](conduit-cite:1), two [2].');
  });

  test('a citation links the source Open WebUI numbered it by', () {
    // Open WebUI 0.13.5 numbers sources across the chat; `conduit-cite:`
    // names a source by its place in the list.
    final message = ChatMessage(
      id: 'msg-n',
      role: 'assistant',
      content: 'Spring tides [5] follow the moon [4], as before [1].',
      timestamp: DateTime.utc(2026, 11, 8),
      sources: parseOpenWebUISourceList([
        for (final (number, id) in [(4, 'moon'), (5, 'tides')])
          {
            'source': {'id': id},
            'document': ['Notes on $id.'],
            'citation_ids': [number],
          },
      ]),
    );
    final text =
        (assistantMessageBlocks(message).first as AssistantMarkdownBlock).block
            as TextMessageBlock;
    expect(
      text.markdown,
      'Spring tides [5](conduit-cite:2) follow the moon [4](conduit-cite:1), '
      'as before [1].',
    );
  });

  test('a model that refused tools is flagged for the hosts\' advice', () {
    final message = ChatMessage(
      id: 'msg-e',
      role: 'assistant',
      content: '',
      timestamp: DateTime.utc(2026, 11, 8),
      error: const ChatMessageError(
        content: 'HTTP 400: this model does not support tools',
      ),
    );
    final error = assistantMessageBlocks(message).single as AssistantErrorBlock;
    expect(error.toolsUnsupported, isTrue);
  });

  test('alerts get blocks of their own, after the text before them', () {
    final blocks = assistantMessageBlocks(
      ChatMessage(
        id: 'msg-alert',
        role: 'assistant',
        content: 'Plan.\n\n> [!IMPORTANT]\n> Leave **before** noon.\n\nDone.',
        timestamp: DateTime.utc(2026, 11, 8),
      ),
    );
    expect(kinds(blocks), 'text alert text');
    final alert =
        (blocks[1] as AssistantMarkdownBlock).block as AlertMessageBlock;
    expect(alert.type, 'important');
    expect(alert.markdown, 'Leave **before** noon.');
  });

  test('the answer\'s embeds come after its files, each read once', () {
    final blocks = assistantMessageBlocks(
      ChatMessage(
        id: 'msg-embeds',
        role: 'assistant',
        content: 'Here is the board.',
        timestamp: DateTime.utc(2026, 11, 8),
        files: const <Map<String, dynamic>>[
          {'type': 'image', 'id': 'f1', 'name': 'board.png'},
        ],
        embeds: const <Map<String, dynamic>>[
          {'src': '<h1>Tide board</h1>'},
          {'url': '//example.com/harbour'},
          {'src': 'https://'},
          {
            'type': 'mcp_app',
            'server_id': 'harbour',
            'tool_name': 'show_tides',
            'binding': 'signed',
            'arguments': {'port': 'Wren'},
          },
          {'type': 'mcp_app', 'server_id': 'harbour'},
        ],
      ),
    );
    expect(kinds(blocks), 'files embeds text');
    final embeds = (blocks[1] as AssistantEmbedsBlock).embeds;
    expect(embeds.map((e) => e.kind), [
      AssistantEmbedKind.html,
      AssistantEmbedKind.url,
      AssistantEmbedKind.mcpApp,
    ]);
    expect(embeds[0].source, '<h1>Tide board</h1>');
    expect(embeds[1].source, 'https://example.com/harbour');
    expect(embeds[2].app!.arguments, {'port': 'Wren'});
  });

  test('a tool call\'s embeds attribute is read with its arguments', () {
    final embeds = assistantEmbeds(
      jsonEncode(jsonEncode(['<p>Board</p>'])),
      argsText: '{"port":"Wren"}',
    );
    expect(embeds.single.kind, AssistantEmbedKind.html);
    expect(embeds.single.argsText, '{"port":"Wren"}');
    expect(assistantEmbeds('not json'), isEmpty);
    expect(assistantEmbeds(null), isEmpty);
  });

  test('a question has no blocks', () {
    final question = ChatMessage(
      id: 'msg-q',
      role: 'user',
      content: 'When is high water?',
      timestamp: DateTime.utc(2026, 11, 8),
    );
    expect(assistantMessageBlocks(question), isEmpty);
  });

  test('placeholders go and a bare base64 image becomes an image', () {
    expect(
      assistantDisplayContent(
        '[TYPING_INDICATOR]Here:\ndata:image/png;base64,iVBORw0KGgo=\n',
      ),
      'Here:\n![Generated Image](data:image/png;base64,iVBORw0KGgo=)\n',
    );
  });

  group('streaming frame by frame', () {
    // Blank-line runs can differ around display math: the segmenter's
    // `<details>` path pads it with blank lines its plain path does not.
    // Both render the same.
    String canonical(List<MessageBlock> blocks) =>
        [for (final block in blocks) jsonEncode(block.toJson())]
            .join('\n')
            .replaceAll(RegExp(r'(\\n){3,}'), r'\n\n');

    void expectSameAsWholeParse(
      String name,
      String content, {
      required int sources,
      int step = 1,
    }) {
      final live = StreamingContentBlocks();
      final numbers = [for (var n = 1; n <= sources; n++) n];
      for (var end = 0; end <= content.length; end += step) {
        final text = assistantDisplayContent(content.substring(0, end));
        if (text.trim().isEmpty) continue;
        final incremental = live.blocks(text, sourceNumbers: numbers);
        final whole = plainMarkdownContentBlocks(
          text,
          streaming: true,
          sourceNumbers: numbers,
        );
        if (canonical(incremental) != canonical(whole)) {
          fail(
            '$name: frame ending at $end (kept ${live.closedLength}) '
            'differs:\n${canonical(incremental)}\n---\n${canonical(whole)}',
          );
        }
      }
      final finalText = assistantDisplayContent(content);
      if (finalText.trim().isNotEmpty) {
        final finalIncremental = live.blocks(
          finalText,
          sourceNumbers: numbers,
          streaming: false,
        );
        final finalWhole = plainMarkdownContentBlocks(
          finalText,
          streaming: false,
          sourceNumbers: numbers,
        );
        if (canonical(finalIncremental) != canonical(finalWhole)) {
          fail(
            '$name: final (streaming: false, kept ${live.closedLength}) '
            'differs:\n${canonical(finalIncremental)}\n---\n'
            '${canonical(finalWhole)}',
          );
        }
      }
    }

    test('matches a whole parse where a fence is nested or mended', () {
      for (final content in [
        '- ```\n\nText.\n\n> 1. b\n\nEnd.\n',
        '1. Run:\n   ```sh\nmake\n\nls\n   ```\n\nText.\n\nEnd.\n',
        '> ```sh\n> a\n>\n> b\n> ```\n\nText.\n\nEnd.\n',
        'x```\n```sh\n\na\n\nEnd.\n',
        '> ```js x```\n\$\$\n```js x```\na\n\n\\]\n\nEnd.\n',
        '- ```sh\n  a\n\n  b\n  ```\n\n\$\$\n```x``` y\n\nz\n\$\$\n\nEnd.\n',
        '- ```\n  ```\n\nw\n\n```\na\n\nb\n```\n\none\ntwo\n\nEnd.\n',
        // A formula and the item, quote or note it stands in.
        '1. a\n   \$\$\n   x\n   \$\$\n   b\n\n2. c\n\n   \$\$y\$\$\n\n   d\n\nEnd.\n',
        '1. a\n\$\$x\$\$\nb\n2. c\n\nEnd.\n',
        '> a\n> \\[\n> x\n> \\]\n> b\n\nEnd.\n',
        '> [!NOTE]\n> \$\$x\$\$\n> b\n\nEnd.\n',
        // The end of what is closed is certain, signs or not.
        'a\n    ~~~\n\nb\n\nEnd.\n',
        'a\n~~\n\nb\n\nEnd.\n',
      ]) {
        expectSameAsWholeParse(content, content, sources: 0);
      }
    });

    test(
      'goes on closing its text behind a fence that is nested or mended',
      () {
        const rest = 'Text.\n\nMore.\n\nEnd.\n';
        for (final content in [
          '- ```\n  a\n  ```\n\n',
          '- ```sh\n  a\n\n  b\n  ```\n\n',
          '> ```\n> a\n> ```\n\n',
          '```sh\na```\n\n',
          '- ```sh\n  a\n\n',
          // How this one ends the next fence says.
          '- ```sh\n  a\nText.\n\n```sh\nb\n```\n\n',
        ]) {
          final live = StreamingContentBlocks();
          final whole = '$content$rest';
          for (var end = 1; end <= whole.length; end++) {
            live.blocks(whole.substring(0, end), sourceNumbers: const []);
          }
          expect(
            live.closedLength,
            whole.length - 'End.\n'.length,
            reason: whole,
          );
        }
      },
    );

    test('starts over when the end of the answer gets shorter', () {
      final live = StreamingContentBlocks();
      for (final content in [
        'See ` one &lt; two\nmore &amp; more\n',
        'See ` one < two\nmore` & ',
      ]) {
        expect(
          canonical(live.blocks(content, sourceNumbers: const [])),
          canonical(
            plainMarkdownContentBlocks(
              content,
              streaming: true,
              sourceNumbers: const [],
            ),
          ),
        );
      }
    });

    test('matches a whole parse at every length of the corpus', () {
      final corpus = (jsonDecode(
        File(
          '../conduit_markdown/test/corpus/'
          'assistant_message_blocks.json',
        ).readAsStringSync(),
      ) as List).cast<Map<String, Object?>>();
      expect(corpus.length, greaterThan(40));
      for (final entry in corpus) {
        final name = entry['name']! as String;
        final content = entry['content']! as String;
        expectSameAsWholeParse(name, content, sources: 3);
        expectSameAsWholeParse('$name, no sources', content, sources: 0);
      }
    });

    test('matches a whole parse through code, math, HTML and sections', () {
      final hard = _hardStream();
      expectSameAsWholeParse('hard', hard, sources: 3);
      expectSameAsWholeParse('hard, no sources', hard, sources: 0);
      expectSameAsWholeParse('hard twice', '$hard$hard', sources: 2, step: 3);
    });

    test('a section tag shown in code does not hold the rest open', () {
      final paragraphs = [
        for (var i = 0; i < 20; i++) 'Paragraph $i on tides.\n\n',
      ].join();
      for (final example in <String>[
        'A section is written like this:\n\n'
            '```html\n<details>\n<summary>More</summary>\n```\n\n',
        'Write `<details>` to open a section.\n\n',
        'A tilde fence:\n\n~~~\n<details open>\n~~~\n\n',
      ]) {
        final content = '$example${paragraphs}Still writ';
        final live = StreamingContentBlocks()
          ..blocks(content, sourceNumbers: const []);
        expect(
          live.closedLength,
          greaterThan(content.indexOf('Paragraph 18')),
          reason: example,
        );
        expectSameAsWholeParse(example, content, sources: 0, step: 7);
      }
    });

    test('a tool call opened in code still holds the rest open', () {
      // While an answer streams, an unfinished tool call is dropped with
      // everything after it, in code or not.
      final content =
          'The call looks like:\n\n```\n<details type="tool_calls" '
          'name="tide_table">\n```\n\n'
          '${[for (var i = 0; i < 6; i++) 'Paragraph $i.\n\n'].join()}'
          'Still writ';
      expectSameAsWholeParse('tool call in code', content, sources: 0);
      expectSameAsWholeParse(
        'tool call in code, closed',
        content.replaceFirst('Paragraph 3.', 'Paragraph 3 </details>.'),
        sources: 0,
      );
    });

    test('matches a whole parse through GitHub-style alerts', () {
      const alerts =
          'Before the trip [1].\n\n> [!WARNING]\n> Check the **tide** [2].\n'
          '> Twice.\n\nBetween.\n\n> [!TIP]\n> Lazy line\ncontinues.\n\n'
          '```md\n> [!NOTE]\n> In code\n```\n\n> [!NOTE]\n> At the end';
      expectSameAsWholeParse('alerts', alerts, sources: 2);
      expectSameAsWholeParse('alerts, no sources', alerts, sources: 0);
    });

    test('a closed paragraph takes new numbers for the same sources', () {
      final live = StreamingContentBlocks();
      const text =
          'Tides lag the moon [2].\n\nSpring tides follow [1].\n\nStill writ';
      live.blocks(text, sourceNumbers: const [1, 2]);
      expect(live.closedLength, greaterThan(0));

      final renumbered = live.blocks('${text}ing', sourceNumbers: const [2, 1]);
      final whole = plainMarkdownContentBlocks(
        '${text}ing',
        streaming: true,
        sourceNumbers: const [2, 1],
      );
      expect(canonical(renumbered), canonical(whole));
    });

    test('keeps what is closed and re-reads only the tail', () {
      final live = StreamingContentBlocks();
      final long = [for (var i = 0; i < 50; i++) 'Paragraph $i costs \$$i.\n\n']
          .join();
      live.blocks('${long}Still writ', sourceNumbers: const []);
      expect(
        live.closedLength,
        long.length - 'Paragraph 49 costs \$49.\n\n'.length,
      );
      // Replaced rather than extended: starts over.
      live.blocks('Something else entirely.', sourceNumbers: const []);
      expect(live.closedLength, 0);
      // An open section keeps everything after it open.
      live.blocks(_hardStream(), sourceNumbers: const []);
      expect(live.closedLength, lessThan(_hardStream().indexOf('Visible.')));
    });

    test(
      'finalizing keeps the closed prefix and updates running compaction',
      () {
        final live = StreamingContentBlocks();
        final long = [for (var i = 0; i < 20; i++) 'Paragraph $i.\n\n'].join();
        final output = <Map<String, dynamic>>[
          <String, dynamic>{
            'type': 'message',
            'id': 'm-before',
            'role': 'assistant',
            'content': <Map<String, dynamic>>[
              <String, dynamic>{'type': 'output_text', 'text': 'Before'},
            ],
          },
          <String, dynamic>{
            'type': 'open_webui:context_compaction',
            'id': 'cc',
            'status': 'in_progress',
          },
          <String, dynamic>{
            'type': 'message',
            'id': 'm-after',
            'role': 'assistant',
            'content': <Map<String, dynamic>>[
              <String, dynamic>{'type': 'output_text', 'text': '${long}Tail'},
            ],
          },
        ];
        final content = renderStructuredOutputBlocks(
          parseOpenWebUIStructuredOutput(output),
        );
        final message = ChatMessage(
          id: 'm1',
          role: 'assistant',
          content: content,
          timestamp: DateTime.utc(2026, 12, 7),
          isStreaming: true,
          output: output,
        );

        final whileStreaming = assistantMessageBlocks(
          message,
          content: content,
          streaming: true,
          live: live,
        );
        expect(
          whileStreaming.whereType<AssistantCompactionBlock>(),
          hasLength(1),
        );
        final keptBeforeFinish = live.closedLength;
        expect(keptBeforeFinish, greaterThan(0));

        final afterFinish = assistantMessageBlocks(
          message,
          content: content,
          streaming: false,
          live: live,
        );
        expect(live.closedLength, keptBeforeFinish);
        expect(afterFinish.whereType<AssistantCompactionBlock>(), isEmpty);
        expect(
          canonical([
            for (final b in afterFinish.whereType<AssistantMarkdownBlock>())
              b.block,
          ]),
          canonical([
            for (final b in assistantMessageBlocks(
              message,
              content: content,
              streaming: false,
            ).whereType<AssistantMarkdownBlock>())
              b.block,
          ]),
        );
      },
    );
  });

  group('sections next to each other show as one group, as on Open WebUI', () {
    String think({bool done = true, String body = 'Which harbour?'}) =>
        '<details type="reasoning" done="$done"${done ? ' duration="2"' : ''}>'
        '\n<summary>${done ? 'Thought for 2 seconds' : 'Thinking…'}</summary>'
        '\n$body\n</details>\n\n';
    String tool(String name, {String? status, bool done = true}) =>
        '<details type="tool_calls" done="$done" id="call_$name" name="$name" '
        'arguments="{}"${status == null ? '' : ' status="$status"'}'
        '${done ? ' result="&quot;ok&quot;"' : ''}>\n'
        '<summary>Tool Executed</summary>\n</details>\n\n';
    const analysis =
        '<details type="code_interpreter" done="true">\n<summary>Analyzed'
        '</summary>\n```python\nprint(2)\n```\n</details>\n\n';

    List<AssistantBlock> blocksOf(String content, {bool streaming = false}) =>
        assistantMessageBlocks(
          ChatMessage(
            id: 'msg-g',
            role: 'assistant',
            content: content,
            timestamp: DateTime.utc(2026, 12, 1),
            isStreaming: streaming,
          ),
          streaming: streaming,
        );

    // Each content block, with `@` and its group's id when it is in one.
    String layout(List<AssistantBlock> blocks) => [
      for (final b in blocks.whereType<AssistantMarkdownBlock>())
        b.group == null
            ? b.block.kind.name
            : '${b.block.kind.name}@${b.group!.id}',
    ].join(' ');

    // Each group's header: the running step, the tools, then analyses,
    // failed and denied counts.
    List<String> headers(List<AssistantBlock> blocks) => [
      for (final summary in {
        for (final b in blocks.whereType<AssistantMarkdownBlock>())
          if (b.group case final group?) group.id: group.summary,
      }.values)
        '${summary.step} | ${summary.toolsText(unnamedTool: 'tool')} | '
            '${summary.analyses} ${summary.failed} ${summary.denied}',
    ];

    final cases =
        <(String, String, {bool streaming, String shows, List<String> says})>[
          (
            'reasoning, a tool, reasoning and a tool form one group',
            '${think()}${tool('web_search')}${think()}${tool('web_search')}Done.',
            streaming: false,
            shows: 'reasoning@0 toolCalls@0 reasoning@0 toolCalls@0 text',
            says: ['null | web_search (2) | 0 0 0'],
          ),
          (
            'text between sections ends a group',
            '${think()}${tool('web_search')}Found it.\n\n'
                '${tool('fetch_page')}${think()}Done.',
            streaming: false,
            shows: 'reasoning@0 toolCalls@0 text toolCalls@3 reasoning@3 text',
            says: ['null | web_search | 0 0 0', 'null | fetch_page | 0 0 0'],
          ),
          (
            'a section on its own is not a group',
            '${think()}Done.\n\n${tool('web_search')}',
            streaming: false,
            shows: 'reasoning text toolCalls',
            says: [],
          ),
          (
            'tool calls directly next to each other are one block in a group',
            '${tool('web_search')}${tool('web_search')}${tool('fetch_page')}',
            streaming: false,
            shows: 'toolCalls@0',
            says: ['null | web_search (2), fetch_page | 0 0 0'],
          ),
          (
            'a code-interpreter run in the middle joins the group',
            '${think()}$analysis${tool('plot')}Done.',
            streaming: false,
            shows: 'reasoning@0 codeInterpreter@0 toolCalls@0 text',
            says: ['null | plot | 1 0 0'],
          ),
          (
            'a finished reasoning section with nothing in it does not count',
            '${think(body: '')}${tool('web_search')}Done.',
            streaming: false,
            shows: 'reasoning toolCalls text',
            says: [],
          ),
          (
            'but it stays in the group it sits in',
            '${tool('web_search')}${think(body: '')}${tool('fetch_page')}',
            streaming: false,
            shows: 'toolCalls@0 reasoning@0 toolCalls@0',
            says: ['null | web_search, fetch_page | 0 0 0'],
          ),
          (
            'failed and refused calls are counted on their own',
            '${think()}${tool('web_search', status: 'failed')}'
                '${tool('delete_file', status: 'rejected')}${tool('fetch_page')}',
            streaming: false,
            shows: 'reasoning@0 toolCalls@0',
            says: ['null | web_search, fetch_page | 0 1 1'],
          ),
          (
            'a call waiting on approval stays in its group, and is not running',
            '${think()}${tool('web_search')}'
                '${tool('send_mail', status: 'pending', done: false)}',
            streaming: true,
            shows: 'reasoning@0 toolCalls@0',
            says: ['null | web_search | 0 0 0'],
          ),
          (
            'a section whose closing tag has words after it stands alone',
            '${tool('web_search').trimRight()}\n'
                '<details type="tool_calls" done="true" id="t" name="tide_table" '
                'arguments="{}" result="&quot;06:12&quot;">\n'
                '<summary>Tool Executed</summary>\n</details>and then\n'
                '${tool('fetch_page')}',
            streaming: false,
            shows: 'toolCalls toolCalls text toolCalls',
            says: [],
          ),
          (
            'while streaming, the header names the last section still running',
            'Looking it up.\n\n${think()}${tool('web_search')}'
                '${think(done: false, body: 'Comparing')}',
            streaming: true,
            shows: 'text reasoning@1 toolCalls@1 reasoning@1',
            says: ['2 | web_search | 0 0 0'],
          ),
          (
            'reasoning still marked running is past once a later one starts',
            '${think(done: false)}${tool('web_search')}Found it.',
            streaming: true,
            shows: 'reasoning@0 toolCalls@0 text',
            says: ['null | web_search | 0 0 0'],
          ),
          (
            'an unclosed last section is held back until it closes',
            'Looking it up.\n\n${think()}${tool('web_search')}'
                '<details type="reasoning" done="false">\n'
                '<summary>Thinking…</summary>\nComparing',
            streaming: true,
            shows: 'text reasoning@1 toolCalls@1',
            says: ['null | web_search | 0 0 0'],
          ),
        ];

    for (final (name, content, :streaming, :shows, :says) in cases) {
      test(name, () {
        final blocks = blocksOf(content, streaming: streaming);
        expect(layout(blocks), shows);
        expect(headers(blocks), says);
      });
    }

    test('a hidden call is left out, one waiting on the user is kept', () {
      Map<String, dynamic> call(
        String id, {
        bool hidden = false,
        String status = 'completed',
      }) => {
        'type': 'function_call',
        'call_id': id,
        'name': id,
        'arguments': '{}',
        'status': status,
        'hidden': hidden,
      };
      Map<String, dynamic> result(String id) => {
        'type': 'function_call_output',
        'call_id': id,
        'output': [
          {'type': 'input_text', 'text': '"ok"'},
        ],
      };
      const reasoning = {
        'type': 'reasoning',
        'id': 'r1',
        'status': 'completed',
        'duration': 2,
        'summary': [
          {'type': 'summary_text', 'text': 'Checking the harbour.'},
        ],
      };
      String content(List<Map<String, dynamic>> output) =>
          renderStructuredOutputBlocks(parseOpenWebUIStructuredOutput(output));

      final settled = blocksOf(
        content([
          call('recall_memories', hidden: true),
          result('recall_memories'),
          reasoning,
          call('recall_more', hidden: true),
          result('recall_more'),
          call('tide_table'),
          result('tide_table'),
        ]),
      );
      expect(layout(settled), 'reasoning@0 toolCalls@0');
      expect(headers(settled), ['null | tide_table | 0 0 0']);

      final waiting = blocksOf(
        content([
          reasoning,
          call('tide_table'),
          result('tide_table'),
          call('call_tool', hidden: true, status: 'pending'),
        ]),
        streaming: true,
      );
      expect(layout(waiting), 'reasoning@0 toolCalls@0');
      final calls =
          (waiting.whereType<AssistantMarkdownBlock>().last.block
                  as ToolCallsMessageBlock)
              .calls;
      expect(
        [
          for (final call in calls)
            toolCallWaitsOnUser(call.status, done: call.done),
        ],
        [false, true],
      );
    });

    test('a group keeps its id while the answer grows', () {
      final frames = [
        'Looking it up.\n\n${think()}${tool('web_search', done: false)}',
        'Looking it up.\n\n${think()}${tool('web_search')}'
            '${think(done: false, body: 'Comparing')}',
        'Looking it up.\n\n${think()}${tool('web_search')}${think()}'
            '${tool('fetch_page')}Done.',
      ];
      for (final frame in frames) {
        expect(
          {
            for (final b in blocksOf(
              frame,
              streaming: true,
            ).whereType<AssistantMarkdownBlock>())
              b.group?.id,
          },
          {null, '1'},
          reason: frame,
        );
      }
    });
  });
}

/// Invented content that exercises every construct the cut must not split.
String _hardStream() => [
  '<details type="reasoning" done="true" duration="3">\n'
      '<summary>Thought for 3 seconds</summary>\n'
      'Plan: \$5 and \$x\$.\n'
      '</details>\n\n',
  'Intro costs \$5 and \$10 but \$x^2\$ is math [1].\n\n',
  '\$\$\na = b\n\nc = d\n\$\$\n\n',
  'A paragraph with a `stray backtick\n\nNext \$y\$ [2][3].\n\n',
  '```python\nprint("\$x")\n\nmore = 1\n```\n\n',
  '~~~\ncode \$z\n\n~~~\n\n',
  '````md\n```\ninner\n```\n````\n\n',
  '- item one\n\n    continued \$q\$\n\n- item two\n\n',
  '    indented code \$x\$\n\nAfter code.\n\n',
  '\\[\n\\int_0^1 x\n\n\\]\n\n',
  'Inline \\(a + b\\) and \\(c\n\nd\\) end.\n\n',
  '<!-- comment\n\n<details type="tool_calls">\n-->\n\nVisible.\n\n',
  '<pre>\n\$a\n\n\$b\n</pre>\n\n',
  '<details type="tool_calls" done="true" id="c1" name="a" arguments="{}" '
      'result="&quot;ok&quot;">\n<summary>Tool Executed</summary>\n'
      '</details>\n\n',
  '<details type="tool_calls" done="true" id="c2" name="b" arguments="{}" '
      'result="&quot;ok&quot;">\n<summary>Tool Executed</summary>\n'
      '</details>\n\n',
  'Between tools.\n\n',
  '<details type="code_interpreter" done="false">\n<summary>Analyzing'
      '</summary>\n```python\nprint(1)\n```\n</details>\n\n',
  '| a | b |\n|---|---|\n| \$1 | 2 |\n\n',
  '> quote \$5\n\n> more\n\n',
  '**Label**\n---\n\nTrailing spaces  \n\nx```\n\ncode\n```\n\nEnd [1].\n',
  'Text\n\n\n\nAfter three blanks.\n\n  Indented start\n\n\tTab start\n\n',
  'Line ending space \n\nNext.\n\n',
  '<details type="reasoning" done="false">\n<summary>Thinking…</summary>\n'
      'Still going',
].join();
