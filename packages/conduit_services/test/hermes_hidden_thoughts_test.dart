@TestOn('vm')
library;

import 'dart:io';

import 'package:conduit_core/features/hermes/services/hermes_answer_text.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_protocol/conduit_protocol.dart' show HermesSettingsEdit;
import 'package:conduit_services/conduit_services.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_hermes_gateway.dart';

void main() {
  test('a chat read again goes by what Hermes shows of its thinking, on the '
      'earlier pages too', () async {
    final temporary = Directory.systemTemp.createTempSync('hermes-thoughts');
    addTearDown(() => temporary.deleteSync(recursive: true));
    final runtime = await startTestCore(temporary);
    addTearDown(runtime.dispose);
    final gateway = await FakeHermesGateway.start();
    addTearDown(gateway.close);
    final rows = [
      for (var i = 1; i <= 80; i++)
        {
          'id': i,
          'role': i.isOdd ? 'user' : 'assistant',
          'content': 'Message $i',
          'timestamp': 1767000000 + i,
          if (i.isEven) 'reasoning': 'Thought $i',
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
      final slice = rows.sublist(
        (latest ? end - limit : offset).clamp(0, end),
        end,
      );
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
    final hermes = HermesService(runtime.container, events: EventBus());
    int thoughts(List<ChatMessage> messages) => messages
        .where((m) => hermesThoughtsOf(m.metadata).isNotEmpty)
        .length;
    // The setting is read as a connection opens, beside the chat: that is read
    // until its answer counts, and refused on the socket that is gone.
    Future<int> readAgain(String display, {required int until}) async {
      int asked() => gateway.calls.where((it) => it.$1 == 'config.get').length;
      gateway.answers['config.get'] = (_) => {'display': display};
      final before = asked();
      await gateway.dropSockets();
      var messages = <ChatMessage>[];
      for (var read = 0; read < 100; read++) {
        await pumpEventQueue();
        messages = await hermes
            .transcript('sess-1', reload: true)
            .onError((_, _) => messages);
        if (asked() > before && thoughts(messages) == until) break;
      }
      expect(messages, hasLength(80), reason: 'both pages');
      return thoughts(messages);
    }

    gateway.answers['config.get'] = (_) => {'display': 'show'};
    await hermes.saveSettings(
      HermesSettingsEdit(
        baseUrl: gateway.baseUrl,
        mode: 'desktop',
        desktopAuthKind: 'legacyToken',
        legacyToken: 'token',
      ),
    );
    final newest = await hermes.transcript('sess-1');
    expect(newest.length, lessThan(80), reason: 'the newest page');
    while (hermes.hasOlder('sess-1')) {
      await hermes.loadOlder('sess-1');
    }

    expect(await readAgain('show', until: 40), 40);
    expect(await readAgain('hide', until: 0), 0);
    expect(await readAgain('show', until: 40), 40);
  });
}
