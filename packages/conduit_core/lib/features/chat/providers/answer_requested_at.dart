import 'package:clock/clock.dart';
import 'package:riverpod/riverpod.dart';

/// When the last request for each answer went out to Open WebUI, by the
/// answer's id, while the app runs. A message can wait long for its server,
/// and its answer is as old as the message. Not in it: an answer asked for in
/// an earlier run, or of another service.
final answerRequestedAtProvider =
    NotifierProvider<AnswerRequestedAt, Map<String, DateTime>>(
      AnswerRequestedAt.new,
    );

final class AnswerRequestedAt extends Notifier<Map<String, DateTime>> {
  /// Read only until the answer shows something: the newest are enough.
  static const int limit = 64;

  @override
  Map<String, DateTime> build() => const {};

  void note(Iterable<String> answerIds) {
    final ids = answerIds.toSet();
    final now = clock.now();
    final times = {
      for (final MapEntry(:key, :value) in state.entries)
        if (!ids.contains(key)) key: value,
      for (final id in ids) id: now,
    };
    final surplus = times.length - limit;
    state = surplus <= 0 ? times : Map.fromEntries(times.entries.skip(surplus));
  }
}
