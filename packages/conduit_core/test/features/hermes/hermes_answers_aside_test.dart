import 'package:checks/checks.dart';
import 'package:clock/clock.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show
        ChatMessagesNotifier,
        HermesPendingDecision,
        chatMessagesProvider,
        pendingHermesDecisionOf;
import 'package:conduit_core/features/hermes/models/hermes_clarify_form.dart';
import 'package:conduit_core/features/hermes/models/hermes_run_event.dart'
    show HermesDecisionKind;
import 'package:conduit_core/features/hermes/providers/hermes_answers_aside.dart';
import 'package:conduit_core/features/hermes/providers/hermes_sessions_on_screen.dart'
    show hermesConnectionIdentityInUseProvider;
import 'package:conduit_core/features/hermes/services/hermes_run_transport.dart'
    show kHermesDecisionMeta, kHermesTransport;
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

class _OpenChat extends ActiveConversationNotifier {
  @override
  Conversation? build() => Conversation(
    id: 'chat',
    title: 'Paint',
    createdAt: DateTime.utc(2026, 9, 30),
    updatedAt: DateTime.utc(2026, 9, 30),
  );
}

class _Messages extends ChatMessagesNotifier {
  @override
  List<ChatMessage> build() => const [];

  void show(List<ChatMessage> messages) => state = messages;
}

void main() {
  final start = DateTime.utc(2026, 9, 30, 12);
  HermesPendingDecision asks(
    String prompt, {
    HermesDecisionKind kind = HermesDecisionKind.clarification,
    String id = 'request',
    Duration waits = const Duration(hours: 1),
  }) => HermesPendingDecision(
    messageId: 'answer',
    requestId: id,
    runtimeId: 'runtime-$id',
    kind: kind,
    prompt: prompt,
    expiresAt: start.add(waits),
  );
  const answers = {'q0': HermesClarifyDraft(text: 'blue paint')};

  test('a password or a secret is never kept', () {
    withClock(Clock.fixed(start), () {
      final aside = HermesAnswersAside();
      for (final kind in HermesDecisionKind.values) {
        final decision = asks('Which?', kind: kind);
        aside.keep('chat', decision, answers);
        check(because: kind.name, aside.of('chat', decision)).deepEquals(
          kind == HermesDecisionKind.clarification ? answers : const {},
        );
      }
    });
  });

  test('an answer is its own question\'s and chat\'s, until that is over', () {
    final aside = HermesAnswersAside();
    withClock(Clock.fixed(start), () {
      aside
        ..keep('chat', asks('Which?'), answers)
        ..keep('chat', asks('When?', waits: const Duration(minutes: 1)), answers);
      check(aside.of('chat', asks('Which?', id: 'again'))).deepEquals(answers);
      check(aside.of('fork', asks('Which?'))).isEmpty();
      check(aside.of('chat', asks('Where?'))).isEmpty();
      aside.forget('chat', asks('Which?', id: 'again'));
      check(aside.of('chat', asks('Which?'))).isEmpty();
      check(aside.of('chat', asks('When?'))).deepEquals(answers);
    });
    withClock(Clock.fixed(start.add(const Duration(minutes: 2))), () {
      // Asked again, now for longer: what was typed for the one that is over is gone.
      check(aside.of('chat', asks('When?'))).isEmpty();
      check(aside.isEmpty).isTrue();
    });
  });

  test('an answer goes once its chat shows the question settled, or another in '
      'its place, also while no card reads it', () {
    ChatMessage shows(Map<String, Object?>? decision) => ChatMessage(
      id: 'answer',
      role: 'assistant',
      content: '',
      timestamp: start,
      metadata: {
        'transport': kHermesTransport,
        'hermesSessionId': 'session',
        kHermesDecisionMeta: ?decision,
      },
    );
    Map<String, Object?> asking(String prompt, {String state = 'pending'}) => {
      'state': state,
      'kind': HermesDecisionKind.clarification.name,
      'requestId': 'renewed',
      'runtimeId': 'runtime-renewed',
      'prompt': prompt,
      'expiresAt': start.add(const Duration(hours: 1)).toIso8601String(),
    };
    withClock(Clock.fixed(start), () {
      final first = pendingHermesDecisionOf(
        shows({...asking('Which?'), 'requestId': 'first', 'runtimeId': 'run'}),
      )!;
      for (final (what, message, kept) in [
        ('not shown yet', shows(null), true),
        ('asked again', shows(asking('Which?')), true),
        ('settled', shows(asking('Which?', state: 'resolved')), false),
        ('another', shows(asking('Where?')), false),
      ]) {
        final container = ProviderContainer(
          overrides: [
            activeConversationProvider.overrideWith(_OpenChat.new),
            chatMessagesProvider.overrideWith(_Messages.new),
            hermesConnectionIdentityInUseProvider.overrideWithValue('hermes'),
            openWebUiAuthSessionEpochProvider.overrideWithValue(0),
          ],
        );
        addTearDown(container.dispose);
        // A page that has read it and is covered by another.
        container.listen(hermesAnswersAsideProvider, (_, _) {}).pause();
        final aside = container.read(hermesAnswersAsideProvider)
          ..keep('chat', first, answers);
        (container.read(chatMessagesProvider.notifier) as _Messages).show([
          message,
        ]);
        check(because: what, aside.isEmpty).equals(!kept);
      }
    });
  });
}
