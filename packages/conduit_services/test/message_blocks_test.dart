@TestOn('vm')
library;

import 'dart:convert';

import 'package:conduit_core/features/chat/views/assistant_message_blocks.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/services/chat_completion_transport.dart'
    show
        kHeldReplyUnresolvedMessage,
        kMessageNotSentMessage,
        kSettingsUnreadMessage,
        kSavedServersUnreadMessage,
        kTailscaleNotConnectedMessage,
        kTailscaleNoRouteMessage,
        kTailscaleNotAllowedMessage,
        kTailscaleNotInBuildMessage;
import 'package:conduit_core/services/structured_output.dart'
    show ShownTerminalFile, parseOpenWebUIStructuredOutput;
import 'package:conduit_core/services/structured_output_renderer.dart'
    show renderStructuredOutputBlocks;
import 'package:conduit_core/services/file_refusal.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/src/message_blocks.dart';
import 'package:test/test.dart';

import 'support/thread_cpu_time.dart';

/// What Open WebUI stores of a file shown from a terminal.
final List<Map<String, dynamic>> _shownFile = [
  {
    'type': 'function_call',
    'call_id': 'c1',
    'name': 'display_file',
    'arguments': '{}',
  },
  {
    'type': 'function_call_output',
    'call_id': 'c1',
    'output': jsonEncode({
      'type': 'file',
      'source': 'open_terminal',
      'displayed': true,
      'machine_selector': 'template:model',
      'path': '/srv/tides.html',
    }),
  },
];

