/// A piece of a long text, shown as one widget: `[start, end)` of it, and
/// whether a line break, which the piece leaves out, follows.
typedef TextPiece = ({int start, int end, bool breaks});

/// Cuts [text] into pieces of at most [most] characters, so that a view can
/// make those it shows and no others: after a whole line where one ends, else
/// within the line, never within a character's surrogate pair. Joined again,
/// each with its break, they are [text].
List<TextPiece> textPieces(String text, {int most = 2000}) {
  assert(most > 1);
  final pieces = <TextPiece>[];
  var start = 0;
  while (start < text.length) {
    if (text.length - start <= most) {
      pieces.add((start: start, end: text.length, breaks: false));
      break;
    }
    var end = start + most;
    // Within the piece: a search of the whole text goes back to its beginning
    // for every piece of a long line.
    final line = start + text.substring(start, end + 1).lastIndexOf('\n');
    // A piece of a break alone would show and copy nothing.
    if (line > start) {
      pieces.add((start: start, end: line, breaks: true));
      start = line + 1;
      continue;
    }
    if (text.codeUnitAt(end) & 0xFC00 == 0xDC00 &&
        text.codeUnitAt(end - 1) & 0xFC00 == 0xD800) {
      end--;
    }
    pieces.add((start: start, end: end, breaks: false));
    start = end;
  }
  return pieces;
}
