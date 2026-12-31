import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/mappers/chat_blob_mapper.dart';
import 'package:drift/native.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/message_voice.dart';
import 'package:conduit_core/services/conversation_parsing.dart';
import 'package:conduit_core/services/direct_replay_output.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:test/test.dart';

void main() {
  test('a compaction summary is written back with its message only', () {
    ChatMessage message(String id, {String? summary}) => ChatMessage(
      id: id,
      role: 'user',
      content: 'And back?',
      timestamp: DateTime.fromMillisecondsSinceEpoch(1700000000000),
      contextSummary: summary,
    );
    check(
      localEchoRowForMessage(
        'chat-1',
        message('q1', summary: 'The crew sails at dawn.'),
      ).payload['contextSummary'],
    ).equals('The crew sails at dawn.');
    check(
      localEchoRowForMessage('chat-1', message('q2')).payload,
    ).not((p) => p.containsKey('contextSummary'));
  });

  group('localEchoRowForMessage', () {
    final message = ChatMessage(
      id: 'assistant-1',
      role: 'assistant',
      content: 'Answer',
      timestamp: DateTime.fromMillisecondsSinceEpoch(1700000000000),
      model: 'gpt-4o',
      isStreaming: false,
      metadata: const <String, dynamic>{'modelName': 'GPT-4o'},
      output: const <Map<String, dynamic>>[
        <String, dynamic>{'type': 'text', 'text': 'Answer'},
      ],
      files: const <Map<String, dynamic>>[
        <String, dynamic>{'type': 'image', 'url': 'https://x/img.png'},
      ],
      embeds: const <Map<String, dynamic>>[
        <String, dynamic>{'html': '<iframe></iframe>'},
      ],
      usage: const <String, dynamic>{'total_tokens': 42},
      sources: const <ChatSourceReference>[
        ChatSourceReference(
          id: 'src-1',
          title: 'Docs',
          url: 'https://example.com',
          snippet: 'Snippet text',
          type: 'web_search',
        ),
      ],
      statusHistory: const <ChatStatusUpdate>[
        ChatStatusUpdate(description: 'Searching', done: true),
      ],
      codeExecutions: const <ChatCodeExecution>[
        ChatCodeExecution(
          id: 'exec-1',
          name: 'run',
          language: 'python',
          code: 'print(1)',
          result: ChatCodeExecutionResult(output: '1'),
        ),
      ],
      followUps: const <String>['Next?'],
      error: const ChatMessageError(content: 'boom'),
    );

    test('an answer names its model where Open WebUI\'s page looks for it, and '
        'a question names none', () {
      // A model its server doesn't have, a Hermes agent's say, would stand
      // there by its id.
      final answer = localEchoRowForMessage('chat-1', message).payload;
      check(answer['modelName']).equals('GPT-4o');
      final question = message.copyWith(role: 'user', error: null);
      check(localEchoRowForMessage('chat-1', question).payload)
          .not((p) => p.containsKey('modelName'));
      final older = message.copyWith(
        metadata: {'modelName': ' ', 'model_name': 'Harbour'},
      );
      check(localEchoRowForMessage('chat-1', older).payload['modelName'])
          .equals('Harbour');
      final unnamed = message.copyWith(metadata: null);
      check(localEchoRowForMessage('chat-1', unnamed).payload)
          .not((p) => p.containsKey('modelName'));
    });

    test('carries every durable field the sync outbox must replay', () {
      // The outbox rebuilds the full chat blob from these rows and the server
      // replaces each message object wholesale — a key missing here is a key
      // wiped from the server copy on the next push.
      final payload = localEchoRowForMessage('chat-1', message).payload;

      const durableKeys = {
        'id',
        'parentId',
        'childrenIds',
        'role',
        'content',
        'timestamp',
        'isStreaming',
        'done',
        'model',
        'metadata',
        'output',
        'files',
        'embeds',
        'usage',
        'sources',
        'statusHistory',
        'code_executions',
        'followUps',
        'error',
      };
      check(durableKeys.difference(payload.keys.toSet())).isEmpty();
    });

    test('persists sources and code executions in the server shape', () {
      // The OWUI web client reads citation-shaped `sources` and snake_case
      // `code_executions`; client-model shapes would break that client for
      // any chat synced from Conduit.
      final payload = localEchoRowForMessage('chat-1', message).payload;

      final source =
          (payload['sources'] as List).single as Map<String, dynamic>;
      check(source['source']).isA<Map<String, dynamic>>();
      check(source['document']).isA<List<dynamic>>();
      check(source.containsKey('snippet')).isFalse();

      final execution =
          (payload['code_executions'] as List).single as Map<String, dynamic>;
      check(execution['id']).equals('exec-1');
      check((execution['result'] as Map<String, dynamic>)['output'])
          .equals('1');
      check(payload.containsKey('codeExecutions')).isFalse();
    });

    group('persisted content (issue #703)', () {
      const renderedDetails =
          '<details type="tool_calls" done="true" id="call-1" '
          'name="get_weather" arguments="{&quot;city&quot;:&quot;Oslo&quot;}" '
          'result="&quot;Sunny&quot;">\n'
          '<summary>Tool Executed</summary>\n</details>\n';
      const structuredOutput = <Map<String, dynamic>>[
        <String, dynamic>{
          'type': 'function_call',
          'id': 'call-1',
          'call_id': 'call-1',
          'name': 'get_weather',
          'arguments': '{"city":"Oslo"}',
          'status': 'completed',
        },
        <String, dynamic>{
          'type': 'function_call_output',
          'call_id': 'call-1',
          'output': '"Sunny"',
        },
        <String, dynamic>{
          'type': 'message',
          'id': 'msg-1',
          'role': 'assistant',
          'status': 'completed',
          'content': <Map<String, dynamic>>[
            <String, dynamic>{'type': 'output_text', 'text': 'It is sunny.'},
          ],
        },
      ];

      ChatMessage assistant({
        required String content,
        List<Map<String, dynamic>>? output,
      }) => ChatMessage(
        id: 'assistant-2',
        role: 'assistant',
        content: content,
        timestamp: DateTime.fromMillisecondsSinceEpoch(1700000000000),
        model: 'gpt-4o',
        isStreaming: false,
        output: output,
      );

      test('stores the output message text, not the rendered details', () {
        // The OWUI web client persists `content = getOutputText(output)` and
        // rebuilds the <details> presentation from `output` on load; pushing
        // the rendered markup leaks it into shares and exports.
        final row = localEchoRowForMessage(
          'chat-1',
          assistant(
            content: '${renderedDetails}It is sunny.',
            output: structuredOutput,
          ),
        );

        check(row.payload['content']).equals('It is sunny.');
        check(row.content).equals('It is sunny.');
        check(row.payload['output'])
            .isA<List<Object?>>()
            .deepEquals(structuredOutput);
      });

      test('keeps content byte-for-byte when the message has no output', () {
        const content = '${renderedDetails}It is sunny.';
        final row = localEchoRowForMessage(
          'chat-1',
          assistant(content: content, output: null),
        );

        check(row.payload['content']).equals(content);
        check(row.content).equals(content);
        check(row.payload.containsKey('output')).isFalse();
      });

      test('leaves user messages untouched', () {
        const content =
            '<details type="tool_calls"><summary>x</summary>'
            '</details>\nPlease keep this literally.';
        final user = ChatMessage(
          id: 'user-1',
          role: 'user',
          content: content,
          timestamp: DateTime.fromMillisecondsSinceEpoch(1700000000000),
          output: structuredOutput,
        );

        check(localEchoRowForMessage('chat-1', user).payload['content'])
            .equals(content);
      });

      test('an answer read from the server goes back with its output as '
          'stored, whichever kinds it shows', () {
        // The kinds the desktop reads for showing: a tool result in parts
        // with its labels, a sub-agent's task, the server's code
        // interpreter (both ways), a compaction (each state).
        Map<String, dynamic> call(String id, String name, Object? args) => {
          'type': 'function_call',
          'id': id,
          'call_id': id,
          'name': name,
          'arguments': args,
          'status': 'completed',
          'tool_type': 'builtin',
          'tool_id': 'builtin:$name',
          'display_labels': {'running': 'Working', 'completed': 'Worked'},
        };
        Map<String, dynamic> result(String id, String text) => {
          'type': 'function_call_output',
          'id': 'out-$id',
          'call_id': id,
          'status': 'completed',
          'output': [
            {'type': 'input_text', 'text': text},
            {'type': 'input_image', 'image_url': 'data:image/png;base64,AA=='},
          ],
        };
        final kinds = <String, List<Map<String, dynamic>>>{
          'tool result in parts': [
            call('t1', 'get_current_timestamp', '{}'),
            result('t1', '{"t":1}'),
          ],
          'sub-agent': [
            call('s1', 'delegate_task', '{"title":"Count","task":"Count"}'),
            result('s1', '{"status":"dispatched"}'),
          ],
          'execute_code': [
            call('e1', 'execute_code', '{"code":"print(1)"}'),
            result('e1', '{"status":"success","stdout":"1","result":""}'),
          ],
          'legacy code interpreter': [
            {
              'type': 'open_webui:code_interpreter',
              'id': 'ci1',
              'status': 'completed',
              'lang': 'python',
              'code': 'print(1)',
              'output': {'stdout': '\u001b[0;31m1\u001b[0m', 'stderr': ''},
            },
          ],
          'compaction done': [
            {
              'type': 'open_webui:context_compaction',
              'id': 'cc1',
              'status': 'completed',
              'call_id': 't1',
              'summary': 'Earlier turns, in short.',
            },
          ],
          'compaction failed': [
            {
              'type': 'open_webui:context_compaction',
              'id': 'cc2',
              'status': 'failed',
            },
          ],
          'compaction running': [
            {
              'type': 'open_webui:context_compaction',
              'id': 'cc3',
              'status': 'in_progress',
            },
          ],
        };
        for (final MapEntry(key: name, value: items) in kinds.entries) {
          final output = <Map<String, dynamic>>[
            ...items,
            <String, dynamic>{
              'type': 'message',
              'id': 'msg-$name',
              'role': 'assistant',
              'status': 'completed',
              'content': [
                {'type': 'output_text', 'text': 'Done.'},
              ],
            },
          ];
          final stored = jsonDecode(jsonEncode(output));
          final read = parseFullConversation({
            'id': 'chat-1',
            'title': 'Kinds',
            'chat': {
              'history': {
                'currentId': 'a1',
                'messages': {
                  'q1': {
                    'id': 'q1',
                    'role': 'user',
                    'content': 'Go',
                    'childrenIds': ['a1'],
                    'timestamp': 1700000000,
                  },
                  'a1': {
                    'id': 'a1',
                    'parentId': 'q1',
                    'role': 'assistant',
                    'content': 'Done.',
                    'done': true,
                    'output': output,
                    'timestamp': 1700000001,
                  },
                },
              },
            },
          });
          final answer = ChatMessage.fromJson(
            Map<String, dynamic>.from((read['messages'] as List).last as Map),
          );
          final row = localEchoRowForMessage('chat-1', answer);
          check(
            because: name,
            jsonDecode(jsonEncode(row.payload['output'])) as List,
          ).deepEquals(stored as List);
          check(because: name, row.payload['content']).equals('Done.');
        }
      });

      test('a message the server wrote goes back with its meta exactly as '
          'stored, through the database\'s write of a local copy', () async {
        final metas = <String, Map<String, dynamic>>{
          'sub-agent report': {
            'internal': true,
            'type': 'subagent',
            'delegation_id': 'deleg_ab12cd34',
            'subagent_chat_id': 'chat-sub',
          },
          'merged reports': {
            'internal': true,
            'type': 'subagent',
            'delegation_ids': ['deleg_a', 'deleg_b'],
            'subagent_chat_ids': ['chat-a', 'chat-b'],
          },
          'pending report': {
            'internal': true,
            'type': 'subagent',
            'delegation_id': 'deleg_c',
            'status': 'pending',
          },
          'timer': {'internal': true, 'type': 'timer', 'timer_id': 'chat-t'},
          'message': {'internal': true, 'type': 'message'},
          'command result': {
            'internal': true,
            'type': 'process',
            'process_id': 'proc_7f3a',
          },
          'merged command results': {
            'internal': true,
            'type': 'process',
            'process_ids': ['proc_a', 'proc_b'],
          },
        };
        for (final MapEntry(key: name, value: meta) in metas.entries) {
          final db = AppDatabase(NativeDatabase.memory());
          addTearDown(db.close);
          await db.chatsDao.upsertEnvelopeStub(
            id: 'chat-1',
            title: 'Server rows',
            createdAt: 1,
            updatedAt: 1,
          );
          final stored = <String, dynamic>{
            'id': 's1',
            'parentId': 'a1',
            'childrenIds': <String>[],
            'role': 'user',
            'content':
                '[ASYNC SUBAGENT COMPLETE - deleg_ab12cd34]\nStatus: '
                'completed   Duration: 1.0s\n--- RESULT ---\nDone.',
            'model': 'tide-model',
            'meta': meta,
            'timestamp': 1700000001,
          };
          await db.messagesDao.upsertLocalEcho(
            MessageRowData(
              id: 's1',
              chatId: 'chat-1',
              parentId: 'a1',
              role: 'user',
              content: stored['content'] as String,
              createdAt: 1700000001,
              orderIndex: 0,
              payload: stored,
            ),
          );
          final read = parseFullConversation({
            'id': 'chat-1',
            'title': 'Server rows',
            'chat': {
              'history': {
                'currentId': 's1',
                'messages': {'s1': stored},
              },
            },
          });
          final message = ChatMessage.fromJson(
            Map<String, dynamic>.from((read['messages'] as List).single as Map),
          );
          check(because: name, message.serverWritten).isNotNull();

          await db.messagesDao.upsertLocalEcho(
            localEchoRowForMessage('chat-1', message),
          );
          final payload = jsonDecode(
            (await db.messagesDao.getMessage('chat-1', 's1'))!.payload,
          ) as Map<String, dynamic>;
          check(
            because: name,
            payload['meta'],
          ).isA<Map<String, dynamic>>().deepEquals(meta);
          check(because: name, payload['content']).equals(stored['content']);
          check(because: name, payload.containsKey('serverWritten')).isFalse();
          check(
            because: name,
            (payload['metadata'] as Map?)?.containsKey('serverWritten') ??
                false,
          ).isFalse();
        }
      });

      test('direct payload stores the output message text too', () {
        final payload = directPersistedMessagePayloadForTest(
          assistant(
            content: '${renderedDetails}It is sunny.',
            output: structuredOutput,
          ),
        );

        check(payload['content']).equals('It is sunny.');
        check(payload['output'])
            .isA<List<Object?>>()
            .deepEquals(structuredOutput);
      });

      test('direct payload holds a picture once', () {
        const picture = 'data:image/png;base64,aGVyb24=';
        final payload = directPersistedMessagePayloadForTest(
          ChatMessage(
            id: 'user-1',
            role: 'user',
            content: 'What is this?',
            timestamp: DateTime.utc(2026, 7, 13),
            attachmentIds: const [picture],
            files: const [
              {'type': 'image', 'url': picture},
            ],
          ),
        );

        check(picture.allMatches(jsonEncode(payload))).length.equals(1);
        check((payload['files'] as List).single as Map)['url'].equals(picture);
      });

      test('direct payload keeps the rendered content for a replay mirror', () {
        // On load the direct replay mirror short-circuits the structured
        // output re-synthesis, so the rendered content is the only copy of
        // the reasoning/tool presentation the UI can show.
        const content =
            '<details type="reasoning" done="true" duration="2">\n'
            '<summary>Thought for 2 seconds</summary>\n> hmm\n</details>\n'
            'It is sunny.';
        final payload = directPersistedMessagePayloadForTest(
          assistant(
            content: content,
            output: buildConduitDirectReplayOutput(
              assistantMessageId: 'assistant-2',
              rawContent: 'It is sunny.',
            ),
          ),
        );

        check(payload['content']).equals(content);
      });
    });

    test('stores a voice record where Open WebUI reads it', () {
      // The server replays `meta.voice` to the chat model; metadata is only
      // Conduit's mirror, and copying a record there would double its size.
      const voice = <String, dynamic>{
        'call_id': 'call-1',
        'model': 'gpt-realtime',
        'speech': [
          {'item_id': 'item-1', 'transcript': 'Sure, one moment.'},
        ],
      };
      final payload = localEchoRowForMessage(
        'chat-1',
        message.copyWith(
          metadata: const <String, dynamic>{
            'modelName': 'GPT-4o',
            kMessageVoiceMetadataKey: voice,
          },
        ),
      ).payload;

      check(payload['meta']).isA<Map<String, dynamic>>().deepEquals({
        'voice': voice,
      });
      check(payload['metadata']).isA<Map<String, dynamic>>().deepEquals({
        'modelName': 'GPT-4o',
      });
    });

    test('writes no meta for a message without a voice record', () {
      final payload = localEchoRowForMessage('chat-1', message).payload;

      check(payload.containsKey('meta')).isFalse();
    });
  });
}
