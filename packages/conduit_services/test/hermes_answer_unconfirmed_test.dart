@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show chatMessagesProvider;
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_run_transport.dart';
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:riverpod/riverpod.dart' show ProviderContainer;
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_hermes_gateway.dart';
import 'support/window.dart';

/// The connection goes as the answer to a Hermes question is on its way.
void main() {
  test("an approval in the app's chat says that sending its answer again failed, "
      'with Hermes gone', () async {
    final temporary = Directory.systemTemp.createTempSync('unconfirmed');
    addTearDown(() => temporary.deleteSync(recursive: true));
    final gateway = await FakeHermesGateway.start();
    addTearDown(gateway.close);
    final container = await _core(temporary, gateway);
    final now = DateTime.utc(2026, 11, 11);
    final chat = _chat(now);
    container.read(activeConversationProvider.notifier).set(chat);
    final events = EventBus();
    final asked = StreamController<UiRequest>();
    addTearDown(asked.close);
    events.attach('window', (e) {
      if (e.event == ConduitEvents.uiRequest) {
        asked.add(UiRequest.fromJson(e.payload));
      }
    });
    final ui = UiRequestsService(events);
    final turns = TurnsService(
      container,
      events,
      uiRequests: ui,
      followsAppChat: true,
    );
    addTearDown(turns.dispose);
    container.read(chatMessagesProvider.notifier).setMessages([
      ChatMessage(
        id: 'answer-1',
        role: 'assistant',
        content: 'I will tidy the shed.',
        timestamp: now,
        metadata: const {
          'transport': kHermesTransport,
          'restoredDesktopDecision': true,
          kHermesApprovalMeta: {
            'approvalId': 'approval-1',
            'runId': 'run-1',
            'state': 'pending',
            'storedSessionId': 'stored-1',
            'summary': 'Clear the shed',
            'choices': ['once', 'deny'],
          },
        },
      ),
    ]);
    final cards = StreamIterator(asked.stream);
    addTearDown(cards.cancel);
    subscribeWindow(events, turns, 'window', [chat.id]);
    Future<Map<String, dynamic>> next() async {
      await cards.moveNext();
      return cards.current.detail;
    }

    gateway.answers['request.answer'] = (_) {
      gateway.away = true;
      unawaited(gateway.dropSockets());
      return Completer<Object?>().future;
    };
    await next();
    ui.respond(
      UiResponse(requestId: cards.current.requestId, choice: 'once'),
    );
    final unsure = allOf(
      containsPair(UiRequestDetail.unconfirmed, UiRequestDetail.again),
      containsPair(UiRequestDetail.given, 'once'),
    );
    expect(
      await next(),
      allOf(unsure, isNot(contains(UiRequestDetail.failed))),
    );
    for (var tries = 0; tries < 2; tries++) {
      ui.respond(
        UiResponse(
          requestId: cards.current.requestId,
          choice: UiRequestDetail.again,
        ),
      );
      expect(
        await next(),
        allOf(unsure, containsPair(UiRequestDetail.failed, true)),
      );
    }
    expect(gateway.paramsOf('request.answer'), hasLength(1));
  });

  for (final (kind, value, given) in [
    ('sudo', 'demo-pass-41', null),
    ('secret', 'demo-key-7', null),
    ('clarification', 'White', 'White'),
  ]) {
    test('the $kind card says that nothing is known of its answer'
        '${given == null ? ', never what was typed' : ''}, and sends the same '
        'one again', () async {
      final temporary = Directory.systemTemp.createTempSync('unconfirmed');
      addTearDown(() => temporary.deleteSync(recursive: true));
      final gateway = await FakeHermesGateway.start();
      addTearDown(gateway.close);
      final container = await _core(temporary, gateway);
      final now = DateTime.utc(2026, 11, 11);
      final chat = _chat(now);
      container.read(activeConversationProvider.notifier).set(chat);
      final events = EventBus();
      final told = <String>[];
      final asked = <UiRequest>[];
      events.attach('window', (e) {
        told.add(jsonEncode(e.payload));
        if (e.event == ConduitEvents.uiRequest) {
          asked.add(UiRequest.fromJson(e.payload));
        }
      });
      final cards = HermesCardsService(
        container,
        events,
        hold: (_) async => container,
        release: (_) {},
        uiRequests: UiRequestsService(events),
      );
      addTearDown(cards.dispose);
      final message = ChatMessage(
        id: 'answer-1',
        role: 'assistant',
        content: '',
        timestamp: now,
        metadata: {
          'transport': kHermesTransport,
          'hermesSessionId': 'stored-1',
          kHermesDecisionMeta: {
            'state': 'pending',
            'kind': kind,
            'requestId': 'srq-1',
            'runtimeId': 'rt-stored-1',
            'storedSessionId': 'stored-1',
            'prompt': 'Which paint?',
            'expiresAt': DateTime.now()
                .toUtc()
                .add(const Duration(minutes: 5))
                .toIso8601String(),
          },
        },
      );
      container.read(chatMessagesProvider.notifier).setMessages([message]);
      cards.project(chat.id, container, chat.id, message);
      await pumpEventQueue();

      final sent = <Object?>[];
      var refuses = false;
      gateway.answers['request.answer'] = (params) {
        sent.add(jsonEncode(params['result']));
        if (refuses) return const FakeRpcRefusal(-32000, 'synthetic refusal');
        if (sent.length > 1) return {'status': 'ok'};
        unawaited(gateway.dropSockets());
        return Completer<Object?>().future;
      };
      final first = await cards.answer(
        HermesDecisionAnswer(
          requestId: asked.single.requestId,
          answers: [
            if (asked.single.detail['questions'] case [final Map question])
              HermesClarifyAnswer(
                questionId: question['id'] as String,
                answer: value,
              ),
          ],
          value: given == null ? value : null,
        ),
      );
      expect(first.status, HermesDecisionStatus.failed);
      expect(asked.last.requestId, asked.first.requestId);
      expect(asked.last.detail, containsPair(
        UiRequestDetail.unconfirmed,
        UiRequestDetail.again,
      ));
      expect(asked.last.detail[UiRequestDetail.given], given);
      if (given == null) {
        expect(told.join(), isNot(contains(value)));
      }

      // Another one is not sent, and sent again it is refused: that says nothing
      // of the first.
      final other = await cards.answer(
        HermesDecisionAnswer(requestId: asked.last.requestId, value: 'other'),
      );
      expect(other.status, HermesDecisionStatus.failed);
      expect(sent, hasLength(1));
      // With Hermes gone, it doesn't even go out.
      for (final gone in [true, false]) {
        refuses = !gone;
        gateway.away = gone;
        if (gone) await gateway.dropSockets();
        await cards.answer(
          HermesDecisionAnswer(requestId: asked.last.requestId),
        );
        expect(asked.last.detail, allOf(
          containsPair(UiRequestDetail.unconfirmed, UiRequestDetail.again),
          containsPair(UiRequestDetail.failed, true),
        ), reason: 'gone: $gone');
        expect(sent, hasLength(gone ? 1 : 2));
      }
      refuses = false;

      final second = await cards.answer(
        HermesDecisionAnswer(requestId: asked.last.requestId),
      );
      expect(second.status, HermesDecisionStatus.answered);
      expect(sent, hasLength(3));
      expect(sent.toSet(), hasLength(1));
      expect('${sent.last}', contains(value));
    });
  }
}

Future<ProviderContainer> _core(
  Directory folder,
  FakeHermesGateway gateway,
) async {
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
    folder,
    overrides: [
      hermesApiServiceProvider.overrideWithValue(service),
      hermesConfigProvider.overrideWith(() => _Config(gateway.baseUrl)),
    ],
  );
  addTearDown(runtime.dispose);
  return runtime.container;
}

Conversation _chat(DateTime now) => markNativeHermesConversation(
  Conversation(
    id: '${kHermesSessionConversationIdPrefix}stored-1',
    title: 'Garden shed',
    createdAt: now,
    updatedAt: now,
    metadata: const {'backend': 'hermes', 'hermesSessionId': 'stored-1'},
  ),
);

final class _Config extends HermesConfigController {
  _Config(this._baseUrl);

  final String _baseUrl;

  @override
  HermesConfig build() => HermesConfig(
    enabled: true,
    baseUrl: _baseUrl,
    mode: HermesBackendMode.desktopGateway,
    connectionId: 'conn-demo',
  );
}
