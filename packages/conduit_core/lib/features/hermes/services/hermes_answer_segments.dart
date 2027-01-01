/// An answer as it streams, in segments: what the agent wrote before each
/// tool, and what it writes now.
///
/// The text a Hermes turn ends with (`message.complete`, a run's `output`) is
/// the agent's last message alone, so it settles the last segment and leaves
/// the ones before it.
final class HermesAnswerSegments {
  /// The segments' text, the open one last. Hermes streams the blank line
  /// between two of them as the start of the later one.
  final List<StringBuffer> _segments = [StringBuffer()];

  String get text => _segments.join();

  /// The segments that say something.
  List<String> get parts => [
    for (final segment in _segments)
      if (segment.toString() case final said when said.trim().isNotEmpty) said,
  ];

  /// [text] without its open segment.
  String get sealed => _segments.take(_segments.length - 1).join();

  void add(String delta) => _segments.last.write(delta);

  /// The open segment is over: a tool runs, or Hermes says so.
  void seal() {
    if (_segments.last.isNotEmpty) _segments.add(StringBuffer());
  }

  /// Takes [said], a message Hermes gives whole in the middle of a turn
  /// because it did not stream, or not to its end. Returns what of it is new,
  /// as a delta.
  String interim(String said) {
    if (said.trim().isEmpty) {
      seal();
      return '';
    }
    final open = _segments.last.toString();
    final body = open.trimLeft();
    final String delta;
    if (body.isEmpty) {
      delta = _apart(text, said);
    } else if (said.startsWith(body)) {
      delta = said.substring(body.length);
    } else if (_words(said) == _words(body)) {
      delta = '';
    } else {
      seal();
      delta = _apart(text, said);
    }
    add(delta);
    seal();
    return delta;
  }

  /// Settles the last segment with [output] and returns the whole answer.
  String complete(String output) {
    final said = _words(output);
    if (said.isEmpty) return text;
    // Which segments the output repeats is told by their words, the latest
    // first: a tool can start while a message still streams, and an older
    // Hermes may give the whole answer.
    var tail = '';
    var last = true;
    for (var from = _segments.length - 1; from >= 0; from--) {
      final segment = _segments[from].toString();
      final words = _words(segment);
      if (words.isEmpty) continue;
      tail = '$words$tail';
      if (said.startsWith(tail)) return _replaceFrom(from, output);
      // It lags behind what streamed, or no words followed the last tool and
      // it is the message before that one.
      if (tail.startsWith(said) && (last || _openIsBlank)) return text;
      last = false;
    }
    return _replaceFrom(_segments.length - 1, output);
  }

  bool get _openIsBlank => _segments.last.toString().trim().isEmpty;

  String _replaceFrom(int from, String output) {
    final before = _segments.take(from).join();
    final open = _segments[from].toString();
    final space = open.substring(0, open.length - open.trimLeft().length);
    _segments
      ..removeRange(from, _segments.length)
      ..add(
        StringBuffer(
          before.trim().isEmpty || !space.contains('\n')
              ? _apart(before, output)
              : '$space${output.trimLeft()}',
        ),
      );
    return text;
  }

  /// [next] after [before], a blank line between them.
  static String _apart(String before, String next) =>
      before.trim().isEmpty || before.endsWith('\n') ? next : '\n\n$next';

  static final RegExp _space = RegExp(r'\s+');

  /// [text] without its white space, which Hermes trims and joins otherwise
  /// than it streams it.
  static String _words(String text) => text.replaceAll(_space, '');
}

/// The answer of a run that ended with [output], its last message, while only
/// [shown] was kept of what streamed: that text says no more where a tool
/// ran, just that one did ([usedTools]).
String hermesAnswerEndedWith(
  String output, {
  required String shown,
  required bool usedTools,
}) {
  if (!usedTools || shown.trim().isEmpty) return output;
  final segments = HermesAnswerSegments();
  for (final part in shown.split(_paragraphs)) {
    segments
      ..add(part)
      ..seal();
  }
  return segments.complete(output);
}

/// Before each blank line, so that every part but the first starts with it.
final RegExp _paragraphs = RegExp(r'(?=\n\n)');
