@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show chatMessagesProvider;
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_run_transport.dart'
    show kHermesApprovalMeta, kHermesTransport;
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart'
    show kHermesSessionConversationIdPrefix, markNativeHermesConversation;
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show activeConversationProvider;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_hermes_gateway.dart';
import 'support/window.dart';

/// A Hermes approval the Desktop Gateway restored in the chat the phone app
/// has open, as its native page reads it (`open_chat_approvals_test.dart`
/// has the rest): an answer Hermes's connection refuses leaves it to be
/// answered again.
void main() {
  test('an answer refused while Hermes\'s connection changes is asked '
      'again, and the next answer reaches the gateway', () async {
    final temporary = Directory.systemTemp.createTempSync('approvals-gateway');
    addTearDown(() => temporary.deleteSync(recursive: true));
    final gateway = await FakeHermesGateway.start();
    addTearDown(gateway.close);
    final service = HermesDesktopApiService(
      config: HermesConfig(
        enabled: true,
        baseUrl: gateway.baseUrl,
        mode: HermesBackendMode.desktopGateway,
        desktopAuthKind: HermesDesktopAuthKind.legacyToken,
        desktopCredentials: HermesDesktopCredentials(legacyToken: 'token'),
      ),
    );
    addTearDown(service.close);
    final runtime = await startTestCore(
      temporary,
      overrides: [
        hermesApiServiceProvider.overrideWith((ref) => service),
        hermesConfigProvider.overrideWith(_ChangingConfig.new),
      ],
    );
    addTearDown(runtime.dispose);
    final events = EventBus();
    final heard = <EventEnvelope>[];
    final waiting = <(bool Function(EventEnvelope), Completer<void>)>[];
    events.attach('window', (envelope) {
      heard.add(envelope);
      waiting.removeWhere((waiter) {
        if (!waiter.$1(envelope)) return false;
        waiter.$2.complete();
        return true;
      });
    });
    Future<void> hears(bool Function(EventEnvelope) test) {
      if (heard.any(test)) return Future<void>.value();
      final done = Completer<void>();
      waiting.add((test, done));
      return done.future;
    }

    UiRequest request(int index) => UiRequest.fromJson(
      heard
          .where((e) => e.event == ConduitEvents.uiRequest)
          .elementAt(index)
          .payload,
    );
    bool requests(EventEnvelope e, int count) =>
        e.event == ConduitEvents.uiRequest &&
        heard.where((e) => e.event == ConduitEvents.uiRequest).length >= count;

    // The phone host's wiring.
    final ui = UiRequestsService(events);
    final turns = TurnsService(
      runtime.container,
      events,
      uiRequests: ui,
      followsAppChat: true,
    );
    addTearDown(turns.dispose);
    final now = DateTime.utc(2026, 12, 15);
    final chat = markNativeHermesConversation(
      Conversation(
        id: '${kHermesSessionConversationIdPrefix}stored-1',
        title: 'Garden shed',
        createdAt: now,
        updatedAt: now,
        metadata: const <String, dynamic>{
          'backend': 'hermes',
          'hermesSessionId': 'stored-1',
        },
      ),
    );
    runtime.container.read(activeConversationProvider.notifier).set(chat);
    // The gateway restored, on reopening the chat, the approval its agent
    // still waits on.
    runtime.container.read(chatMessagesProvider.notifier).setMessages(
      <ChatMessage>[
        ChatMessage(
          id: 'answer-1',
          role: 'assistant',
          content: 'I will tidy the shed.',
          timestamp: now,
          metadata: const <String, dynamic>{
            'transport': kHermesTransport,
            'restoredDesktopDecision': true,
            kHermesApprovalMeta: <String, dynamic>{
              'approvalId': 'approval-1',
              'runId': 'run-1',
              'state': 'pending',
              'storedSessionId': 'stored-1',
              'summary': 'rm -r shed/old',
              'choices': <String>['once', 'deny'],
            },
          },
        ),
      ],
    );
    subscribeWindow(events, turns, 'window', <String>[chat.id]);
    await hears((e) => requests(e, 1));
    final first = request(0);
    check(first.detail['chatId']).equals(chat.id);

    // A connection change is under way when the window answers: the core
    // refuses the answer, and sends nothing.
    final config = runtime.container.read(
      hermesConfigProvider.notifier,
    ) as _ChangingConfig;
    config.changing = true;
    check(ui.respond(UiResponse(requestId: first.requestId, choice: 'once')))
        .isTrue();

    await hears((e) => requests(e, 2));
    final again = request(1);
    check(again.requestId).not((it) => it.equals(first.requestId));
    check(again.detail['chatId']).equals(chat.id);
    check(ui.pending.map((r) => r.requestId))
        .deepEquals(<String>[again.requestId]);
    check(gateway.calls.map((c) => c.$1))
        .not((it) => it.contains('request.answer'));

    // Once it has settled, the person's next answer goes through.
    config.changing = false;
    ui.respond(UiResponse(requestId: again.requestId, choice: 'once'));
    await hears(
      (e) =>
          e.event == ConduitEvents.uiSettled &&
          e.payload['requestId'] == again.requestId,
    );
    final answered = Completer<void>();
    final watch = runtime.container.listen<List<ChatMessage>>(
      chatMessagesProvider,
      (_, next) {
        final state =
            (next.single.metadata![kHermesApprovalMeta] as Map)['state'];
        if (state == 'approved' && !answered.isCompleted) answered.complete();
      },
    );
    addTearDown(watch.close);
    await answered.future;
    final answer = gateway.calls.singleWhere((c) => c.$1 == 'request.answer');
    check(answer.$2['id']).equals('approval-1');
    check((answer.$2['result'] as Map)['choice']).equals('once');
  });
}

/// A Desktop Gateway connection whose settings are being changed while
/// [changing] says so: no session action is admitted meanwhile.
final class _ChangingConfig extends HermesConfigController {
  bool changing = false;

  @override
  HermesConfig build() => const HermesConfig(
    enabled: true,
    baseUrl: 'https://hermes.example',
    mode: HermesBackendMode.desktopGateway,
  );

  @override
  int? captureSessionActionAdmission() =>
      changing ? null : super.captureSessionActionAdmission();
}
