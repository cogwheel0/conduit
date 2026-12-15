import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show pendingHermesDecisionOf;
import 'package:conduit_core/features/hermes/models/hermes_run_event.dart';
import 'package:conduit_core/features/hermes/services/hermes_decision_projection.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_transport.dart';
import 'package:conduit_core/features/hermes/services/hermes_pending_decision_store.dart';
import 'package:conduit_core/features/hermes/services/hermes_run_transport.dart'
    show applyHermesRunEventForTest, kHermesTransport;
import 'package:conduit_core/models/chat_message.dart';
import 'package:test/test.dart';

void main() {
  // Hermes 1.0.1 asks to disable or remove a server through the same
  // connection card as a set-up; read as one, approving it removed the
  // server.
  test('a connection target whose action Conduit does not name can only be '
      'declined', () {
    for (final (action, approvable) in [
      ('remove', false),
      ('disable', false),
      ('connect', true),
      ('install', true),
    ]) {
      final card = hermesDesktopConnectionTargetEvent(
        operationId: 'op-1',
        sessionId: 'runtime-1',
        targets: [
          {'name': 'docs', 'kind': 'mcp', 'action': action, 'state': 'pending'},
        ],
      )!;
      check(card.payload['action']).equals(action);
      final message = applyHermesRunEventForTest(
        ChatMessage(
          id: 'assistant-1',
          role: 'assistant',
          content: '',
          timestamp: DateTime.utc(2030),
          metadata: const {
            'transport': kHermesTransport,
            'hermesSessionId': 'stored-1',
          },
        ),
        HermesDecisionRequested(
          kind: HermesDecisionKind.mcpSetup,
          requestId: 'op-1/docs',
          raw: card.payload,
        ),
        runId: 'runtime-1',
      );
      check(
        because: action,
        pendingHermesDecisionOf(message)!.canApprove,
      ).equals(approvable);
    }
  });

  test('keeps restored decision message IDs stable', () {
    final pending = <HermesPendingDesktopDecision>[
      HermesPendingDesktopDecision(
        origin: 'https://hermes.example',
        storedSessionId: 'stored-1',
        runtimeId: 'runtime-1',
        requestId: 'request-1',
        kind: HermesPendingDesktopDecisionKind.clarification,
        expiresAt: DateTime.utc(2030),
      ),
    ];

    final first = hermesPendingDesktopDecisionMessages(
      pending,
      modelId: 'hermes',
    ).single;
    final second = hermesPendingDesktopDecisionMessages(
      pending,
      modelId: 'hermes',
    ).single;

    check(second.id).equals(first.id);
    check(second.timestamp).equals(first.timestamp);
  });

  test('keeps variable-length decision identity components distinct', () {
    final expiresAt = DateTime.utc(2030);
    final messages = hermesPendingDesktopDecisionMessages([
      HermesPendingDesktopDecision(
        origin: 'https://hermes.example',
        storedSessionId: 'a-b',
        runtimeId: 'runtime',
        requestId: 'c',
        kind: HermesPendingDesktopDecisionKind.clarification,
        expiresAt: expiresAt,
      ),
      HermesPendingDesktopDecision(
        origin: 'https://hermes.example',
        storedSessionId: 'a',
        runtimeId: 'runtime',
        requestId: 'b-c',
        kind: HermesPendingDesktopDecisionKind.clarification,
        expiresAt: expiresAt,
      ),
    ], modelId: 'hermes');

    check(messages.map((message) => message.id).toSet()).length.equals(2);
  });

  test('scopes restored decision IDs to the gateway origin', () {
    final expiresAt = DateTime.utc(2030);
    final messages = hermesPendingDesktopDecisionMessages([
      for (final origin in [
        'https://one.hermes.example',
        'https://two.hermes.example',
      ])
        HermesPendingDesktopDecision(
          origin: origin,
          storedSessionId: 'stored',
          runtimeId: 'runtime',
          requestId: 'request',
          kind: HermesPendingDesktopDecisionKind.clarification,
          expiresAt: expiresAt,
        ),
    ], modelId: 'hermes');

    check(messages.map((message) => message.id).toSet()).length.equals(2);
  });
}
