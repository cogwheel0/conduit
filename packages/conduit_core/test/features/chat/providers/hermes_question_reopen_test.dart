import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/hermes/models/hermes_run_event.dart';
import 'package:conduit_core/features/hermes/services/hermes_decision_projection.dart';
import 'package:conduit_core/features/hermes/services/hermes_message_mapper.dart'
    show restoreHermesDesktopRunningMessage;
import 'package:conduit_core/features/hermes/services/hermes_pending_decision_store.dart';
import 'package:conduit_core/features/hermes/services/hermes_run_transport.dart'
    show applyHermesRunEventForTest, kHermesDecisionMeta, kHermesTransport;
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/testing.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

class _NoChat extends ActiveConversationNotifier {
  @override
  Conversation? build() => null;
}

final _expires = DateTime.now().toUtc().add(const Duration(minutes: 5));

Map<String, Object?> _question(
  String requestId, {
  String session = 'stored-1',
}) => <String, Object?>{
  'state': 'pending',
  'kind': 'secret',
  'requestId': requestId,
  'runtimeId': 'rt-$session',
  'storedSessionId': session,
  'prompt': 'Enter your Demo Weather API key',
  'expiresAt': _expires.toIso8601String(),
};

/// A Hermes chat reopened while its turn waits on question `srq-1`: the
/// question as saved (its own row), then the running turn's row, onto which
/// the resume replays the same question.
List<ChatMessage> _reopened() {
  var messages = <ChatMessage>[
    ChatMessage(
      id: 'answer-0',
      role: 'assistant',
      content: 'Here is the forecast plan.',
      timestamp: DateTime.utc(2026, 12, 15),
      metadata: const <String, dynamic>{
        'transport': kHermesTransport,
        'hermesSessionId': 'stored-1',
      },
    ),
    ...hermesPendingDesktopDecisionMessages(<HermesPendingDesktopDecision>[
      HermesPendingDesktopDecision(
        origin: 'https://hermes.example',
        storedSessionId: 'stored-1',
        runtimeId: 'rt-stored-1',
        requestId: 'srq-1',
        kind: HermesPendingDesktopDecisionKind.secret,
        expiresAt: _expires,
        prompt: 'Enter your Demo Weather API key',
      ),
    ], modelId: 'hermes:agent:demo'),
  ];
  messages = restoreHermesDesktopRunningMessage(
    messages,
    sessionId: 'stored-1',
    modelId: 'hermes:agent:demo',
    isRunning: true,
  );
  final running = messages.last;
  messages[messages.length - 1] = running.copyWith(
    metadata: <String, dynamic>{
      ...?running.metadata,
      'transport': kHermesTransport,
      'hermesSessionId': 'stored-1',
      kHermesDecisionMeta: _question('srq-1'),
    },
  );
  return messages;
}

void main() {
  late FakeAppLifecycle lifecycle;
  late ProviderContainer container;

  setUp(() {
    lifecycle = FakeAppLifecycle();
    container = ProviderContainer(
      overrides: [
        activeConversationProvider.overrideWith(_NoChat.new),
        apiServiceProvider.overrideWithValue(null),
        socketServiceProvider.overrideWithValue(null),
        appLifecycleProvider.overrideWithValue(lifecycle),
      ],
    );
    addTearDown(container.dispose);
    addTearDown(lifecycle.dispose);
  });

  List<String> waiting() => [
    for (final message in container.read(chatMessagesProvider))
      if (pendingHermesDecisionOf(message) case final pending?)
        '${message.id} ${pending.requestId}',
  ];

  void show(List<ChatMessage> messages) =>
      container.read(chatMessagesProvider.notifier).setMessages(messages);

  test('a question answered after reopening its chat closes on every row '
      'that asked it', () {
    final messages = _reopened();
    show(messages);
    check(waiting()).length.equals(2);

    closeHermesDecision(container, messages.last.id, 'srq-1');

    check(waiting()).isEmpty();
  });

  // Answered elsewhere, expired or withdrawn: the turn runtime sends each
  // as the same settle, which the turn applies to its own row.
  test('a question Hermes closes after the chat was reopened closes on every '
      'row that asked it', () {
    final messages = _reopened();
    show(messages);

    updateHermesTurnRow(
      container,
      messages.last.id,
      (message) => applyHermesRunEventForTest(
        message,
        const HermesPromptSettled(promptId: 'srq-1', kind: 'secret'),
      ),
    );

    check(waiting()).isEmpty();
  });

  test('another question, or the same id in another session, stays', () {
    final messages = _reopened();
    ChatMessage asking(String id, Map<String, Object?> question) => ChatMessage(
      id: id,
      role: 'assistant',
      content: '',
      timestamp: DateTime.utc(2026, 12, 15),
      metadata: <String, dynamic>{
        'transport': kHermesTransport,
        'hermesSessionId': question['storedSessionId'],
        kHermesDecisionMeta: question,
      },
    );
    show([
      asking('other-question', _question('srq-2')),
      asking('other-session', _question('srq-1', session: 'stored-2')),
      ...messages,
    ]);

    closeHermesDecision(container, messages.last.id, 'srq-1');
    updateHermesTurnRow(
      container,
      messages.last.id,
      (message) => applyHermesRunEventForTest(
        message,
        const HermesPromptSettled(promptId: 'srq-1', kind: 'secret'),
      ),
    );

    check(waiting())
        .deepEquals(['other-question srq-2', 'other-session srq-1']);
  });
}
