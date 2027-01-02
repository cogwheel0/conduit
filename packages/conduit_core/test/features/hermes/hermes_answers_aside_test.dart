import 'package:checks/checks.dart';
import 'package:clock/clock.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show HermesPendingDecision;
import 'package:conduit_core/features/hermes/models/hermes_clarify_form.dart';
import 'package:conduit_core/features/hermes/models/hermes_run_event.dart'
    show HermesDecisionKind;
import 'package:conduit_core/features/hermes/providers/hermes_answers_aside.dart';
import 'package:test/test.dart';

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
      aside.forget('chat', asks('Which?'));
      check(aside.of('chat', asks('When?'))).isEmpty();
    });
  });
}
