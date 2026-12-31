import 'fences.dart';

/// The lines before [at] as they were read: the words begin at [words], unless
/// a section is open.
typedef _Read = ({int at, FenceScanner lines, int words});

/// Where the words of an answer begin that come after its last tool call or
/// thinking, while it is written. What a section is, is [FenceScanner]'s rule.
/// It remembers how far it read.
class WordsBegin {
  static _Read get _nothing => (at: 0, lines: FenceScanner(), words: 0);

  _Read _read = _nothing;

  /// Before the last lines of the section that ended last: a thought grows
  /// there, with its end behind it.
  _Read _inSection = _nothing;
  String _text = '';

  /// Null within a section.
  int? of(String text) {
    if (!_holds(text, _read)) {
      if (!_holds(text, _inSection)) _inSection = _nothing;
      _read = _copy(_inSection);
    }
    var before = _copy(_read);
    for (
      var end = text.indexOf('\n', _read.at);
      end >= 0;
      end = text.indexOf('\n', _read.at)
    ) {
      final here = _copy(_read);
      _read = _next(_read, text, end, end + 1);
      if (_read.lines.sectionEnd != null) _inSection = before;
      before = here;
    }
    _text = text;
    final now = _next(_copy(_read), text, text.length, text.length);
    return now.lines.inSection ? null : now.words;
  }

  /// Whether [text] begins with what [read] has of the last one.
  bool _holds(String text, _Read read) =>
      text.startsWith(_text.substring(0, read.at));

  static _Read _copy(_Read read) =>
      (at: read.at, lines: read.lines.copy(), words: read.words);

  static _Read _next(_Read read, String text, int end, int at) {
    final hasReturn = end > read.at && text.codeUnitAt(end - 1) == 0x0D;
    read.lines.read(text.substring(read.at, hasReturn ? end - 1 : end));
    final ended = read.lines.sectionEnd;
    return (
      at: at,
      lines: read.lines,
      words: ended == null ? read.words : read.at + ended,
    );
  }
}
