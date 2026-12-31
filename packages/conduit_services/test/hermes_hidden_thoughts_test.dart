@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:conduit_core/features/hermes/models/hermes_gateway_settings.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/providers/hermes_thoughts_shown.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_hermes_gateway.dart';

void main() {
  test('a chat shows its thoughts as Hermes is set to, on every page, without '
      'being read again', () async {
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
    var shown = true;
    var putAnswers = 200;
    gateway.answers['config.get'] = (_) => {'display': shown ? 'show' : 'hide'};
    gateway.rest['GET /api/config'] = (_, _) => (
      200,
      {
        'display': {'show_reasoning': shown},
      },
    );
    gateway.rest['PUT /api/config'] = (_, body) {
      final config = (body as Map)['config'] as Map;
      shown = (config['display'] as Map)['show_reasoning'] as bool;
      return (putAnswers, const <String, Object?>{});
    };
    final events = EventBus();
    var told = 0;
    events
      ..attach('window', (it) {
        if (it.event == ConduitEvents.chatsChanged) told++;
      })
      ..subscribe('window', const EventSubscription());
    final hermes = HermesService(runtime.container, events: events);
    final chats = ChatsService(
      runtime.container,
      events: events,
      hermes: hermes,
    );
    addTearDown(chats.dispose);
    await hermes.saveSettings(
      HermesSettingsEdit(
        baseUrl: gateway.baseUrl,
        mode: 'desktop',
        desktopAuthKind: 'legacyToken',
        legacyToken: 'token',
      ),
    );
    const chat = 'local:hermes_sess-1';
    (int, int) of(List<ChatMessageDto> messages) => (
      messages.length,
      messages
          .where((m) => m.blocks.any((b) => b.kind == MessageBlockKind.reasoning))
          .length,
    );
    Future<void> shows(bool value) async {
      final before = told;
      final changed = Completer<void>();
      final watch = runtime.container.listen(
        hermesThinkingChangesProvider,
        (_, _) => changed.complete(),
      );
      final service =
          runtime.container.read(hermesApiServiceProvider)!
              as HermesDesktopApiService;
      final change = await service.changeGatewaySetting(
        'display.show_reasoning',
        HermesGatewaySettingValue.flag(value),
        seen: HermesGatewaySettingValue.flag(!value),
      );
      expect(change.outcome, HermesGatewaySettingOutcome.made);
      await changed.future;
      watch.close();
      expect(told, greaterThan(before), reason: 'the windows read again');
    }

    final (newest, thoughts) = of((await chats.get(chat))!.messages);
    expect(newest, lessThan(80), reason: 'the newest page');
    expect(thoughts, newest ~/ 2);

    // Hermes makes the change, and its answer is lost.
    putAnswers = 502;
    await shows(false);
    expect(of((await chats.get(chat))!.messages), (newest, 0));
    while (hermes.hasOlder('sess-1')) {
      expect(of((await chats.loadOlder(chat)).messages).$2, 0);
    }
    expect(of((await chats.get(chat))!.messages), (80, 0));

    putAnswers = 200;
    await shows(true);
    expect(of((await chats.get(chat))!.messages), (80, 40));
  });
}
