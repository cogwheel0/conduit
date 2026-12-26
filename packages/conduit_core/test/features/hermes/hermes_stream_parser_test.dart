import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/hermes/models/hermes_run_event.dart';
import 'package:conduit_core/features/hermes/services/hermes_stream_parser.dart';
import 'package:test/test.dart';

Stream<List<int>> _sse(List<String> chunks) =>
    Stream<List<int>>.fromIterable(chunks.map(utf8.encode));

const _usage = {'input_tokens': 600, 'output_tokens': 70, 'total_tokens': 670};

void main() {
  group('extractHermesOutputText', () {
    test('rejects a wide output before queueing all children', () {
      final output = List<Object?>.filled(100000, null, growable: false);

      check(() => extractHermesOutputText(output)).throws<FormatException>();
    });

    test('allows exactly the configured node budget', () {
      final output = List<Object?>.filled(99999, null, growable: false);

      check(extractHermesOutputText(output)).isEmpty();
    });
  });

  group('parseHermesRunStream', () {
    test('empty terminal lifecycle data still emits done', () async {
      final events = await parseHermesRunStream(
        _sse(['event: run.completed\ndata:\n\n']),
      ).toList();

      check(events).length.equals(1);
      check(events.single).isA<HermesRunDone>();
    });

    test('event-only remote cancellation is a terminal error', () async {
      for (final status in const ['cancelled', 'canceled', 'stopped']) {
        final events = await parseHermesRunStream(
          _sse(['event: run.$status\ndata:\n\n']),
        ).toList();

        final expected = status == 'stopped'
            ? 'Hermes run was stopped.'
            : 'Hermes run was cancelled.';
        check(events).length.equals(2);
        check(events.first)
            .isA<HermesRunError>()
            .has((event) => event.message, 'message')
            .equals(expected);
        check(events.last).isA<HermesRunDone>();
      }
    });

    test('status-only remote cancellation is a terminal error', () async {
      final events = await parseHermesRunStream(
        _sse(['data: {"status":"stopped"}\n\n']),
      ).toList();

      check(events).length.equals(2);
      check(events.first)
          .isA<HermesRunError>()
          .has((event) => event.message, 'message')
          .equals('Hermes run was stopped.');
      check(events.last).isA<HermesRunDone>();
    });

    test('status-only incomplete response is a terminal error', () async {
      final events = await parseHermesRunStream(
        _sse(['data: {"status":"incomplete"}\n\n']),
      ).toList();

      check(events).length.equals(2);
      check(events.first)
          .isA<HermesRunError>()
          .has((event) => event.message, 'message')
          .equals('The Hermes response was incomplete.');
      check(events.last).isA<HermesRunDone>();
    });

    test('empty non-terminal Hermes events remain ignorable', () async {
      final events = await parseHermesRunStream(
        _sse(['event: tool.started\ndata:\n\n']),
      ).toList();

      check(events).isEmpty();
    });

    test('maps token deltas, tool start/complete, and done', () async {
      final events = await parseHermesRunStream(
        _sse([
          'event: tool.started\ndata: {"tool":"terminal"}\n\n',
          'data: {"choices":[{"delta":{"content":"Hi"}}]}\n\n',
          'event: tool.completed\ndata: {"tool":"terminal","status":"completed"}\n\n',
          'data: [DONE]\n\n',
        ]),
      ).toList();

      check(events).has((e) => e.length, 'length').equals(4);

      check(events[0]).isA<HermesToolProgress>()
        ..has((e) => e.toolName, 'toolName').equals('terminal')
        ..has((e) => e.done, 'done').isFalse();
      check(events[1])
          .isA<HermesTokenDelta>()
          .has((e) => e.content, 'content')
          .equals('Hi');
      check(events[2]).isA<HermesToolProgress>()
        ..has((e) => e.toolName, 'toolName').equals('terminal')
        ..has((e) => e.done, 'done').isTrue();
      check(events[3]).isA<HermesRunDone>();
    });

    test(
      'run.failed with a falsy error marker yields a generic error',
      () async {
        final events = await parseHermesRunStream(
          _sse(['event: run.failed\ndata: {"error":"False"}\n\n']),
        ).toList();

        check(events.whereType<HermesRunError>()).isNotEmpty();
        check(events.whereType<HermesRunError>().first)
            .has((e) => e.message, 'message')
            .equals('Hermes run failed.');
      },
    );

    test('run.failed with a real error preserves the message', () async {
      final events = await parseHermesRunStream(
        _sse(['event: run.failed\ndata: {"error":"boom"}\n\n']),
      ).toList();

      check(events.whereType<HermesRunError>().first)
          .has((e) => e.message, 'message')
          .equals('boom');
    });

    test('response.failed surfaces an error event', () async {
      final events = await parseHermesRunStream(
        _sse(['event: response.failed\ndata: {"status":"failed"}\n\n']),
      ).toList();

      check(events.whereType<HermesRunError>()).isNotEmpty();
      check(events.whereType<HermesRunDone>()).isNotEmpty();
    });

    test('a failed tool event is marked terminal (done)', () async {
      final events = await parseHermesRunStream(
        _sse([
          'event: tool.completed\ndata: {"tool":"terminal","status":"failed"}\n\n',
        ]),
      ).toList();

      check(events.whereType<HermesToolProgress>().first)
          .has((e) => e.done, 'done')
          .isTrue();
    });

    test('tool.failed keeps a string error scoped to the tool', () async {
      final events = await parseHermesRunStream(
        _sse([
          'event: tool.failed\n'
              'data: {"tool":"terminal","error":"command failed"}\n\n',
        ]),
      ).toList();

      check(events).has((e) => e.length, 'length').equals(1);
      check(events.single).isA<HermesToolProgress>()
        ..has((e) => e.toolName, 'toolName').equals('terminal')
        ..has((e) => e.done, 'done').isTrue()
        ..has((e) => e.failed, 'failed').isTrue()
        ..has((e) => e.detail, 'detail').equals('command failed');
      check(events.whereType<HermesRunError>()).isEmpty();
    });

    test('tool.failed keeps a structured error scoped to the tool', () async {
      final events = await parseHermesRunStream(
        _sse([
          'event: tool.failed\n'
              'data: {"tool":"web_search",'
              '"error":{"message":"provider unavailable"}}\n\n',
        ]),
      ).toList();

      check(events).has((e) => e.length, 'length').equals(1);
      check(events.single).isA<HermesToolProgress>()
        ..has((e) => e.toolName, 'toolName').equals('web_search')
        ..has((e) => e.done, 'done').isTrue()
        ..has((e) => e.failed, 'failed').isTrue()
        ..has((e) => e.detail, 'detail').equals('provider unavailable');
      check(events.whereType<HermesRunError>()).isEmpty();
    });

    test('tool.error is failed and terminal', () async {
      final events = await parseHermesRunStream(
        _sse([
          'event: tool.error\n'
              'data: {"tool":"terminal","error":"permission denied"}\n\n',
        ]),
      ).toList();

      check(events).length.equals(1);
      check(events.single).isA<HermesToolProgress>()
        ..has((e) => e.toolName, 'toolName').equals('terminal')
        ..has((e) => e.done, 'done').isTrue()
        ..has((e) => e.failed, 'failed').isTrue()
        ..has((e) => e.detail, 'detail').equals('permission denied');
      check(events.whereType<HermesRunError>()).isEmpty();
    });

    for (final eventType in [
      'tool.cancelled',
      'tool.canceled',
      'tool.stopped',
    ]) {
      test('$eventType without a status is marked terminal (done)', () async {
        final events = await parseHermesRunStream(
          _sse(['event: $eventType\ndata: {"tool":"terminal"}\n\n']),
        ).toList();

        check(events).has((e) => e.length, 'length').equals(1);
        check(events.single).isA<HermesToolProgress>()
          ..has((e) => e.toolName, 'toolName').equals('terminal')
          ..has((e) => e.done, 'done').isTrue();
      });
    }

    test('decodes an approval-requested event', () async {
      final events = await parseHermesRunStream(
        _sse([
          'event: approval.requested\ndata: {"approval_id":"a1","summary":"Run rm -rf?"}\n\n',
        ]),
      ).toList();

      check(events).has((e) => e.length, 'length').equals(1);
      check(events[0]).isA<HermesApprovalRequested>()
        ..has((e) => e.approvalId, 'approvalId').equals('a1')
        ..has((e) => e.summary, 'summary').equals('Run rm -rf?');
    });

    test('decodes the official approval.request run payload', () async {
      final events = await parseHermesRunStream(
        _sse([
          'data: {"event":"approval.request","run_id":"run_0123abcdef","timestamp":1720000000.0,"command":"rm -rf /tmp/nope","description":"dangerous command","choices":["once","session","always","deny"]}\n\n',
        ]),
      ).toList();

      check(events).has((e) => e.length, 'length').equals(1);
      check(events.single).isA<HermesApprovalRequested>()
        ..has((e) => e.approvalId, 'approvalId').equals('run_0123abcdef')
        ..has((e) => e.summary, 'summary').equals('dangerous command')
        ..has(
          (e) => e.raw['choices'] as List<Object?>,
          'raw choices',
        ).deepEquals(['once', 'session', 'always', 'deny']);
    });

    test('decodes a v0.23 approval prompt with its exact identity', () async {
      final events = await parseHermesRunStream(
        _sse([
          'id: 4\ndata: {"event":"approval.request","run_id":"run_5be1c0de","timestamp":1800000000.5,"kind":"approval","prompt_id":"prm_7f3a91c2","execution_generation":3,"command":"rm -rf /srv/example/cache","description":"remove a cache folder","choices":["once","deny","session","always"],"seq":4}\n\n',
        ]),
      ).toList();

      check(events).length.equals(1);
      check(events.single).isA<HermesApprovalRequested>()
        ..has((e) => e.approvalId, 'approvalId').equals('prm_7f3a91c2')
        ..has((e) => e.executionGeneration, 'generation').equals(3)
        ..has((e) => e.summary, 'summary').equals('remove a cache folder');
    });

    test(
      'a prompt without an integer generation keeps the old identity',
      () async {
        final events = await parseHermesRunStream(
          _sse([
            'data: {"event":"approval.request","run_id":"run_5be1c0de","prompt_id":"prm_7f3a91c2","execution_generation":"3","description":"remove a cache folder"}\n\n',
          ]),
        ).toList();

        check(events.single).isA<HermesApprovalRequested>()
          ..has((e) => e.approvalId, 'approvalId').equals('run_5be1c0de')
          ..has((e) => e.executionGeneration, 'generation').isNull();
      },
    );

    test('settled prompts close their card instead of reopening it', () async {
      final events = await parseHermesRunStream(
        _sse([
          'data: {"event":"approval.request","run_id":"run_5be1c0de","kind":"approval","prompt_id":"prm_7f3a91c2","execution_generation":3,"description":"remove a cache folder","seq":1}\n\n',
          'data: {"event":"approval.settled","run_id":"run_5be1c0de","timestamp":1800000001.0,"prompt_id":"prm_7f3a91c2","execution_generation":3,"seq":2}\n\n',
          'data: {"event":"clarify.request","run_id":"run_5be1c0de","kind":"clarify","prompt_id":"prm_c1a2","execution_generation":3,"question":"Which folder?","seq":3}\n\n',
          'data: {"event":"clarify.settled","run_id":"run_5be1c0de","prompt_id":"prm_c1a2","execution_generation":3,"seq":4}\n\n',
        ]),
      ).toList();

      check(events.whereType<HermesApprovalRequested>()).length.equals(1);
      final settled = events.whereType<HermesPromptSettled>().toList();
      check(settled.map((e) => e.promptId))
          .deepEquals(['prm_7f3a91c2', 'prm_c1a2']);
      check(settled.map((e) => e.kind)).deepEquals(['approval', 'clarify']);
    });

    test('a restart interruption is a terminal, explained error', () async {
      final events = await parseHermesRunStream(
        _sse([
          'data: {"event":"run.interrupted","run_id":"run_5be1c0de","error":"Gateway shutdown interrupted the run.","seq":9}\n\n',
        ]),
      ).toList();

      check(events).length.equals(2);
      check(events.first)
          .isA<HermesRunError>()
          .has((e) => e.message, 'message')
          .equals(kHermesRunInterruptedMessage);
      check(events.last).isA<HermesRunDone>();
    });

    test('a run saved during a restart is a non-terminal lifecycle', () async {
      final events = await parseHermesRunStream(
        _sse([
          'data: {"event":"run.queued","run_id":"run_5be1c0de","message":"Hermes is restarting.","seq":3}\n\n',
        ]),
      ).toList();

      check(events.single)
          .isA<HermesLifecycle>()
          .has((e) => e.status, 'status')
          .equals('queued');
    });

    test('a step-budget wrap-up keeps its answer with a note', () async {
      final events = await parseHermesRunStream(
        _sse([
          'data: {"event":"run.failed","run_id":"run_7","completed":false,"partial":true,"interrupted":false,"turn_exit_reason":"max_iterations_reached(40)","output":"Here is what I found so far.","seq":30}\n\n',
        ]),
      ).toList();

      check(events.whereType<HermesRunError>()).isEmpty();
      check(events.whereType<HermesFinalOutput>().single.text)
          .equals('Here is what I found so far.');
      check(events.whereType<HermesRunNotice>().single.message)
          .equals(kHermesBudgetExhaustedNotice);
      check(events.last).isA<HermesRunDone>();
    });

    test('a failed run keeps its output and still fails', () async {
      final events = await parseHermesRunStream(
        _sse([
          'data: {"event":"run.failed","run_id":"run_7","completed":false,"partial":false,"turn_exit_reason":"provider_error","output":"Partial notes.","error":"upstream timeout"}\n\n',
        ]),
      ).toList();

      check(events.whereType<HermesFinalOutput>().single.text)
          .equals('Partial notes.');
      check(events.whereType<HermesRunError>().single.message)
          .equals('upstream timeout');
      check(events.last).isA<HermesRunDone>();
    });

    test('reports each event seq for stream resume', () async {
      final seqs = <int>[];
      await parseHermesRunStream(
        _sse([
          ': open\n\n',
          'id: 0\ndata: {"event":"tool.started","tool":"terminal","seq":0}\n\n',
          'id: 1\ndata: {"event":"message.delta","delta":"Hi","seq":1}\n\n',
          'data: {"event":"replay.truncated","oldest_retained_seq":4}\n\n',
          'data: {"event":"message.delta","delta":"!","seq":"2"}\n\n',
        ]),
        onSequence: seqs.add,
      ).toList();

      check(seqs).deepEquals([0, 1]);
    });

    test('does not decode an answered gate as a new request', () async {
      // Issue #769: the runs API follows an approval with approval.responded
      // (only run_id, choice and resolved), which used to reopen the card.
      final events = await parseHermesRunStream(
        _sse([
          'data: {"event":"approval.request","run_id":"run_0123abcdef","description":"dangerous command"}\n\n',
          'data: {"event":"approval.responded","run_id":"run_0123abcdef","choice":"once","resolved":1}\n\n',
        ]),
      ).toList();

      check(events.whereType<HermesApprovalRequested>()).length.equals(1);
    });

    test('rejects an invalid run_id approval fallback', () async {
      final events = await parseHermesRunStream(
        _sse([
          'data: {"event":"approval.request","run_id":"run id with spaces","description":"dangerous command"}\n\n',
        ]),
      ).toList();

      check(events.whereType<HermesApprovalRequested>()).isEmpty();
    });

    test(
      'rejects non-string approval control fields without coercion',
      () async {
        Object nested = const <String, dynamic>{'leaf': 'value'};
        for (var depth = 0; depth < 128; depth++) {
          nested = <String, dynamic>{'nested': nested};
        }
        final events = await parseHermesRunStream(
          _sse([
            'event: approval.requested\n'
                'data: ${jsonEncode(<String, dynamic>{
                  'approval_id': nested,
                  'summary': <String, dynamic>{'not': 'display text'},
                })}\n\n',
          ]),
        ).toList();

        check(events.whereType<HermesApprovalRequested>()).isEmpty();
      },
    );

    test('falls back to a valid alternate approval identifier', () async {
      final events = await parseHermesRunStream(
        _sse([
          'event: approval.requested\n'
              'data: {"approval_id":null,"approvalId":"a1"}\n\n',
        ]),
      ).toList();

      check(events.whereType<HermesApprovalRequested>().single.approvalId)
          .equals('a1');
    });

    test('legacy approval identifiers take precedence over run_id', () async {
      final events = await parseHermesRunStream(
        _sse([
          'event: approval.requested\n'
              'data: {"approval_id":"legacy-a1","run_id":"run_0123abcdef"}\n\n',
        ]),
      ).toList();

      check(events.whereType<HermesApprovalRequested>().single.approvalId)
          .equals('legacy-a1');
    });

    test('decodes Responses created, text delta, and completed envelope', () async {
      final events = await parseHermesRunStream(
        _sse([
          'event: response.created\n'
              'data: {"type":"response.created","response":{"id":"resp_1","status":"in_progress","output":[]}}\n\n',
          'event: response.output_text.delta\n'
              'data: {"type":"response.output_text.delta","delta":"world"}\n\n',
          'event: response.completed\n'
              'data: {"type":"response.completed","response":{"id":"resp_1","status":"completed","output":[{"type":"message","role":"assistant","content":[{"type":"output_text","text":"world"}]}]}}\n\n',
        ]),
      ).toList();

      check(events[0])
          .isA<HermesResponseCreated>()
          .has((e) => e.responseId, 'responseId')
          .equals('resp_1');
      check(events[1])
          .isA<HermesLifecycle>()
          .has((e) => e.status, 'status')
          .equals('created');
      check(events[2])
          .isA<HermesTokenDelta>()
          .has((e) => e.content, 'content')
          .equals('world');
      check(events[3])
          .isA<HermesResponseCreated>()
          .has((e) => e.responseId, 'responseId')
          .equals('resp_1');
      check(events[4])
          .isA<HermesFinalOutput>()
          .has((e) => e.text, 'text')
          .equals('world');
      check(events[5]).isA<HermesRunDone>();
    });

    test('does not coerce a structured Responses id into a control id', () async {
      Object nestedId = const <String, dynamic>{'leaf': 'response-id'};
      for (var depth = 0; depth < 128; depth++) {
        nestedId = <String, dynamic>{'nested': nestedId};
      }
      final events = await parseHermesResponseStream(
        _sse([
          'event: response.created\n'
              'data: ${jsonEncode(<String, dynamic>{
                'type': 'response.created',
                'response': <String, dynamic>{'id': nestedId, 'status': 'in_progress'},
              })}\n\n',
        ]),
      ).toList();

      check(events.whereType<HermesResponseCreated>()).isEmpty();
      check(events.whereType<HermesLifecycle>().single.status)
          .equals('created');
    });

    test(
      'extracts structured terminal output without rendering tool calls',
      () async {
        final events = await parseHermesRunStream(
          _sse([
            'event: run.completed\n'
                'data: {"output":[{"type":"output_text","text":"Hello "},'
                '{"type":"function_call","name":"search"},'
                '{"type":"output_text","text":"world"}]}\n\n',
          ]),
        ).toList();

        check(events.whereType<HermesFinalOutput>().single.text)
            .equals('Hello world');
        check(events.last).isA<HermesRunDone>();
      },
    );

    for (final (type, data) in [
      ('run.completed', {'output': 'done', 'usage': _usage}),
      (
        'run.failed',
        {
          'output': 'A wrap-up',
          'turn_exit_reason': 'budget_exhausted',
          'usage': _usage,
        },
      ),
      for (final status in ['completed', 'incomplete']) ...[
        (
          'response.$status',
          {
            'type': 'response.$status',
            'response': {'status': status, 'output': <Object?>[], 'usage': _usage},
          },
        ),
        (
          'response.$status',
          {
            'type': 'response.$status',
            'sequence_number': 7,
            'response': {
              'id': 'resp_1',
              'object': 'response',
              'created_at': 1,
              'status': status,
              'model': 'hermes-agent',
              'output': <Object?>[],
              'usage': _usage,
            },
          },
        ),
      ],
    ]) {
      for (final (route, parse) in [
        ('/v1/runs', parseHermesRunStream),
        ('/v1/responses', parseHermesResponseStream),
      ]) {
        final sparse = (data['response'] as Map?)?['id'] == null;
        test('$route: $type${sparse ? '' : ', whole,'} tells what the turn '
            'took before it ends', () async {
          final events = await parse(
            _sse(['event: $type\ndata: ${jsonEncode(data)}\n\n']),
          ).toList();
          final took = events.whereType<HermesTurnUsage>().single;
          check((took.inputTokens, took.outputTokens)).equals((600, 70));
          check(took.recentCallsTokensPerSecond).isNull();
          check(events.last).isA<HermesRunDone>();
        });
      }
    }

    test('maps oversized terminal output shape to a typed run error', () async {
      Object? output = 'leaf';
      for (var depth = 0; depth <= 128; depth++) {
        output = <Object?>[output];
      }

      final events = await parseHermesRunStream(
        _sse([
          'event: run.completed\n'
              'data: ${jsonEncode(<String, Object?>{'output': output})}\n\n',
        ]),
      ).toList();

      check(events).length.equals(1);
      check(events.single)
          .isA<HermesRunError>()
          .has((event) => event.message, 'message')
          .contains('size or shape limit');
    });

    test('surfaces errors', () async {
      final events = await parseHermesRunStream(
        _sse(['data: {"error":{"message":"boom"}}\n\n']),
      ).toList();
      check(events).has((e) => e.length, 'length').equals(1);
      check(events[0])
          .isA<HermesRunError>()
          .has((e) => e.message, 'message')
          .equals('boom');
    });

    test('surfaces top-level type error messages', () async {
      final events = await parseHermesRunStream(
        _sse(['data: {"type":"error","code":"bad","message":"boom"}\n\n']),
      ).toList();

      check(events).has((e) => e.length, 'length').equals(1);
      check(events.single)
          .isA<HermesRunError>()
          .has((e) => e.message, 'message')
          .equals('boom');
    });

    test('does not coerce a nested type into protocol routing text', () async {
      final events = await parseHermesRunStream(
        _sse([
          'data: {"type":{"nested":"message.delta"},"delta":"secret"}\n\n',
        ]),
      ).toList();

      check(events).isEmpty();
    });

    test('does not coerce a nested status into lifecycle text', () async {
      final events = await parseHermesRunStream(
        _sse(['data: {"status":{"nested":"completed"}}\n\n']),
      ).toList();

      check(events).isEmpty();
    });

    test('does not render a nested error container as display text', () async {
      final events = await parseHermesRunStream(
        _sse(['data: {"error":{"message":{"nested":"boom"}}}\n\n']),
      ).toList();

      check(events).length.equals(1);
      check(events.single)
          .isA<HermesRunError>()
          .has((event) => event.message, 'message')
          .equals('Hermes run failed.');
    });

    test('does not render nested tool metadata as display text', () async {
      final events = await parseHermesRunStream(
        _sse([
          'event: tool.started\n'
              'data: {"tool":{"nested":"shell"},'
              '"status":{"nested":"completed"},'
              '"detail":["secret"]}\n\n',
        ]),
      ).toList();

      check(events).length.equals(1);
      check(events.single).isA<HermesToolProgress>()
        ..has((event) => event.toolName, 'toolName').equals('tool')
        ..has((event) => event.detail, 'detail').isNull()
        ..has((event) => event.done, 'done').isFalse();
    });

    test('drops a compact frame with more than 100k JSON nodes', () async {
      final values = List<String>.filled(100000, '0').join(',');
      final events = await parseHermesRunStream(
        _sse([
          'data: {"type":"message.delta","delta":"visible",'
              '"ignored":[$values]}\n\n',
        ]),
      ).toList();

      check(events).isEmpty();
    });
  });

  group('parseHermesResponseStream', () {
    test('maps sparse response terminal output shape to a typed run error', () async {
      Object? output = 'leaf';
      for (var depth = 0; depth <= 128; depth++) {
        output = <Object?>[output];
      }

      final events = await parseHermesResponseStream(
        _sse([
          'event: response.completed\n'
              'data: ${jsonEncode(<String, Object?>{
                'response': <String, Object?>{'id': 'resp_deep', 'status': 'completed', 'output': output},
              })}\n\n',
        ]),
      ).toList();

      check(events.whereType<HermesResponseCreated>().single.responseId)
          .equals('resp_deep');
      check(events.whereType<HermesRunError>().single.message)
          .contains('size or shape limit');
    });

    test('rejects an incomplete envelope whose output is too deep', () async {
      Object? output = 'leaf';
      for (var depth = 0; depth <= 128; depth++) {
        output = <Object?>[output];
      }

      final events = await parseHermesResponseStream(
        _sse([
          'event: response.incomplete\n'
              'data: ${jsonEncode(<String, Object?>{
                'response': <String, Object?>{
                  'id': 'resp_deep_incomplete',
                  'status': 'incomplete',
                  'output': output,
                },
              })}\n\n',
        ]),
      ).toList();

      check(events.whereType<HermesRunError>().single.message)
          .contains('size or shape limit');
      check(events.whereType<HermesRunNotice>()).isEmpty();
      check(events.whereType<HermesRunDone>()).isEmpty();
    });

    test(
      'delegates event-only terminal frames to the Hermes fallback',
      () async {
        final completed = await parseHermesResponseStream(
          _sse(['event: response.completed\ndata:\n\n']),
        ).toList();
        final failed = await parseHermesResponseStream(
          _sse(['event: response.failed\ndata:\n\n']),
        ).toList();

        check(completed).length.equals(1);
        check(completed.single).isA<HermesRunDone>();
        check(failed).length.equals(2);
        check(failed.first)
            .isA<HermesRunError>()
            .has((event) => event.message, 'message')
            .equals('Hermes run failed.');
        check(failed.last).isA<HermesRunDone>();
      },
    );

    test('keeps unrelated empty event frames ignorable', () async {
      final events = await parseHermesResponseStream(
        _sse(['event: tool.started\ndata:\n\n']),
      ).toList();

      check(events).isEmpty();
    });

    test('maps SDK Responses events and preserves frame-declared types', () async {
      final responseCreated = {
        'id': 'resp_sdk',
        'object': 'response',
        'created_at': 1,
        'status': 'in_progress',
        'model': 'hermes-agent',
        'output': <dynamic>[],
      };
      final responseCompleted = {
        ...responseCreated,
        'status': 'completed',
        'output': [
          {
            'type': 'reasoning',
            'id': 'reason_1',
            'summary': [
              {'type': 'summary_text', 'text': 'final thought'},
            ],
          },
          {
            'type': 'message',
            'id': 'msg_1',
            'role': 'assistant',
            'status': 'completed',
            'content': [
              {'type': 'output_text', 'text': 'hello'},
            ],
          },
        ],
      };
      final functionCall = {
        'type': 'function_call',
        'id': 'fc_1',
        'call_id': 'call_1',
        'name': 'terminal',
        'arguments': '{"command":"pwd"}',
        'status': 'in_progress',
      };
      final events = await parseHermesResponseStream(
        _sse([
          'event: response.created\n'
              'data: ${jsonEncode({'response': responseCreated})}\n\n',
          'event: response.output_text.delta\n'
              'data: {"output_index":0,"content_index":0,"delta":"hello"}\n\n',
          'data: {"type":"response.refusal.delta","output_index":0,"content_index":0,"delta":" declined"}\n\n',
          'data: {"type":"response.reasoning_text.delta","output_index":0,"content_index":0,"delta":"think"}\n\n',
          'data: {"type":"response.reasoning_summary_text.delta","output_index":0,"summary_index":0,"delta":"summary"}\n\n',
          'data: ${jsonEncode({'type': 'response.output_item.added', 'output_index': 0, 'item': functionCall})}\n\n',
          'data: ${jsonEncode({
            'type': 'response.output_item.done',
            'output_index': 0,
            'item': {...functionCall, 'status': 'completed'},
          })}\n\n',
          'data: ${jsonEncode({'type': 'response.completed', 'response': responseCompleted})}\n\n',
        ]),
      ).toList();

      check(
        events.whereType<HermesResponseCreated>().map(
          (event) => event.responseId,
        ),
      ).deepEquals(['resp_sdk', 'resp_sdk']);
      check(events.whereType<HermesTokenDelta>().map((event) => event.content))
          .deepEquals(['hello', ' declined']);
      check(
        events.whereType<HermesReasoningDelta>().map((event) => event.content),
      ).deepEquals(['think', 'summary', 'final thought']);
      final tools = events.whereType<HermesToolProgress>().toList();
      check(tools).length.equals(2);
      check(tools.first.done).isFalse();
      check(tools.last.done).isTrue();
      check(tools.first.toolName).equals('terminal');
      check(events.whereType<HermesFinalOutput>().single.text).equals('hello');
      check(events.last).isA<HermesRunDone>();
    });

    test('keeps sparse and custom Hermes frames behind the fallback', () async {
      final events = await parseHermesResponseStream(
        _sse([
          'data: not-json\n\n',
          'event: response.output_text.delta\n'
              'data: {"delta":"legacy"}\n\n',
          'data: {"type":"response.reasoning.delta","delta":"alias"}\n\n',
          'event: tool.started\n'
              'data: {"tool":"terminal"}\n\n',
          'event: approval.requested\n'
              'data: {"approval_id":"a1","summary":"Allow?"}\n\n',
          'data: {"type":"response.keepalive"}\n\n',
        ]),
      ).toList();

      check(events.whereType<HermesTokenDelta>().single.content)
          .equals('legacy');
      check(events.whereType<HermesReasoningDelta>().single.content)
          .equals('alias');
      check(events.whereType<HermesToolProgress>().single.toolName)
          .equals('terminal');
      check(events.whereType<HermesApprovalRequested>().single.approvalId)
          .equals('a1');
    });

    test('keeps typed incomplete responses as answers with a note', () async {
      final events = await parseHermesResponseStream(
        _sse([
          'data: ${jsonEncode({
            'type': 'response.incomplete',
            'response': {
              'id': 'resp_incomplete',
              'object': 'response',
              'created_at': 1,
              'status': 'incomplete',
              'output': <dynamic>[],
              'incomplete_details': {'reason': 'max_output_tokens'},
            },
          })}\n\n',
        ]),
      ).toList();

      check(events.first)
          .isA<HermesResponseCreated>()
          .has((event) => event.responseId, 'responseId')
          .equals('resp_incomplete');
      check(events.whereType<HermesRunError>()).isEmpty();
      check(events.whereType<HermesRunNotice>().single.message)
          .contains('max_output_tokens');
      check(events.last).isA<HermesRunDone>();
    });

    test('commentary items never join the final answer', () async {
      Map<String, dynamic> message(String id, String text, {String? phase}) => {
        'type': 'message',
        'id': id,
        'role': 'assistant',
        'status': 'completed',
        'phase': ?phase,
        'content': [
          {'type': 'output_text', 'text': text, 'annotations': <Object>[]},
        ],
      };
      final events = await parseHermesResponseStream(
        _sse([
          'data: ${jsonEncode({
            'type': 'response.completed',
            'response': {
              'id': 'resp_orchard',
              'object': 'response',
              'created_at': 1,
              'status': 'completed',
              'output': [
                {
                  'type': 'reasoning',
                  'id': 'rs_1',
                  'summary': [
                    {'type': 'summary_text', 'text': 'Count the rows.'},
                  ],
                },
                message('msg_c', 'Checking the orchard map…', phase: 'commentary'),
                message('msg_a', 'There are twelve apple rows.'),
              ],
            },
          })}\n\n',
        ]),
      ).toList();

      check(events.whereType<HermesFinalOutput>().single.text)
          .equals('There are twelve apple rows.');
      check(events.whereType<HermesReasoningDelta>().single)
        ..has((e) => e.content, 'content').equals('Count the rows.')
        ..has((e) => e.terminal, 'terminal').isTrue();
    });

    test('the fallback output reader skips commentary too', () {
      check(
        extractHermesOutputText([
          {
            'type': 'message',
            'phase': 'commentary',
            'content': [
              {'type': 'output_text', 'text': 'Looking around… '},
            ],
          },
          {
            'type': 'message',
            'content': [
              {'type': 'output_text', 'text': 'Found it.'},
            ],
          },
        ]),
      ).equals('Found it.');
    });

    test('rejects a sparse completed envelope with cancelled status', () async {
      final events = await parseHermesResponseStream(
        _sse([
          'event: response.completed\n'
              'data: {"response":{"id":"resp_cancelled","status":"cancelled"}}\n\n',
        ]),
      ).toList();

      check(events.first)
          .isA<HermesResponseCreated>()
          .has((event) => event.responseId, 'responseId')
          .equals('resp_cancelled');
      check(events.whereType<HermesRunError>().single.message)
          .contains('cancelled');
      check(events.last).isA<HermesRunDone>();
    });

    test('keeps sparse incomplete envelopes through the fallback', () async {
      final events = await parseHermesResponseStream(
        _sse([
          'event: response.incomplete\n'
              'data: {"response":{"id":"resp_sparse","status":"incomplete","incomplete_details":{"reason":"content_filter"}}}\n\n',
        ]),
      ).toList();

      check(events.first)
          .isA<HermesResponseCreated>()
          .has((event) => event.responseId, 'responseId')
          .equals('resp_sparse');
      check(events.whereType<HermesRunError>()).isEmpty();
      check(events.whereType<HermesRunNotice>().single.message)
          .contains('content_filter');
      check(events.last).isA<HermesRunDone>();
    });
  });
}
