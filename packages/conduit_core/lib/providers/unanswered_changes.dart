import 'dart:async';

/// What a server last said, with the changes laid over it that it has not answered
/// yet: they are shown at once, in the order they were asked for, and a read that
/// comes meanwhile takes none of them back.
final class UnansweredChanges<T extends Object> {
  /// With [inTurn] each change goes out once the one before it is answered, as they
  /// must where whoever sends them doesn't see to that.
  UnansweredChanges({this.inTurn = true});

  final bool inTurn;

  /// Null until it is known.
  T? get said => _said;
  T? _said;

  final _changes = <_Change<T>>[];
  Future<void> _last = Future<void>.value();
  int _asked = 0;
  int _taken = 0;

  /// Goes up with every answer. A read that began before one can be from before the
  /// change it answers.
  int get answers => _answers;
  int _answers = 0;

  /// What is shown; null until anything is known.
  T? get shown => switch (_said) {
    // Not one that a newer one's answer is about already.
    final said? => _changes
        .where((change) => change.number > _taken)
        .fold<T>(said, (shown, change) => change.over(shown)),
    null => null,
  };

  /// Whether a change is still to be answered.
  bool get isWaiting => _changes.isNotEmpty;

  /// The server says [said], by a read.
  void read(T said) => _said = said;

  /// Lays [over] what is shown until [send] is answered; [shows] is called whenever
  /// that has changed what is. [taken] is what the server has once it took it, given
  /// what it said before. Refused, the change is gone again, and this throws.
  Future<R> change<R>({
    required T Function(T shown) over,
    required Future<R> Function() send,
    required T? Function(T? said, R answer) taken,
    required void Function() shows,
  }) async {
    final number = ++_asked;
    final change = _Change<T>(number, over);
    _changes.add(change);
    final before = _last;
    final done = Completer<void>();
    _last = done.future;
    shows();
    try {
      if (inTurn) await before;
      final answer = await send();
      // An older one's answer says nothing over a newer one's.
      if (number > _taken) {
        _taken = number;
        _said = taken(_said, answer);
      }
      return answer;
    } finally {
      _changes.remove(change);
      _answers++;
      done.complete();
      shows();
    }
  }
}

final class _Change<T> {
  _Change(this.number, this.over);

  final int number;
  final T Function(T shown) over;
}
