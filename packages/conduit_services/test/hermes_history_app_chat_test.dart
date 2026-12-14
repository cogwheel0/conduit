@TestOn('vm')
library;

import 'dart:io';

import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show chatMessagesProvider;
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart'
    show markNativeHermesConversation;
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show activeConversationProvider;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_hermes_gateway.dart';

const _chat = 'local:hermes_stored-1';

/// Branch from Here and Undo Last Turn on the Hermes chat the phone app
/// has open, as its native page asks for them: served over the app's own
/// chat (the root), which they change or leave as Flutter's page does.
void main() {
  late Directory temporary;
  late CoreRuntime runtime;
  late FakeHermesGateway gateway;
  late HermesService hermes;
  late TurnsService turns;
  var rows = <Map<String, Object?>>[];

  setUp(() async {
    temporary = Directory.systemTemp.createTempSync('hermes-history-app');
    addTearDown(() => temporary.deleteSync(recursive: true));
    runtime = await startTestCore(temporary);
    addTearDown(runtime.dispose);
    gateway = await FakeHermesGateway.start();
    addTearDown(gateway.close);
    rows = [
      {'id': 11, 'role': 'user', 'content': 'When does the first ferry go?'},
      {'id': 12, 'role': 'assistant', 'content': 'At 7:40.'},
      {'id': 13, 'role': 'user', 'content': 'And the last one?'},
      {'id': 14, 'role': 'assistant', 'content': 'At 21:15.'},
    ];
    gateway.rest['GET /api/sessions/stored-1/messages'] = (uri, _) => (
      200,
      {'messages': uri.queryParameters['offset'] == '0' ? rows : <Object?>[]},
    );
    final events = EventBus();
    hermes = HermesService(runtime.container, events: events);
    // The phone host's wiring (`ProtocolServices` over the app's container).
    turns = TurnsService(
      runtime.container,
      events,
      hermes: hermes,
      followsAppChat: true,
    );
    addTearDown(turns.dispose);
    await hermes.saveSettings(
      HermesSettingsEdit(
        baseUrl: gateway.baseUrl,
        mode: 'desktop',
        legacyToken: 'token',
      ),
    );
    final now = DateTime.utc(2026, 12, 14);
    runtime.container
        .read(activeConversationProvider.notifier)
        .set(
          markNativeHermesConversation(
            Conversation(
              id: _chat,
              title: 'Ferry plan',
              createdAt: now,
              updatedAt: now,
              metadata: const <String, dynamic>{
                'backend': 'hermes',
                'hermesSessionId': 'stored-1',
              },
            ),
          ),
        );
    runtime.container
        .read(chatMessagesProvider.notifier)
        .setMessages(await hermes.transcript('stored-1', reload: true));
  });

  test('Undo Last Turn takes the turn off the app\'s own chat', () async {
    gateway.answers['session.undo'] = (_) {
      rows = rows.take(2).toList();
      return {'removed': 2};
    };

    final undone = await turns.undoHermes(const ChatRef(id: _chat));

    expect(undone.ok, isTrue);
    expect(gateway.paramsOf('session.undo'), hasLength(1));
    final app = runtime.container;
    expect(app.read(activeConversationProvider)?.id, _chat);
    expect(app.read(chatMessagesProvider).map((m) => m.content), [
      'When does the first ferry go?',
      'At 7:40.',
    ]);
  });

  test('Branch from Here answers with the new session and leaves the app\'s '
      'chat open for the page to hand on', () async {
    gateway.answers['session.branch'] = (_) => {
      'session_id': 'rt-stored-5',
      'stored_session_id': 'stored-5',
    };
    final reply = runtime.container.read(chatMessagesProvider)[1];

    final branch = await turns.branchHermes(
      HermesBranch(chatId: _chat, messageId: reply.id),
    );

    expect(branch.id, 'stored-5');
    expect(branch.chatId, 'local:hermes_stored-5');
    expect(gateway.paramsOf('session.branch'), hasLength(1));
    final app = runtime.container;
    expect(app.read(activeConversationProvider)?.id, _chat);
    expect(app.read(chatMessagesProvider), hasLength(4));
  });
}
