import 'package:clock/clock.dart';
import 'package:conduit_core/services/api_service.dart' show ApiService;
import 'package:riverpod/riverpod.dart';

/// When the last request for each answer went out to Open WebUI, by the
/// answer's id, while the app runs. A message can wait long for its server,
/// and its answer is as old as the message. Not in it: an answer asked for in
/// an earlier run, or of another service.
final answerRequestedAtProvider =
    NotifierProvider<AnswerRequestedAt, Map<String, DateTime>>(
      AnswerRequestedAt.new,
    );

/// The answers whose request Open WebUI has had
/// [ApiService.heldRefusalWindow] to refuse, and will answer only once they are
/// written ([ApiService.onAnswersHeld]): their messages count as taken. By the
/// answer's id, with an object of that request's own: an answer that goes on is
/// asked for again under the same id.
final heldAnswersProvider = NotifierProvider<HeldAnswers, Map<String, Object>>(
  HeldAnswers.new,
);

final class HeldAnswers extends Notifier<Map<String, Object>> {
  @override
  Map<String, Object> build() => const {};

  void note(Iterable<String> answerIds) =>
      state = _withNewest(state, answerIds, Object());
}

final class AnswerRequestedAt extends Notifier<Map<String, DateTime>> {
  /// Read only until the answer shows something: the newest are enough.
  static const int limit = 64;

  @override
  Map<String, DateTime> build() => const {};

  void note(Iterable<String> answerIds) =>
      state = _withNewest(state, answerIds, clock.now());
}

/// [noted] with [value] for each of [answerIds], the newest last and at most
/// [AnswerRequestedAt.limit].
Map<String, T> _withNewest<T>(
  Map<String, T> noted,
  Iterable<String> answerIds,
  T value,
) {
  final ids = answerIds.toSet();
  final all = {
    for (final entry in noted.entries)
      if (!ids.contains(entry.key)) entry.key: entry.value,
    for (final id in ids) id: value,
  };
  final surplus = all.length - AnswerRequestedAt.limit;
  return surplus <= 0 ? all : Map.fromEntries(all.entries.skip(surplus));
}
