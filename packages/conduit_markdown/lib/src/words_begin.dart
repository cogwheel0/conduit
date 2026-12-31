import 'fences.dart';

/// Where the words of an answer begin that come after its last tool call or
/// thinking, while it is written. It remembers how far it read.
class WordsBegin {
  static const _open = '<details', _close = '</details>';

  FenceScanner _fences = FenceScanner();

  /// What [_fences] has read, and the tags in it that are only code.
  String _read = '';
  final _written = <int>{};

  /// Null within a section. One that is written about, in code or behind a
  /// backslash, is words.
  int? of(String text) {
    final closed = text.lastIndexOf(_close);
    final from = closed < 0 ? 0 : closed + _close.length;
    for (
      var at = text.indexOf(_open, from);
      at >= 0;
      at = text.indexOf(_open, at + 1)
    ) {
      final line = at == 0 ? 0 : text.lastIndexOf('\n', at - 1) + 1;
      if (text.substring(line, at).trim().isEmpty && !_isCode(text, line, at)) {
        return null;
      }
    }
    return from;
  }

  bool _isCode(String text, int line, int at) {
    if (!text.startsWith(_read)) {
      _fences = FenceScanner();
      _read = '';
      _written.clear();
    }
    if (_written.contains(at)) return true;
    for (var from = _read.length; from < line;) {
      final end = text.indexOf('\n', from);
      _fences.read(text.substring(from, end));
      from = end + 1;
    }
    if (line > _read.length) _read = text.substring(0, line);
    if (_fences.fence == null) return false;
    final end = text.indexOf('\n', line);
    // Its container may end in this line, and the code with it.
    final place = _fences.place(text.substring(line, end < 0 ? null : end));
    if (place.depth < _fences.containers) return false;
    _written.add(at);
    return true;
  }
}
