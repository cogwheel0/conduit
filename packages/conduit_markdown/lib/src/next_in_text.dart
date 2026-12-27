/// Where [pattern] comes next in [text], for a rule that asks at one opening
/// after another.
///
/// A pattern such as `<([^>]+)>` runs to the end of the text at every opening
/// that nothing closes, which takes seconds on a long message full of them.
/// Asked in order, this reads the text once however many openings there are.
final class NextInText {
  NextInText(this.text, this.pattern);

  final String text;
  final Pattern pattern;
  int _askedFrom = 0;
  int _found = -1;

  /// The first place of [pattern] at or after [start], or the text's length.
  int from(int start) {
    if (start >= _askedFrom && start <= _found) return _found;
    _askedFrom = start;
    return _found = _search(start);
  }

  int _search(int start) {
    // `indexOf` tries a RegExp at one place after another, which is far slower
    // than letting it search.
    if (pattern case final RegExp pattern) {
      for (final match in pattern.allMatches(text, start)) {
        return match.start;
      }
      return text.length;
    }
    final found = text.indexOf(pattern, start);
    return found < 0 ? text.length : found;
  }
}
