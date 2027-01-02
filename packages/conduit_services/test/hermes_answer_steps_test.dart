@TestOn('vm')
library;

import 'dart:io';

import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_hermes_gateway.dart';

void main() {
  test('an answer that Hermes stores in steps has its tools in one line, and its thoughts '
      'before the next words, across pages too', () async {
    final temporary = Directory.systemTemp.createTempSync(
      'hermes-answer-steps',
    );
    addTearDown(() => temporary.deleteSync(recursive: true));
    final runtime = await startTestCore(temporary);
    addTearDown(runtime.dispose);
    final gateway = await FakeHermesGateway.start();
    addTearDown(gateway.close);
    const steps = 200;
    final rows = [
      {
        'id': 1,
        'timestamp': 1767000001,
        'role': 'user',
        'content': 'When is high water?',
      },
      for (var n = 0; n < steps; n++) ...[
        {
          'id': 2 * n + 2,
          'timestamp': 1767000002 + 2 * n,
          'role': 'assistant',
          // Words at the start and in the middle alone.
          'content': n % 100 == 0 ? 'I look, $n.' : '',
          'reasoning': 'Thought $n.',
          'tool_calls': [
            {
              'id': 'call_$n',
              'function': {'name': 'tide_table_$n', 'arguments': '{}'},
            },
          ],
        },
        {
          'id': 2 * n + 3,
          'timestamp': 1767000003 + 2 * n,
          'role': 'tool',
          'tool_call_id': 'call_$n',
          'tool_name': 'tide_table_$n',
          'content': '{"output": "six"}',
          if (n == 5 || n == 190)
            'inline_diff':
                '--- a/tides$n.txt\n+++ b/tides$n.txt\n@@ -1 +1 @@\n-five\n+six',
        },
      ],
      {
        'id': 2 * steps + 2,
        'timestamp': 1767000002 + 2 * steps,
        'role': 'assistant',
        'content': 'At six.',
      },
    ];
    gateway.rest['GET /api/sessions'] = (_, _) => (
      200,
      {
        'sessions': [
          {'id': 'sess-1'},
        ],
      },
    );
    gateway.rest['GET /api/sessions/sess-1/messages'] = (uri, _) {
      final asked = uri.queryParameters;
      final limit = int.parse(asked['limit'] ?? '50');
      final offset = int.parse(asked['offset'] ?? '0');
      final latest = asked['order'] == 'latest';
      final end = (latest ? rows.length - offset : offset + limit).clamp(
        0,
        rows.length,
      );
      final start = (latest ? end - limit : offset).clamp(0, end);
      final slice = rows.sublist(start, end);
      return (
        200,
        {
          'session_id': 'sess-1',
          'messages': slice,
          'pagination': {
            'limit': limit,
            'offset': offset,
            'order': latest ? 'latest' : 'oldest',
            'returned': slice.length,
          },
        },
      );
    };
    final events = EventBus();
    final hermes = HermesService(runtime.container, events: events);
    await hermes.saveSettings(
      HermesSettingsEdit(
        baseUrl: gateway.baseUrl,
        mode: 'desktop',
        desktopAuthKind: 'legacyToken',
        legacyToken: 'token',
      ),
    );
    final chats = ChatsService(
      runtime.container,
      events: events,
      hermes: hermes,
    );
    addTearDown(chats.dispose);
    const chat = 'local:hermes_sess-1';
    // What a window holds, as it takes the messages of each answer.
    final held = <String, ChatMessageDto>{};
    List<(int, List<MessageBlockKind>)> shown() {
      final rows = held.values.toList()
        ..sort((a, b) => a.timestampMs.compareTo(b.timestampMs));
      return [
        for (final row in rows)
          if (row.role == 'assistant' && row.blocks.isNotEmpty)
            (
              row.blocks
                  .where((block) => block.kind == MessageBlockKind.status)
                  .fold(0, (sum, block) => sum + block.statuses!.length),
              [for (final block in row.blocks) block.kind],
            ),
      ];
    }

    const status = MessageBlockKind.status;
    const thought = MessageBlockKind.reasoning;
    const text = MessageBlockKind.text;
    final tail = (await chats.get(chat))!;
    expect(tail.hasOlder, isTrue);
    held.addAll({for (final m in tail.messages) m.id: m});
    final first = shown();
    expect(first.first.$1, greaterThan(10), reason: 'the tools of the page');
    expect(first.skip(1).every((row) => row.$1 == 0), isTrue);

    List<String> files() => [
      for (final row in held.values)
        for (final block in row.blocks)
          for (final file in block.changedFiles ?? const <ChangedFileDto>[])
            file.path,
    ];

    var (tools, pages) = (first.first.$1, 0);
    while (hermes.hasOlder('sess-1')) {
      held.addAll({
        for (final m in (await chats.loadOlder(chat)).messages) m.id: m,
      });
      // The last read brings the whole answer anew: what the pages before it make of
      // the parts that are there shows only here.
      if (!hermes.hasOlder('sess-1')) break;
      pages++;
      final now = shown();
      final why = 'after page $pages: $now';
      expect(now.first.$1, greaterThan(tools), reason: why);
      tools = now.first.$1;
      expect(now.skip(1).every((row) => row.$1 == 0), isTrue, reason: why);
      expect(
        now.expand((row) => row.$2).where((kind) => kind == status),
        hasLength(1),
        reason: why,
      );
      expect(now.last.$2.last, MessageBlockKind.changedFiles, reason: why);
      expect(files(), ['tides190.txt'], reason: why);
    }
    expect(pages, greaterThan(0));
    final whole = [
      (steps, [status, thought, text]),
      (0, [thought, text]),
      (0, [thought, text, MessageBlockKind.changedFiles]),
    ];
    String said(List<(int, List<MessageBlockKind>)> rows) => '$rows';
    expect(said(shown()), said(whole));
    expect(files(), ['tides5.txt', 'tides190.txt']);

    held
      ..clear()
      ..addAll({for (final m in (await chats.get(chat))!.messages) m.id: m});
    expect(said(shown()), said(whole));
    expect(files(), ['tides5.txt', 'tides190.txt']);
  });
}
