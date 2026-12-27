@TestOn('vm')
library;

import 'dart:io';

import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_hermes_gateway.dart';

void main() {
  test('the first message shown has its time above it once an older page says '
      'that a day starts with it', () async {
    final temporary = Directory.systemTemp.createTempSync('hermes-time-lines');
    addTearDown(() => temporary.deleteSync(recursive: true));
    final runtime = await startTestCore(temporary);
    addTearDown(runtime.dispose);
    final gateway = await FakeHermesGateway.start();
    addTearDown(gateway.close);
    final day = DateTime(2026, 11, 7, 9).millisecondsSinceEpoch ~/ 1000;
    int at(int i) => day + i + (i > 90 ? 86400 : 0);
    final rows = [
      for (var i = 1; i <= 140; i++)
        {
          'id': i,
          'role': i.isOdd ? 'user' : 'assistant',
          'content': 'Message $i',
          'timestamp': at(i),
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
    Map<String, int> lines(List<ChatMessageDto> messages) => {
      for (final m in messages) m.content: ?m.timeLineMs,
    };

    final tail = (await chats.get(chat))!;
    expect(tail.hasOlder, isTrue);
    expect(tail.messages.first.content, 'Message 91');
    expect(lines(tail.messages), isEmpty);

    final older = await chats.loadOlder(chat);
    expect(older.hasOlder, isTrue);
    expect(lines(older.messages), {'Message 91': at(91) * 1000});

    final last = await chats.loadOlder(chat);
    expect(last.hasOlder, isFalse);
    expect(last.messages.first.content, 'Message 1');
    expect(last.messages.first.timeLineMs, at(1) * 1000);
  });
}
