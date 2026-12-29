part of 'streaming_helper.dart';

/// The number a live event of an answer has, or what is read of it is as of. Open
/// WebUI gives them from 0.14 on, counted anew in each run.
int? _pieceNumber(Object? number) => number is int ? number : null;

/// Where the pieces stood as a read of the answer began.
typedef _ReadSince = ({int begun, int reset, int came, int heard});

/// The order of an answer's live pieces.
///
/// A number says something only within its run, and a run can begin unheard. So
/// what tells is when a piece came: the server keeps each before it sends it, and
/// gives the answer with all its runs, so a read has all that came before it began.
/// A piece that came later is left out only where its place in the row shows that
/// the answer has it. Any that doesn't follow waits, as those behind it do, for a
/// read that begins after it. Reads can overlap, and an older one tells nothing.
final class _PieceOrder {
  _PieceOrder({required this.read});

  /// Reads the answer as the server has it now, and takes it ([whole]).
  final Future<void> Function() read;

  /// Reads that didn't help before what waits is shown as it came.
  static const _reads = 3;

  /// The piece the answer goes up to, and when it came: 0 if it was read.
  int _last = 0;
  int _lastAt = 0;

  /// The number of the last piece that came, and how many did.
  int _came = 0;
  int _heard = 0;

  /// How often the count began anew.
  int _reset = 0;
  int _missed = 0;
  bool _reading = false;

  /// How many reads began, and which of them was taken last.
  int _begun = 0;
  int _taken = 0;

  /// [again]: not above the one before it, so it came twice or is in a new run;
  /// or behind such a one with a gap between, so it may be of that run.
  final _waiting =
      <({int at, int number, bool again, void Function() apply})>[];

  /// A read begins.
  _ReadSince begin() => (
    begun: ++_begun,
    reset: _reset,
    came: _came,
    heard: _heard,
  );

  /// The piece [number], which [apply] adds to the answer. Without a number there
  /// is nothing to go by.
  void piece(int? number, void Function() apply) {
    if (number == null) return apply();
    final before = _waiting.lastOrNull;
    _waiting.add((
      at: ++_heard,
      number: number,
      again:
          number <= _came ||
          before != null && before.again && number != before.number + 1,
      apply: apply,
    ));
    _came = number;
    _go();
  }

  /// Whether to take the whole answer as of [number], heard live or read [since].
  /// Without a number a run has ended or pauses, and the next counts anew.
  bool whole(int? number, {_ReadSince? since}) {
    if (number == null) {
      _reset++;
      _last = _came = 0;
      _waiting.clear();
      return true;
    }
    if (since == null) {
      if (number <= _came) {
        // Of a run whose beginning wasn't heard, or once more.
        piece(number, () {});
        return false;
      }
      _waiting.clear();
      _last = _came = number;
      _lastAt = ++_heard;
      return true;
    }
    if (since.reset != _reset || since.begun < _taken) return false;
    _taken = since.begun;
    scheduleMicrotask(_go);
    _waiting.removeWhere((piece) => piece.at <= since.heard);
    if (number < since.came) {
      // Less than had come as it was asked: a new run. What came of the old one
      // meanwhile, up to where the new count shows, is in the answer as well.
      final begins = _waiting.indexWhere((piece) => piece.again);
      if (begins > 0) _waiting.removeRange(0, begins);
      if (_waiting.isEmpty) _came = number;
    } else if (_lastAt > since.heard && number < _last) {
      // The answer has gone on since.
      return false;
    }
    _last = number;
    _lastAt = 0;
    // What waits came before this answer to the read, which has it. A number up to
    // here that comes only now is late or in a new run.
    if (number > _came && !_waiting.any((piece) => piece.again)) _came = number;
    return true;
  }

  /// The answer ends without its words being told: what waits is all there is.
  void end() {
    _missed = _reads;
    _go();
    whole(null);
  }

  void _go() {
    while (_waiting.isNotEmpty) {
      final (:at, :number, :again, :apply) = _waiting.first;
      final isIn = number <= _last && !again;
      if (!isIn && number != _last + 1 && _missed < _reads) {
        unawaited(_catchUp());
        return;
      }
      _waiting.removeAt(0);
      if (isIn) continue;
      _last = number;
      _lastAt = at;
      apply();
    }
    _missed = 0;
  }

  Future<void> _catchUp() async {
    if (_reading) return;
    _reading = true;
    final first = _waiting.first.at;
    try {
      await read();
    } finally {
      _reading = false;
    }
    if (_waiting.firstOrNull?.at != first) {
      _missed = 0;
    } else if (++_missed < _reads) {
      // With the next piece: nothing is asked again and again.
      return;
    }
    _go();
  }
}
