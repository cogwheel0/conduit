@TestOn('vm')
library;

import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_hermes_gateway.dart';

void main() {
  test(
    'a localhost that Hermes wanted to show opens while Hermes runs here, also '
    'with another connection in use',
    () async {
      final temporary = Directory.systemTemp.createTempSync('hermes-here');
      addTearDown(() => temporary.deleteSync(recursive: true));
      final runtime = await startTestCore(temporary);
      addTearDown(runtime.dispose);
      final gateway = await FakeHermesGateway.start();
      addTearDown(gateway.close);
      const target = 'http://localhost:3000/tides';
      final rows = [
        {
          'id': 1,
          'role': 'user',
          'content': 'Show me.',
          'timestamp': 1767000001,
        },
        {
          'id': 2,
          'role': 'assistant',
          'content': '',
          'timestamp': 1767000002,
          'tool_calls': [
            {
              'id': 'call-1',
              'function': {
                'name': 'desktop_preview',
                'arguments': jsonEncode({'action': 'open', 'url': target}),
              },
            },
          ],
        },
        {
          'id': 3,
          'role': 'tool',
          'tool_call_id': 'call-1',
          'content': jsonEncode({'success': true, 'url': target}),
          'timestamp': 1767000003,
        },
        {
          'id': 4,
          'role': 'assistant',
          'content': 'The tides are on the board.',
          'timestamp': 1767000004,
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
      gateway.rest['GET /api/sessions/sess-1/messages'] = (_, _) => (
        200,
        {
          'session_id': 'sess-1',
          'messages': rows,
          'pagination': {
            'limit': 50,
            'offset': 0,
            'order': 'latest',
            'returned': rows.length,
          },
        },
      );
      final hermes = HermesService(runtime.container);
      final chats = ChatsService(runtime.container, hermes: hermes);
      addTearDown(chats.dispose);
      final admin = HermesAdminService(runtime.container, hermes: hermes);
      addTearDown(admin.dispose);
      Future<String> save(String name, String address) async =>
          (await admin.saveConnection(
            HermesConnectionEdit(
              name: name,
              baseUrl: address,
              mode: 'desktop',
              legacyToken: 'token',
            ),
          )).savedId!;
      // It stands under the answer's words, which Hermes stores as a message
      // after the one that called the tool.
      Future<List<HermesShownDto>> shown() async {
        final messages = (await chats.get('local:hermes_sess-1'))!.messages;
        check([
          for (final message in messages)
            [for (final block in message.blocks) block.kind.name].join(' '),
        ]).deepEquals(['', 'status', 'text hermesShown']);
        return messages.last.blocks.last.hermesShown!;
      }

      const opens = [
        HermesShownDto(target: target, place: HermesShownPlaceDto.web),
      ];
      final here = await save('Harbour', gateway.baseUrl);
      final quay = await save('Quay', 'https://quay.example.com');
      await admin.activate(here);
      await pumpEventQueue();
      check(await shown()).deepEquals(opens);

      await admin.activate(quay);
      await pumpEventQueue();
      check(await hermes.elsewhere('sess-1')).isNotNull();
      check(await shown()).deepEquals(opens);
    },
  );

  test(
    'the windows read their chats again once Hermes runs elsewhere',
    () async {
      final temporary = Directory.systemTemp.createTempSync('hermes-here');
      addTearDown(() => temporary.deleteSync(recursive: true));
      final runtime = await startTestCore(temporary);
      addTearDown(runtime.dispose);
      final events = EventBus();
      var told = 0;
      events
        ..attach('window', (it) {
          if (it.event == ConduitEvents.chatsChanged) told++;
        })
        ..subscribe('window', const EventSubscription());
      final hermes = HermesService(runtime.container, events: events);
      addTearDown(hermes.dispose);
      await _save(hermes, 'http://127.0.0.1:1');
      told = 0;
      await _save(hermes, 'https://harbour.example.com');
      check(told).equals(1);
      await _save(hermes, 'https://quay.example.com');
      check(told).equals(1);
    },
  );
}

/// Saved, and told to all who listen.
Future<void> _save(HermesService hermes, String address) async {
  await hermes.saveSettings(
    HermesSettingsEdit(
      baseUrl: address,
      mode: 'desktop',
      desktopAuthKind: 'legacyToken',
      legacyToken: 'token',
    ),
  );
  await pumpEventQueue();
}
