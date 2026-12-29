part of 'streaming_helper.dart';

/// The number a live event of an answer has, or what is read of it is as of. Open
/// WebUI gives them from 0.14 on, counted anew in each run.
int? _pieceNumber(Object? number) => number is int ? number : null;

/// Where the pieces stood as a read of the answer began.
typedef _ReadSince = ({int run, int last});

/// The order of an answer's live pieces. One that is in the answer already is left
/// out. One after a gap waits, as those behind it do, while the answer is read.
final class _PieceOrder {
  _PieceOrder({required this.read});

  /// Reads the answer as the server has it now, and takes it ([whole]).
  final Future<void> Function() read;

  /// Reads that told nothing new before what waits is shown with its gap.
  static const _reads = 3;

  int _run = 0;
  int _last = 0;

  /// Whether a read has told of [_last] since the last piece: a lower number is
  /// an old piece then, not the first of a run whose beginning wasn't heard.
  bool _told = false;
  int _missed = 0;
  bool _reading = false;
  final _waiting = <({int number, void Function() apply})>[];

  _ReadSince get now => (run: _run, last: _last);

  /// The piece [number], which [apply] adds to the answer. Without a number there
  /// is nothing to go by.
  void piece(int? number, void Function() apply) {
    if (number == null) return apply();
    _waiting.add((number: number, apply: apply));
    _go();
  }

  /// Whether the whole answer as of [number] is news, heard live or read [since].
  /// Without a number a run has ended or pauses, and the next counts anew.
  bool whole(int? number, {_ReadSince? since}) {
    if (number == null) {
      _run++;
      _last = 0;
      _told = false;
      _waiting.clear();
      return true;
    }
    if (since != null) {
      if (since.run != _run) return false;
      _told = true;
      // The server had at least what was here as it was asked. With less it is in
      // a new run. What waits can be the old one's: the next piece tells.
      if (number < since.last) {
        _run++;
        _last = 0;
        _waiting.clear();
      }
    }
    if (number <= _last) return false;
    _last = number;
    // Once it is taken.
    scheduleMicrotask(_go);
    return true;
  }

  void _go() {
    while (_waiting.isNotEmpty) {
      final (:number, :apply) = _waiting.first;
      final fits = number == _last + 1 || number <= _last && _told;
      if (!fits && _missed < _reads) {
        unawaited(_catchUp());
        return;
      }
      _waiting.removeAt(0);
      if (number <= _last) continue;
      _last = number;
      _told = false;
      apply();
    }
    _missed = 0;
  }

  Future<void> _catchUp() async {
    if (_reading) return;
    _reading = true;
    final (before, told) = (now, _told);
    try {
      await read();
    } finally {
      _reading = false;
    }
    if (now != before || _told != told) {
      _missed = 0;
    } else if (++_missed < _reads) {
      // With the next piece: nothing is asked again and again.
      return;
    }
    _go();
  }
}