/// Stored answers' blocks on the wire: how they map, when the cache answers,
/// and what one streaming frame of a long answer costs.
void main() {
  ChatMessage answer({
    String content = 'High water is at 06:12 [1].',
    List<ChatStatusUpdate> statuses = const <ChatStatusUpdate>[],
  }) => ChatMessage(
    id: 'msg-a',
    role: 'assistant',
    content: content,
    timestamp: DateTime.utc(2026, 11, 8),
    statusHistory: statuses,
    sources: const <ChatSourceReference>[
      ChatSourceReference(
        id: 'src-1',
        title: 'Tide tables',
        url: 'https://example.com/tides',
      ),
    ],
  );

  group('the cache', () {
    test('answers an unchanged message without parsing it again', () {
      final blocks = MessageBlocks();
      final first = blocks.forMessage(answer());
      expect((blocks.hits, blocks.misses), (0, 1));
      final second = blocks.forMessage(answer());
      expect((blocks.hits, blocks.misses), (1, 1));
      expect(identical(first, second), isTrue);
    });

    test('parses again when the content or anything else changes', () {
      final blocks = MessageBlocks();
      blocks.forMessage(answer());
      blocks.forMessage(answer(content: 'Low water is at 12:40 [1].'));
      blocks.forMessage(
        answer(
          content: 'Low water is at 12:40 [1].',
          statuses: const <ChatStatusUpdate>[
            ChatStatusUpdate(action: 'web_search', done: true),
          ],
        ),
      );
      expect((blocks.hits, blocks.misses), (0, 3));
    });

    test('a compaction that ends, with the same text, is drawn again: '
        'running, then failed, on the wire', () {
      final blocks = MessageBlocks();
      Map<String, dynamic> compaction(String status) => {
        'type': 'open_webui:context_compaction',
        'id': 'cc',
        'status': status,
      };
      ChatMessage writing(String status) => answer(content: '').copyWith(
        isStreaming: true,
        output: [compaction(status)],
        sources: const <ChatSourceReference>[],
      );
      final running = blocks.forMessage(writing('in_progress')).single;
      final failed = blocks.forMessage(writing('failed')).single;
      expect((blocks.hits, blocks.misses), (0, 2));
      expect(
        [running.kind, running.pending, running.isError, running.summary],
        [MessageBlockKind.compaction, true, false, null],
      );
      expect(
        [failed.kind, failed.pending, failed.done, failed.isError],
        [MessageBlockKind.compaction, false, true, true],
      );
      final done = MessageBlocks()
          .forMessage(
            answer(content: '').copyWith(
              output: [
                {...compaction('completed'), 'summary': 'In short.'},
              ],
              sources: const <ChatSourceReference>[],
            ),
          )
          .single;
      expect(
        [done.kind, done.pending, done.isError, done.summary],
        [MessageBlockKind.compaction, false, false, 'In short.'],
      );

      // The cut reads the whole output: one whose render is no longer the
      // content is drawn again, without the cut, though its compactions
      // and the content are the same.
      final cached = MessageBlocks();
      List<Map<String, dynamic>> answered(String words) => [
        {...compaction('completed'), 'summary': 'In short.'},
        {
          'type': 'message',
          'id': 'm1',
          'role': 'assistant',
          'content': [
            {'type': 'output_text', 'text': words},
          ],
        },
      ];
      final content = renderStructuredOutputBlocks(
        parseOpenWebUIStructuredOutput(answered('Kept.')),
      );
      ChatMessage stored(String words) => answer(content: content).copyWith(
        output: answered(words),
        sources: const <ChatSourceReference>[],
      );
      expect(cached.forMessage(stored('Kept.')).map((b) => b.kind), [
        MessageBlockKind.compaction,
        MessageBlockKind.text,
      ]);
      expect(cached.forMessage(stored('Changed.')).map((b) => b.kind), [
        MessageBlockKind.text,
      ]);
      expect((cached.hits, cached.misses), (0, 2));
    });

    test('a visualization whose recording changes, with the same text, is '
        'read again', () {
      const call = {
        'type': 'function_call',
        'call_id': 'call_v1',
        'name': 'render_visualization',
        'tool_type': 'builtin',
        'tool_id': 'builtin:render_visualization',
        'status': 'completed',
        'arguments': '{"title": "Tide heights", "html": "<p>06:12</p>"}',
      };
      const accepted = {
        'type': 'function_call_output',
        'call_id': 'call_v1',
        'status': 'completed',
        'output': [
          {'type': 'input_text', 'text': '{"status": "accepted"}'},
        ],
      };
      final content = renderStructuredOutputBlocks(
        parseOpenWebUIStructuredOutput([call, accepted]),
      );
      final recordings = <List<Map<String, dynamic>>?>[
        [call, accepted],
        [call],
        null,
      ];
      const expected = [
        VisualizationStateDto.accepted,
        VisualizationStateDto.streaming,
        null,
      ];
      VisualizationStateDto? drawn(List<MessageBlockDto> blocks) =>
          blocks.first.calls!.single.visualization?.state;

      final blocks = MessageBlocks();
      final message = answer(content: content);
      final entries = <int>{};
      for (final (index, output) in recordings.indexed) {
        final recorded = message.copyWith(output: output);
        final version = ChatMessageVersion(
          id: 'msg-v0',
          content: content,
          timestamp: DateTime.utc(2026, 11, 7),
          output: output,
        );
        expect(drawn(blocks.forMessage(recorded)), expected[index]);
        expect(drawn(blocks.forVersion(message, version)), expected[index]);
        entries.add(MessageBlocks.entryForMessage(recorded).inputs);
      }
      expect((blocks.hits, blocks.misses), (0, 6));
      expect(entries, hasLength(3));
    });

    test('an artifact made, renamed or gone, with the same text, is read '
        'again', () {
      List<Map<String, dynamic>> made(String title) => [
        {
          'type': 'function_call',
          'call_id': 'c1',
          'name': 'manage_artifact',
          'tool_id': 'builtin:manage_artifact',
          'arguments': '{"method":"create"}',
        },
        {
          'type': 'function_call_output',
          'call_id': 'c1',
          'output': jsonEncode({
            'status': 'success',
            'id': '0b6f2c1e-6a53-4f0e-8f55-3c1f6f1f7f10',
            'title': title,
          }),
        },
      ];
      List<String> titles(List<MessageBlockDto> blocks) => [
        for (final block in blocks)
          for (final artifact in block.madeArtifacts ?? const [])
            artifact.title,
      ];

      final blocks = MessageBlocks();
      for (final (output, expected) in [
        (null, <String>[]),
        (made('Tides'), ['Tides']),
        (made('High tides'), ['High tides']),
        (made('High tides').sublist(0, 1), <String>[]),
      ]) {
        final message = answer().copyWith(output: output);
        final version = ChatMessageVersion(
          id: 'msg-v0',
          content: message.content,
          timestamp: DateTime.utc(2026, 11, 7),
          output: output,
        );
        expect(titles(blocks.forMessage(message)), expected);
        expect(titles(blocks.forVersion(message, version)), expected);
      }
    });

    test('keeps versions apart from the message they hang on', () {
      final blocks = MessageBlocks();
      final message = answer();
      final version = ChatMessageVersion(
        id: 'msg-v0',
        content: 'An earlier answer.',
        timestamp: DateTime.utc(2026, 11, 7),
      );
      final current = blocks.forMessage(message);
      final earlier = blocks.forVersion(message, version);
      expect(
        current.first.markdown,
        'High water is at 06:12 [1](conduit-cite:1).',
      );
      expect(earlier.single.markdown, 'An earlier answer.');
      blocks.forVersion(message, version);
      expect((blocks.hits, blocks.misses), (1, 2));
    });

    test('lets the least recently used message go past its capacity', () {
      final blocks = MessageBlocks(capacity: 2);
      for (final id in <String>['a', 'b', 'c']) {
        blocks.forMessage(answer().copyWith(id: id));
      }
      blocks.forMessage(answer().copyWith(id: 'c'));
      expect(blocks.hits, 1);
      blocks.forMessage(answer().copyWith(id: 'a'));
      expect(blocks.misses, 4);
    });

    test('has nothing for a question', () {
      final blocks = MessageBlocks();
      expect(blocks.forMessage(answer().copyWith(role: 'user')), isEmpty);
      expect(blocks.misses, 0);
    });
  });

  group('on the wire', () {
    test('unsafe tool arguments leave the following answer intact', () {
      final deep = '${'[' * 3000}0${']' * 3000}';
      for (final arguments in [
        '{"__labels__":"internal","n":1e999}',
        '{"__approval__":true,"n":$deep}',
        {'n': jsonDecode(deep)},
        {'n': double.nan},
      ]) {
        final blocks = parseOpenWebUIStructuredOutput([
          {
            'type': 'function_call',
            'call_id': 'sample',
            'name': 'measure',
            'arguments': arguments,
          },
          {
            'type': 'message',
            'content': [
              {'type': 'output_text', 'text': 'Still visible.'},
            ],
          },
        ]);
        final content = renderStructuredOutputBlocks(blocks);
        final dtos = MessageBlocks().forMessage(
          answer(content: content).copyWith(sources: const []),
        );
        expect(dtos.first.calls!.single.arguments, '{}');
        expect(dtos.last.markdown, contains('Still visible.'));
      }
    });

    test(
      'unsafe MCP fields fall back independently and preserve later blocks',
      () {
        final deep = jsonDecode('${'[' * 3000}0${']' * 3000}');
        for (final value in [
          double.infinity,
          double.negativeInfinity,
          double.nan,
          deep,
        ]) {
          final message = answer(content: '> [!TIP]\n> Still visible.')
              .copyWith(
                sources: const [],
                embeds: [
                  for (final field in ['arguments', 'result'])
                    {
                      'type': 'mcp_app',
                      'server_id': 'sample',
                      'tool_name': 'measure',
                      'binding': 'demo',
                      'arguments': {'n': 1},
                      'result': {'n': 2},
                      field: {'n': value},
                    },
                ],
              );
          final dtos = MessageBlocks().forMessage(message);
          final apps = dtos.first.embeds!;
          expect(apps.first.app!.arguments, '{}');
          expect(apps.first.app!.result, '{"n":2}');
          expect(apps.last.app!.arguments, '{"n":1}');
          expect(apps.last.app!.result, '{}');
          expect(dtos.last.markdown, 'Still visible.');
        }
      },
    );

    test('alerts, embeds and a tool call\'s embeds have kinds of their own', () {
      final message = ChatMessage(
        id: 'msg-rich',
        role: 'assistant',
        content:
            '<details type="tool_calls" done="true" id="call_e1" '
            'name="tide_board" arguments="{&quot;port&quot;:&quot;Wren&quot;}" '
            'result="&quot;Shown&quot;" '
            'embeds="[&quot;&lt;p&gt;Board&lt;/p&gt;&quot;]">\n'
            '<summary>Tool Executed</summary>\n</details>\n\n'
            '> [!TIP]\n> Leave early.',
        timestamp: DateTime.utc(2026, 11, 8),
        embeds: const <Map<String, dynamic>>[
          {
            'type': 'mcp_app',
            'server_id': 'harbour',
            'tool_name': 'show_tides',
            'binding': 'signed',
            'arguments': {'port': 'Wren'},
          },
        ],
      );
      final dtos = MessageBlocks().forMessage(message);
      expect(dtos.map((b) => b.kind), [
        MessageBlockKind.embeds,
        MessageBlockKind.toolCalls,
        MessageBlockKind.alert,
      ]);
      final app = dtos.first.embeds!.single;
      expect(app.kind, EmbedKind.mcpApp);
      expect(app.app!.serverId, 'harbour');
      expect(jsonDecode(app.app!.arguments), {'port': 'Wren'});
      final call = dtos[1].calls!.single;
      expect(call.shownEmbeds, const <EmbedDto>[
        EmbedDto(
          kind: EmbedKind.html,
          source: '<p>Board</p>',
          argsText: '{"port":"Wren"}',
        ),
      ]);
      expect((dtos[2].type, dtos[2].markdown), ('tip', 'Leave early.'));
    });

    test('an artifact the model made comes after the words', () {
      final dtos = MessageBlocks().forMessage(
        answer().copyWith(
          output: [
            {
              'type': 'function_call',
              'call_id': 'c1',
              'name': 'manage_artifact',
              'tool_id': 'builtin:manage_artifact',
              'arguments': '{"method":"create"}',
            },
            {
              'type': 'function_call_output',
              'call_id': 'c1',
              'output': jsonEncode({
                'status': 'success',
                'id': '0b6f2c1e-6a53-4f0e-8f55-3c1f6f1f7f10',
                'title': 'Tides',
              }),
            },
          ],
        ),
      );
      expect(
        dtos.map((block) => block.kind),
        containsAllInOrder([
          MessageBlockKind.text,
          MessageBlockKind.madeArtifacts,
        ]),
      );
      expect(
        dtos
            .singleWhere((b) => b.kind == MessageBlockKind.madeArtifacts)
            .madeArtifacts,
        const [
          MadeArtifactDto(
            id: '0b6f2c1e-6a53-4f0e-8f55-3c1f6f1f7f10',
            title: 'Tides',
          ),
        ],
      );
    });

    test('Open WebUI\'s visualization tool says what to draw in its row', () {
      final output = <Map<String, dynamic>>[
        {
          'type': 'function_call',
          'call_id': 'call_s1',
          'name': 'search',
          'status': 'completed',
          'arguments': '{}',
        },
        {
          'type': 'function_call',
          'call_id': 'call_v1',
          'name': 'render_visualization',
          'tool_type': 'builtin',
          'tool_id': 'builtin:render_visualization',
          'status': 'completed',
          'arguments': jsonEncode({
            'title': 'Tide heights',
            'html': '<svg><rect width="4"/></svg>',
          }),
        },
        {
          'type': 'function_call_output',
          'call_id': 'call_v1',
          'status': 'completed',
          'output': [
            {'type': 'input_text', 'text': '{"status": "accepted"}'},
          ],
        },
      ];
      final dtos = MessageBlocks().forMessage(
        ChatMessage(
          id: 'msg-chart',
          role: 'assistant',
          content: renderStructuredOutputBlocks(
            parseOpenWebUIStructuredOutput(output),
          ),
          output: output,
          timestamp: DateTime.utc(2026, 11, 8),
        ),
      );
      final calls = [for (final dto in dtos) ...?dto.calls];
      expect(calls.map((call) => call.name), [
        'search',
        'render_visualization',
      ]);
      expect(calls.first.visualization, isNull);
      expect(
        calls.last.visualization,
        const VisualizationDto(
          title: 'Tide heights',
          html: '<svg><rect width="4"/></svg>',
          state: VisualizationStateDto.accepted,
        ),
      );
    });

    test('a citation reads as the source\'s site, or its title', () {
      final sources = chatSourceDtos(const <ChatSourceReference>[
        ChatSourceReference(
          title: 'Spring tides explained for sailors',
          url: 'https://www.example.com/tides/spring',
        ),
        ChatSourceReference(title: 'notes.pdf', type: 'file'),
      ]);
      expect(sources[0].inlineLabel, 'example.com');
      expect(sources[0].inlineTitle, 'Spring tides ex...or sailors');
      expect(sources[1].inlineLabel, 'notes.pdf');
      expect(sources[1].type, 'file');
    });

    test('the task checklist keeps its order and statuses', () {
      expect(
        chatTaskDtos(const <String, dynamic>{
          'openwebui_tasks': [
            {'id': '1', 'content': 'Read the tables', 'status': 'completed'},
            {'id': '2', 'status': 'pending'},
            {'id': '3', 'content': 'Plan the trip'},
          ],
        }),
        const <ChatTaskDto>[
          ChatTaskDto(id: '1', content: 'Read the tables', status: 'completed'),
          ChatTaskDto(id: '3', content: 'Plan the trip'),
        ],
      );
      expect(chatTaskDtos(null), isEmpty);
    });

    test('a status line names its pages by title, or by domain', () {
      final dtos = MessageBlocks().forMessage(
        answer(
          statuses: const <ChatStatusUpdate>[
            ChatStatusUpdate(
              action: 'sources_retrieved',
              count: 2,
              done: true,
              urls: <String>['https://www.example.org/b', 'ftp://example.net'],
              items: <ChatStatusItem>[
                ChatStatusItem(title: 'Tides', link: 'https://example.com/a'),
                ChatStatusItem(
                  title: 'A finding',
                  snippet: 'Twice a day.',
                  presentation: ChatStatusItemPresentation.detail,
                ),
              ],
            ),
          ],
        ),
      );
      final status = dtos.first;
      expect(status.kind, MessageBlockKind.status);
      expect(status.pending, isFalse);
      final line = status.statuses!.single;
      expect(line.description, 'Retrieved 2 sources');
      expect(line.done, isTrue);
      expect(line.links, const <ChatSourceDto>[
        ChatSourceDto(label: 'Tides', url: 'https://example.com/a'),
        ChatSourceDto(label: 'example.org', url: 'https://www.example.org/b'),
        // Not a web address: named, not linked.
        ChatSourceDto(label: 'example.net'),
      ]);
      expect(line.details, const <ChatSourceDto>[
        ChatSourceDto(label: 'A finding', snippet: 'Twice a day.'),
      ]);
    });

    test('an Open WebUI tool call reads as the web shows it: its result\'s '
        'text, its label, a sub-agent by its title', () {
      Map<String, dynamic> call(
        String name, {
        Object? arguments = '{}',
        String status = 'completed',
        Map<String, String>? labels,
      }) => {
        'type': 'function_call',
        'id': 'c1',
        'call_id': 'c1',
        'name': name,
        'arguments': arguments,
        'status': status,
        'display_labels': ?labels,
      };
      Map<String, dynamic> result(Object? output) => {
        'type': 'function_call_output',
        'call_id': 'c1',
        'output': output,
        'status': 'completed',
      };
      List<Map<String, dynamic>> parts(String text) => [
        {'type': 'input_text', 'text': text},
      ];
      const clock = {
        'running': 'Checking the clock',
        'completed': 'Checked the clock',
      };
      // (output items, the call's name, result and label on the wire)
      final cases =
          <String, (List<Map<String, dynamic>>, String, String, String?)>{
            '0.13 parts: their text, and the done label': (
              [
                call('get_current_timestamp', labels: clock),
                result(parts('{"t":1}')),
              ],
              'get_current_timestamp',
              '{"t":1}',
              'Checked the clock',
            ),
            'running: the running label': (
              [
                call(
                  'get_current_timestamp',
                  status: 'in_progress',
                  labels: clock,
                ),
              ],
              'get_current_timestamp',
              '',
              'Checking the clock',
            ),
            'waiting on approval: no label': (
              [call('get_current_timestamp', status: 'pending', labels: clock)],
              'get_current_timestamp',
              '',
              null,
            ),
            'refused: no label': (
              [
                call(
                  'get_current_timestamp',
                  status: 'rejected',
                  labels: clock,
                ),
              ],
              'get_current_timestamp',
              '',
              null,
            ),
            'a picture part is left out': (
              [
                call('snapshot'),
                result([
                  {'type': 'input_text', 'text': 'Taken.'},
                  {
                    'type': 'input_image',
                    'image_url': 'data:image/png;base64,AA==',
                  },
                ]),
              ],
              'snapshot',
              'Taken.',
              null,
            ),
            'a list of numbers is no parts: as written': (
              [
                call('snapshot'),
                result([1, 2]),
              ],
              'snapshot',
              jsonEncode([1, 2]),
              null,
            ),
            'a list of strings: as written': (
              [
                call('snapshot'),
                result(['a', 'b']),
              ],
              'snapshot',
              jsonEncode(['a', 'b']),
              null,
            ),
            'a part beside a number: as written': (
              [
                call('snapshot'),
                result([
                  7,
                  {'type': 'input_text', 'text': 'Kept.'},
                ]),
              ],
              'snapshot',
              jsonEncode([
                7,
                {'type': 'input_text', 'text': 'Kept.'},
              ]),
              null,
            ),
            'nested lists: as written': (
              [
                call('snapshot'),
                result([
                  [1],
                ]),
              ],
              'snapshot',
              jsonEncode([
                [1],
              ]),
              null,
            ),
            'a list of records is no parts: as written': (
              [
                call('snapshot'),
                result([
                  {'name': 'Harbour'},
                  {'name': 'Pier'},
                ]),
              ],
              'snapshot',
              jsonEncode([
                {'name': 'Harbour'},
                {'name': 'Pier'},
              ]),
              null,
            ),
            'a text part beside a file part: the text': (
              [
                call('snapshot'),
                result([
                  {'type': 'input_text', 'text': 'Saved.'},
                  {'type': 'input_file', 'file_id': 'file-1'},
                ]),
              ],
              'snapshot',
              'Saved.',
              null,
            ),
            'a string holding a list: as written': (
              [call('snapshot'), result('[1,2]')],
              'snapshot',
              jsonEncode('[1,2]'),
              null,
            ),
            'no parts at all: nothing, as on the web': (
              [call('snapshot'), result(<Object>[])],
              'snapshot',
              '',
              null,
            ),
            'an older string result: as written': (
              [call('weather'), result('"Sunny"')],
              'weather',
              jsonEncode('"Sunny"'),
              null,
            ),
            'a sub-agent by its title': (
              [
                call(
                  'delegate_task',
                  arguments: '{"title":"Count markers","task":"Count them"}',
                ),
                result(parts('{"status":"dispatched"}')),
              ],
              'Count markers',
              '{"status":"dispatched"}',
              null,
            ),
            'a 0.13.4 sub-agent by its task, its quotes as written': (
              [
                call('delegate_task', arguments: {'task': 'Read "the" log'}),
                result(parts('{"status":"dispatched"}')),
              ],
              'Read "the" log',
              '{"status":"dispatched"}',
              null,
            ),
            'a sub-agent titled like a tool id: as written': (
              [
                call('delegate_task', arguments: '{"title":"iOS"}'),
                result(parts('{"status":"dispatched"}')),
              ],
              'iOS',
              '{"status":"dispatched"}',
              null,
            ),
            'a sub-agent titled in snake case: as written': (
              [
                call('delegate_task', arguments: '{"title":"read_logs"}'),
                result(parts('{"status":"dispatched"}')),
              ],
              'read_logs',
              '{"status":"dispatched"}',
              null,
            ),
            'a user\'s own delegate_task: by its title, as on the web': (
              [
                {
                  ...call('delegate_task', arguments: '{"title":"iOS"}'),
                  'tool_type': 'function',
                },
                result(parts('done')),
              ],
              'iOS',
              'done',
              null,
            ),
          };
      // The rows whose name is a sub-agent's title, shown as written.
      const titled = {
        'a sub-agent by its title',
        'a 0.13.4 sub-agent by its task, its quotes as written',
        'a sub-agent titled like a tool id: as written',
        'a sub-agent titled in snake case: as written',
        'a user\'s own delegate_task: by its title, as on the web',
      };
      for (final MapEntry(key: name, value: (output, tool, shown, label))
          in cases.entries) {
        final message = answer(
          content: renderStructuredOutputBlocks(
            parseOpenWebUIStructuredOutput(output),
          ),
        ).copyWith(output: output, sources: const <ChatSourceReference>[]);
        final dto = MessageBlocks()
            .forMessage(message)
            .firstWhere((b) => b.kind == MessageBlockKind.toolCalls)
            .calls!
            .single;
        expect(
          (dto.name, dto.result, dto.label, dto.nameIsTitle),
          (tool, shown, label, titled.contains(name)),
          reason: name,
        );
      }
    });

    test('the server\'s code interpreter run reads as a run: printed text, '
        'pictures by file id, failed as the web says', () {
      Map<String, dynamic> executeCode({bool builtin = true}) => {
        'type': 'function_call',
        'id': 'c1',
        'call_id': 'c1',
        'name': 'execute_code',
        'arguments': '{"code": "print(3.4)"}',
        'status': 'completed',
        if (builtin) 'tool_type': 'builtin',
        if (builtin) 'tool_id': 'builtin:execute_code',
      };
      Map<String, dynamic> toolResult(Map<String, Object?> value) => {
        'type': 'function_call_output',
        'call_id': 'c1',
        'status': 'completed',
        'output': [
          {'type': 'input_text', 'text': jsonEncode(value)},
        ],
      };
      Map<String, dynamic> legacy(Object? output) => {
        'type': 'open_webui:code_interpreter',
        'id': 'ci_1',
        'status': 'completed',
        'lang': 'python',
        'code': 'print(3.4)',
        'duration': 1,
        'output': output,
      };
      const picture = '![Output Image](/api/v1/files/pic-1/content)';
      // (output items, (kind, output, error, isError, files))
      final cases =
          <
            String,
            (
              List<Map<String, dynamic>>,
              (MessageBlockKind, String?, String?, bool?, List<ChatFileDto>?),
            )
          >{
            '0.13.4/0.13.5 legacy run': (
              [
                legacy({
                  'stdout': '\u001b[0;32mHigh\u001b[0m water\n',
                  'stderr': '',
                  'result': '3.4',
                }),
              ],
              (
                MessageBlockKind.codeInterpreter,
                'High water\n3.4',
                null,
                false,
                const <ChatFileDto>[],
              ),
            ),
            'a legacy picture loads by its file id': (
              [
                legacy({'stdout': '', 'stderr': '', 'result': picture}),
              ],
              (
                MessageBlockKind.codeInterpreter,
                '',
                null,
                false,
                const [ChatFileDto(id: 'pic-1', name: 'image', image: true)],
              ),
            ),
            'a legacy plain-text output stays markdown': (
              [legacy('12.0')],
              (MessageBlockKind.codeInterpreter, '12.0', null, null, null),
            ),
            'the server\'s execute_code tool': (
              [
                executeCode(),
                toolResult({
                  'status': 'success',
                  'stdout': 'ok',
                  'stderr': '',
                  'result': '',
                }),
              ],
              (
                MessageBlockKind.codeInterpreter,
                'ok',
                null,
                false,
                const <ChatFileDto>[],
              ),
            ),
            'execute_code that could not run': (
              [
                executeCode(),
                toolResult({'error': 'Unknown code interpreter engine: x'}),
              ],
              (
                MessageBlockKind.codeInterpreter,
                '',
                'Unknown code interpreter engine: x',
                true,
                const <ChatFileDto>[],
              ),
            ),
            'a user\'s tool named execute_code stays a tool row': (
              [
                executeCode(builtin: false),
                toolResult({'stdout': 'ok'}),
              ],
              (MessageBlockKind.toolCalls, null, null, null, null),
            ),
          };
      for (final MapEntry(key: name, value: (output, expected))
          in cases.entries) {
        final message = answer(
          content: renderStructuredOutputBlocks(
            parseOpenWebUIStructuredOutput(output),
          ),
        ).copyWith(output: output, sources: const <ChatSourceReference>[]);
        final dto = MessageBlocks().forMessage(message).single;
        expect(
          [dto.kind, dto.output, dto.error, dto.isError, dto.files],
          [expected.$1, expected.$2, expected.$3, expected.$4, expected.$5],
          reason: name,
        );
        if (dto.kind == MessageBlockKind.codeInterpreter) {
          expect(dto.code, 'print(3.4)', reason: name);
        }
      }
    });

    test('a code execution carries its result and loads its files by id', () {
      final dtos = MessageBlocks().forMessage(
        answer(content: '').copyWith(
          codeExecutions: const <ChatCodeExecution>[
            ChatCodeExecution(
              id: 'exec-1',
              language: 'python',
              code: 'plot()',
              result: ChatCodeExecutionResult(
                error: 'NameError: plot',
                files: <ChatExecutionFile>[
                  ChatExecutionFile(
                    name: 'chart.png',
                    url: '/api/v1/files/file-7/content',
                  ),
                  ChatExecutionFile(
                    name: 'tracker.png',
                    url: 'https://tracker.example/pixel.png',
                  ),
                ],
              ),
            ),
          ],
        ),
      );
      final execution = dtos.firstWhere(
        (b) => b.kind == MessageBlockKind.codeExecution,
      );
      expect(execution.id, 'exec-1');
      expect(execution.name, isNull);
      expect(execution.code, 'plot()');
      expect(execution.error, 'NameError: plot');
      expect(
        (execution.done, execution.pending, execution.isError),
        (true, false, true),
      );
      // A remote address is never handed to the window.
      expect(execution.files, const <ChatFileDto>[
        ChatFileDto(id: 'file-7', name: 'chart.png'),
      ]);
    });

    test('a file is known by its address\'s path, whatever the query', () {
      final file = chatFileDto(<String, dynamic>{
        'url': '/api/v1/files/file-9/content?attachment=false',
        'name': 'notes.txt',
      });
      expect(file?.id, 'file-9');
    });

    // A canvas, an artifact, a chat or a knowledge base attached on the
    // web is the item's name and kind: its id is the item's, never a file's
    // to fetch. One with no name is not drawn, and still never fetched.
    test('a library item is its name and kind, with nothing to load', () {
      expect(
        chatFileDtos(<Map<String, dynamic>>[
          <String, dynamic>{
            'id': 'cv-1',
            'type': 'canvas',
            'name': 'Tide chart sketch',
            'status': 'processed',
          },
          <String, dynamic>{
            'type': 'collection',
            'id': 'kb-1',
            'name': 'Coastal field guide',
            'description': 'Birds and shells',
          },
          <String, dynamic>{'type': 'artifact', 'id': 'ar-1'},
        ]),
        const <ChatFileDto>[
          ChatFileDto(name: 'Tide chart sketch', libraryKind: 'canvas'),
          ChatFileDto(name: 'Coastal field guide', libraryKind: 'collection'),
        ],
      );
      // Beside uploads, each entry keeps its own way: a library item hides
      // no file, and no file becomes a library item.
      expect(
        chatFileDtos(<Map<String, dynamic>>[
          <String, dynamic>{'file_id': 'legacy-1', 'name': 'old-brief.pdf'},
          <String, dynamic>{
            'type': 'image',
            'url': 'img-1',
            'content_type': 'image/png',
          },
          <String, dynamic>{
            'id': 'cv-1',
            'type': 'canvas',
            'name': 'Tide chart sketch',
          },
          <String, dynamic>{
            'type': 'file',
            'id': 'doc-1',
            'url': 'doc-1',
            'name': 'ferry.pdf',
          },
        ]),
        const <ChatFileDto>[
          ChatFileDto(id: 'legacy-1', name: 'old-brief.pdf'),
          ChatFileDto(
            id: 'img-1',
            name: 'image',
            image: true,
            contentType: 'image/png',
          ),
          ChatFileDto(name: 'Tide chart sketch', libraryKind: 'canvas'),
          ChatFileDto(id: 'doc-1', name: 'ferry.pdf'),
        ],
      );
    });

    // No `/files` route holds it: an id would have a window ask for one.
    test('a file the model showed from a terminal carries where it is, and '
        'nothing to load it by, a picture too', () {
      final blocks = MessageBlocks.toDtos([
        AssistantFilesBlock(
          const [
            {'type': 'file', 'url': 'doc-1', 'name': 'ferry.pdf'},
          ],
          terminalFiles: const [
            ShownTerminalFile(
              serverId: 'box',
              path: '/home/demo/chart.png',
              contentType: 'image/png',
            ),
          ],
          model: '',
        ),
      ]);
      expect(blocks.single.files, const <ChatFileDto>[
        ChatFileDto(id: 'doc-1', name: 'ferry.pdf'),
        ChatFileDto(
          name: 'chart.png',
          contentType: 'image/png',
          terminal: ChatFileTerminalDto(
            serverId: 'box',
            path: '/home/demo/chart.png',
          ),
        ),
      ]);
    });

    test("a terminal's file says whose terminal it is on, its own answer's: "
        'one made again with another model, its earlier version, and two '
        'compared', () {
      ChatMessage answer(String id, String model) => ChatMessage(
        id: id,
        role: 'assistant',
        content: '',
        timestamp: DateTime.utc(2026),
        model: model,
        output: _shownFile,
      );
      String? modelOf(List<MessageBlockDto> blocks) =>
          blocks.single.files!.single.terminal!.modelId;
      final blocks = MessageBlocks();
      expect(modelOf(blocks.forMessage(answer('a1', 'nova'))), 'nova');

      final again = answer('a1', 'otter').copyWith(
        versions: [
          ChatMessageVersion(
            id: 'a1-1',
            content: '',
            timestamp: DateTime.utc(2026),
            model: 'nova',
            output: _shownFile,
          ),
        ],
      );
      expect(modelOf(blocks.forMessage(again)), 'otter');
      expect(modelOf(blocks.forVersion(again, again.versions.single)), 'nova');

      expect(modelOf(blocks.forMessage(answer('left', 'nova'))), 'nova');
      expect(modelOf(blocks.forMessage(answer('right', 'heron'))), 'heron');
    });

    test('a file keeps its name, under whichever key it was saved', () {
      // As Conduit saved a reply's video before, and as tools name one.
      final file = chatFileDto(<String, dynamic>{
        'type': 'video',
        'url': '/api/v1/files/file-otter/content',
        'content_type': 'video/mp4',
        'filename': 'generated-video.mp4',
      });
      expect(
        file,
        const ChatFileDto(
          id: 'file-otter',
          name: 'generated-video.mp4',
          contentType: 'video/mp4',
        ),
      );
      // An empty one names nothing: the file's own record has the name.
      final described = chatFileDto(<String, dynamic>{
        'url': '/api/v1/files/file-9/content',
        'filename': '',
        'file': <String, dynamic>{
          'meta': <String, dynamic>{'name': 'report.pdf'},
        },
      });
      expect(described?.name, 'report.pdf');
    });

    // A file sent to Hermes went to the agent, one sent to LibreChat to a
    // server the window does not load from, and a Direct model's document
    // stayed on the device: the window draws each as a chip with its name,
    // never a file to fetch, nor drops it.
    test('a file sent to Hermes, LibreChat or a Direct model is a chip with '
        'its name', () {
      expect(
        chatFileDtos(<Map<String, dynamic>>[
          <String, dynamic>{
            'type': 'file',
            'source': 'hermes_desktop_file',
            'name': 'tides.txt',
            'content_type': 'text/plain',
          },
          <String, dynamic>{
            'type': 'file',
            'source': 'hermes_desktop_file',
            'name': 'upload_ab12.png',
            'content_type': 'image/png',
          },
          <String, dynamic>{
            'type': 'file',
            'source': 'hermes_responses_file',
            'name': 'ferry.pdf',
          },
          // As the core describes a LibreChat upload, sent or read back.
          <String, dynamic>{
            'type': 'file',
            'url': '/uploads/u-kit/harbour-notes.txt',
            'name': 'harbour-notes.txt',
            'size': 40,
            'content_type': 'text/plain',
            'libreChatFileId': 'lc-file-1',
          },
          <String, dynamic>{
            'type': 'image',
            'url': '/images/u-kit/heron.png',
            'name': 'heron.png',
            'content_type': 'image/png',
            'libreChatFileId': 'lc-file-2',
          },
          // As the core describes a Direct document read on the device, and
          // a PDF that goes to OpenRouter with each message: their `url` is
          // the device's attachment id, not a server's file.
          <String, dynamic>{
            'type': 'file',
            'source': 'direct_local',
            'id': 'doc-tides',
            'url': 'attachment-tides',
            'name': 'tide-table.csv',
            'filename': 'tide-table.csv',
            'size': 120,
            'content_type': 'text/csv',
            'direct_extracted_text': 'high,low',
          },
          <String, dynamic>{
            'type': 'file',
            'source': 'direct_openrouter_pdf',
            'url': 'attachment-ferry',
            'name': 'ferry-times.pdf',
            'filename': 'ferry-times.pdf',
            'size': 900,
            'content_type': 'application/pdf',
          },
          // An old copy, which says it by its id alone.
          <String, dynamic>{
            'type': 'file',
            'url': 'hermes-local:heron-notes',
            'name': 'heron-notes.txt',
          },
        ]),
        const <ChatFileDto>[
          ChatFileDto(name: 'tides.txt', contentType: 'text/plain'),
          ChatFileDto(name: 'upload_ab12.png', contentType: 'image/png'),
          ChatFileDto(name: 'ferry.pdf'),
          ChatFileDto(name: 'harbour-notes.txt', contentType: 'text/plain'),
          ChatFileDto(name: 'heron.png', contentType: 'image/png'),
          ChatFileDto(name: 'tide-table.csv', contentType: 'text/csv'),
          ChatFileDto(name: 'ferry-times.pdf', contentType: 'application/pdf'),
          ChatFileDto(name: 'heron-notes.txt'),
        ],
      );
    });

    test('a refused tool definition is flagged for the window\'s advice', () {
      final dtos = MessageBlocks().forMessage(
        answer(content: '').copyWith(
          error: const ChatMessageError(
            content: 'HTTP 400: model does not support tools',
          ),
        ),
      );
      final error = dtos.firstWhere((b) => b.kind == MessageBlockKind.error);
      expect(error.type, 'directToolsUnsupported');
      expect(error.error, 'HTTP 400: model does not support tools');
    });

    // #1860: a server set to Always that Tailscale could not reach: the
    // core keeps the words in English; each window says them its way.
    test('a turn that went to no server says why', () {
      for (final (text, type) in [
        (kTailscaleNotConnectedMessage, 'tailscaleAlwaysNotConnected'),
        (kTailscaleNotInBuildMessage, 'tailscaleAlwaysNotInBuild'),
        (kMessageNotSentMessage, 'messageNotSent'),
        (kSettingsUnreadMessage, 'settingsUnread'),
        (kTailscaleNoRouteMessage, 'tailscaleAlwaysNoRoute'),
        (kTailscaleNotAllowedMessage, 'tailscaleNotAllowed'),
        (kSavedServersUnreadMessage, 'savedServersUnread'),
      ]) {
        final dtos = MessageBlocks().forMessage(
          answer(content: '').copyWith(error: ChatMessageError(content: text)),
        );
        final error = dtos.firstWhere((b) => b.kind == MessageBlockKind.error);
        expect(error.type, type);
      }
    });

    test('a file not taken gives its reason, with the file and the limit its '
        'sentence holds', () {
      for (final refusal in const [
        FileRefusal(FileRefusalReason.attachedElsewhere),
        FileRefusal(FileRefusalReason.tooMuchChatPdfText),
        FileRefusal(FileRefusalReason.fileUnreadable),
        FileRefusal(FileRefusalReason.fileUnreadable, name: 'tides.pdf'),
        FileRefusal(FileRefusalReason.tooManyImages, limit: 1),
        FileRefusal(FileRefusalReason.tooManyImages, limit: 4),
        FileRefusal(FileRefusalReason.fileTooLarge, name: 'a: b.txt', limit: 8),
      ]) {
        final dtos = MessageBlocks().forMessage(
          answer(content: '').copyWith(
            error: ChatMessageError(
              content: fileRefusalStoredText(refusal),
            ),
          ),
        );
        final error = dtos.firstWhere((b) => b.kind == MessageBlockKind.error);
        expect(
          (error.type, error.errorName, error.errorLimit),
          (refusal.reason.name, refusal.name, refusal.limit),
        );
      }
    });

    test('a held reply a polling-only server may still write says so', () {
      final dtos = MessageBlocks().forMessage(
        answer(content: '').copyWith(
          error: const ChatMessageError(content: kHeldReplyUnresolvedMessage),
        ),
      );
      final error = dtos.firstWhere((b) => b.kind == MessageBlockKind.error);
      expect(error.type, 'heldReplyStillRunning');
    });

    test("a failed relay to one of the user's devices is named for the "
        "window's words, from what the answer recorded", () {
      const text = 'Open WebUI: Server Connection Error';
      for (final (relay, type) in const <(TetherRelayFailure, String)>[
        (TetherRelayFailure.interrupted, 'tetherInterrupted'),
        (TetherRelayFailure.unavailable, 'tetherUnavailable'),
        (TetherRelayFailure.busy, 'tetherBusy'),
      ]) {
        final dtos = MessageBlocks().forMessage(
          answer(content: '').copyWith(
            error: ChatMessageError(content: text, relay: relay),
          ),
        );
        final error = dtos.firstWhere((b) => b.kind == MessageBlockKind.error);
        expect(error.type, type);
        expect(error.error, text);
      }

      // Words alone are the server's to show.
      final dtos = MessageBlocks().forMessage(
        answer(content: '').copyWith(
          error: const ChatMessageError(
            content: 'Tether service is unavailable.',
          ),
        ),
      );
      final error = dtos.firstWhere((b) => b.kind == MessageBlockKind.error);
      expect(const [
        'tetherInterrupted',
        'tetherUnavailable',
        'tetherBusy',
      ], isNot(contains(error.type)));
    });

    test('a reasoning header that kept its timing in the summary', () {
      final dtos = MessageBlocks().forMessage(
        answer(
          content:
              '<details type="reasoning" done="true">\n'
              '<summary>Thought for 7 seconds</summary>\n'
              'Quietly.\n'
              '</details>\n\nDone.',
        ),
      );
      final reasoning = dtos.first;
      expect(reasoning.title, ReasoningTitle.thoughtFor);
      expect(reasoning.durationSeconds, 7);
      expect(reasoning.summary, 'Thought for 7 seconds');
    });

    test('sections next to each other carry one group; a call waiting on '
        'the user says so', () {
      final dtos = MessageBlocks().forMessage(
        answer(
          content:
              '<details type="reasoning" done="true" duration="2">\n'
              '<summary>Thought for 2 seconds</summary>\nWhich port?\n'
              '</details>\n\n'
              '<details type="tool_calls" done="true" id="c1" name="tides" '
              'arguments="{}" result="&quot;06:12&quot;">\n'
              '<summary>Tool Executed</summary>\n</details>\n\n'
              '<details type="tool_calls" done="false" id="c2" name="mail" '
              'arguments="{}" status="pending">\n'
              '<summary>Executing...</summary>\n</details>\n\nDone.',
        ),
      );
      const group = SectionGroupDto(
        id: '0',
        tools: <ToolCountDto>[ToolCountDto(name: 'tides')],
      );
      expect([for (final dto in dtos) dto.group], [group, group, null, null]);
      expect([for (final call in dtos[1].calls!) call.waiting], [false, true]);
    });
  });

  test('a 32K answer streams at well under a frame per tick', () {
    final full = _longAnswer(32 * 1024);
    final message = answer(content: '').copyWith(isStreaming: true);
    const chunk = 48; // About what a fast model writes in 16 ms.

    // Every tick does what TurnsService does: build the blocks, put them on
    // the wire and encode the frame.
    void tick(String content, StreamingContentBlocks? live) {
      final blocks = MessageBlocks.toDtos(
        assistantMessageBlocks(message, content: content, live: live),
      );
      jsonEncode(
        TurnBlocks(chatId: 'c', messageId: 'm', blocks: blocks).toJson(),
      );
    }

    // Warm up the parsers.
    for (var end = 0; end < 4096; end += 512) {
      tick(full.substring(0, end), null);
    }

    // Each tick's work in this thread's CPU time: the wall clock would also
    // count the waits for a core on a busy machine, which is not the
    // daemon's work. The wall clock is printed beside it.
    final live = StreamingContentBlocks();
    final watch = Stopwatch();
    var ticks = 0;
    var total = 0;
    var lateTotal = 0;
    var lateTicks = 0;
    for (var end = chunk; end <= full.length; end += chunk) {
      final before = threadCpuMicros();
      watch.start();
      tick(full.substring(0, end), live);
      watch.stop();
      final spent = threadCpuMicros() - before;
      total += spent;
      ticks++;
      if (end > full.length * 3 ~/ 4) {
        lateTotal += spent;
        lateTicks++;
      }
    }
    final average = total / ticks;
    final lateAverage = lateTotal / lateTicks;
    final wallAverage = watch.elapsedMicroseconds / ticks;

    final whole = Stopwatch()..start();
    for (var i = 0; i < 5; i++) {
      tick(full, null);
    }
    final uncached = whole.elapsedMicroseconds / 5;
    final timing =
        'per tick: ${(average / 1000).toStringAsFixed(2)} ms on average, '
        '${(lateAverage / 1000).toStringAsFixed(2)} ms over the last quarter '
        '(${threadCpuTimeAvailable ? 'CPU' : 'wall-clock'} time; '
        '${(wallAverage / 1000).toStringAsFixed(2)} ms wall-clock); '
        'uncached ${(uncached / 1000).toStringAsFixed(2)} ms '
        '($ticks ticks, ${full.length} chars)';
    expect(average, lessThan(4000), reason: timing);
    expect(lateAverage, lessThan(4000), reason: timing);
  });
}

/// An invented long answer: headings, prose with prices, math and
/// citations, lists, code and a tool call now and then.
String _longAnswer(int length) {
  final out = StringBuffer(
    '<details type="reasoning" done="true" duration="3">\n'
    '<summary>Thought for 3 seconds</summary>\n'
    '&gt; Plan the answer.\n'
    '</details>\n\n',
  );
  for (var i = 1; out.length < length; i++) {
    out
      ..write('## Section $i\n\n')
      ..write(
        'The harbour fee is \$5 and the swell grows as \$x^2\$ [1]. '
        'Tides **rise** and fall twice a day, see [1].\n\n',
      )
      ..write('- one point with `code \$x`\n- another point\n\n')
      ..write('```python\nprint("tide $i")\nheight = 1.5\n```\n\n')
      ..write('\$\$\n\\int_0^1 h(t)\\,dt\n\$\$\n\n');
    if (i % 7 == 0) {
      out.write(
        '<details type="tool_calls" done="true" id="c$i" name="tides" '
        'arguments="{}" result="&quot;ok&quot;">\n'
        '<summary>Tool Executed</summary>\n</details>\n\n',
      );
    }
  }
  return out.toString();
}
