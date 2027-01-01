/// Whether [answer] ends with a question to the person, so that a call that
/// ends after one answer goes on: its last line does, or the line above a list
/// of things to choose from.
bool asksBack(String answer) {
  final lines = [
    for (final line in answer.split('\n'))
      if (line.trim().isNotEmpty) line,
  ];
  if (lines.isEmpty) return false;
  final above = lines.lastIndexWhere((line) => !_listItem.hasMatch(line));
  return _question.hasMatch(
    (above < 0 ? lines.last : lines[above]).replaceAll(_citation, ''),
  );
}

final _listItem = RegExp(r'^\s*(?:[-*+•]|\d{1,3}[.)])\s');
final _citation = RegExp(r'\[\d{1,3}\]');

/// No words follow it: a quote's end, markup or an emoji may. Japanese often
/// asks without a question mark.
final _question = RegExp(r'(?:[?？؟]|か。)[^\p{L}\p{N}]*$', unicode: true);
