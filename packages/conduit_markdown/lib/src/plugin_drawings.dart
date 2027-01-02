import 'answer_parts.dart';
import 'details_block_syntax.dart';
import 'embed_utils.dart';
import 'fence_repairs.dart';
import 'fences.dart';
import 'markdown_preprocessor.dart';

const _start = '@@@VIZ-START';
const _end = '@@@VIZ-END';

final _startLine = RegExp(
  '^([ \\t]*)$_start[ \\t]*\\r?\$',
  multiLine: true,
);
final _markup = RegExp(r'\s*(?:<|&lt;)');
final _fence = RegExp('```|~~~');
final _markupToCome = RegExp(r'\s*(?:&(?:l(?:t)?)?)?$');

/// [content], an answer, cut at what Open WebUI's plugin "Inline Visualizer"
/// has a model write into it: HTML or SVG between two markers, for the plugin's
/// own page to draw. Null stands for such a drawing, and the texts around it are
/// as they were written; a blank one is left out.
///
/// It goes by the text alone, which is all a notification or a copy has. The
/// start stands on a line of its own, outside code and sections, with markup
/// behind it: an answer can also speak of the markers. In a list it is set in, as
/// the plugin takes it, too; what follows it there no longer is.
///
/// While the answer is [streaming], a drawing without its end is one already,
/// and a marker is held back while it is written. In a finished answer such a
/// drawing is text, as what follows it can't be told from it, unless it is taken
/// for [cutOff]: then the answer ends before it.
List<String?> cutAtPluginDrawings(
  String content, {
  bool streaming = false,
  bool cutOff = false,
}) {
  if (!content.contains(_start) && !streaming) return [content];
  final open = streaming || cutOff;
  final pieces = <String?>[];
  // What was read so far, without the drawings: code and lists go on over one.
  final read = StringBuffer();
  var indent = 0;
  void text(int from, int to) {
    final piece = content.substring(from, to);
    read.write(piece);
    if (piece.trim().isNotEmpty) pieces.add(_setOut(piece, indent));
  }

  var from = 0;
  var searched = 0;
  while (content.contains(_start, searched)) {
    final start = _startLine.allMatches(content, searched).firstOrNull;
    if (start == null) break;
    searched = start.end;
    final end = _endOf(content, start, open: open);
    if (end == null ||
        _isQuotedOrCode(
          '$read${content.substring(from, start.end)}',
          behind: _withoutAny(content.substring(end), open: open),
        )) {
      continue;
    }
    text(from, start.start);
    pieces.add(null);
    from = searched = end;
    indent = start[1]!.length;
  }
  text(
    from,
    streaming ? _withoutHalfMarker(content, '$read', from) : content.length,
  );
  return pieces;
}

/// Where the drawing ends that begins with [start], a marker's line; null where none
/// does. With [open], one without its end goes on to the end of [content].
int? _endOf(String content, RegExpMatch start, {required bool open}) {
  final begins =
      _markup.matchAsPrefix(content, start.end) != null ||
      open && _markupToCome.matchAsPrefix(content, start.end) != null;
  if (!begins) return null;
  final end = content.indexOf(_end, start.end);
  final next = _startLine.allMatches(content, start.end).firstOrNull?.start;
  if (end < 0) return next == null && open ? content.length : null;
  return next != null && next < end ? null : end + _end.length;
}

/// [content] without what stands between markers, be it a drawing or an example of
/// one: a fence in there is none of the answer's.
String _withoutAny(String content, {required bool open}) {
  final left = StringBuffer();
  var from = 0;
  for (final start in _startLine.allMatches(content)) {
    if (_endOf(content, start, open: open) case final end?) {
      left.write(content.substring(from, start.start));
      from = end;
    }
  }
  left.write(content.substring(from));
  return '$left';
}

/// [cutAtPluginDrawings] for a page that draws each text by itself. The address
/// of a link can stand in any of them. A footnote is found in its own alone.
List<String?> drawnAroundPluginDrawings(
  String content, {
  bool streaming = false,
}) {
  final pieces = cutAtPluginDrawings(content, streaming: streaming);
  if (pieces.nonNulls.length < 2 || !content.contains(']:')) return pieces;
  var place = '\uE0FD';
  while (content.contains(place)) {
    place += '\uE0FD';
  }
  final whole = ConduitMarkdownPreprocessor.withOwnAddresses(
    [for (final piece in pieces) piece ?? place].join('\n\n'),
  );
  final texts = whole.split(place);
  // Something took a place away: as it was written, then.
  if (texts.length != pieces.where((piece) => piece == null).length + 1) {
    return pieces;
  }
  return [
    for (final (index, text) in texts.indexed) ...[
      if (index > 0) null,
      if (text.trim().isNotEmpty) text,
    ],
  ];
}

/// Whether [content] may have a drawing, or an example of one.
bool mayHavePluginDrawing(String content) => content.contains(_start);

/// [content] without the drawings of [cutAtPluginDrawings]: its words, for a
/// copy. Only the space around a drawing goes with it.
String withoutPluginDrawings(
  String content, {
  bool streaming = false,
  bool cutOff = false,
}) {
  final pieces = cutAtPluginDrawings(
    content,
    streaming: streaming,
    cutOff: cutOff,
  );
  if (!pieces.contains(null)) return pieces.firstOrNull ?? '';
  return [
    for (final (index, piece) in pieces.indexed)
      if (piece != null)
        _beside(piece, before: index > 0, after: index < pieces.length - 1),
  ].join('\n\n');
}

String _beside(String text, {required bool before, required bool after}) {
  final begun = before ? text.replaceFirst(_spaceBefore, '') : text;
  return after ? begun.trimRight() : begun;
}

/// The blank lines before a text, or the space before its first word on the same
/// line: never what indents its first line.
final _spaceBefore = RegExp(r'^(?:(?:[ \t]*\r?\n)+|[ \t]+)');

/// [withoutPluginDrawings] for a voice, a notification, a shortcut, a title or a
/// preview: an answer that was cut off within a drawing ends before it.
String spokenAroundPluginDrawings(String content, {bool streaming = false}) =>
    withoutPluginDrawings(content, streaming: streaming, cutOff: true);

/// Whether [embed] is the page that plugin puts above an answer to draw in. It
/// takes the drawing from the web client's page around it, so it stays empty
/// anywhere else and says to change a setting that wouldn't help.
bool isPluginDrawingPage(Object? embed) {
  final source = extractEmbedSource(embed);
  return source != null &&
      source.contains('data-iv-build=') &&
      source.contains(_start);
}

/// Whether the last line of [before] is code, in a `<details>` section or in
/// what the model thinks. What stands [behind] it has a say in where code ends.
bool _isQuotedOrCode(String before, {String behind = ''}) {
  // A fence that ends in a carriage return closes nothing.
  final fences = readFences('$before\n$behind'.replaceAll('\r\n', '\n'));
  bool isCode(int line) =>
      fences.lines[line] == FencedLine.code ||
      fences.lines[line] == FencedLine.nested ||
      fences.indented.contains(line);
  // Without the carriage returns, too.
  final lines = [for (final line in before.split('\n')) line.trimRight()];
  // How many sections are open. One begins with its line, or with what a list or
  // a quote has there: in a sentence its tag is a word.
  var depth = 0;
  // In how many lists and quotes it is, and ends with.
  var within = 0;
  final scanner = FenceScanner(sections: false);
  for (final (index, line) in lines.indexed) {
    // Code can stand out of its list. Its fences say where that ends.
    if (isCode(index) &&
        _fence.matchAsPrefix(line, behindMarks.matchAsPrefix(line)!.end) ==
            null) {
      continue;
    }
    // A paragraph goes on in a line without its marks.
    final goesOn =
        scanner.inParagraph &&
        behindMarks.matchAsPrefix(line)![0]!.trim().isEmpty;
    final stays = goesOn || scanner.place(line).depth >= within;
    scanner.read(line);
    if (!stays || scanner.containers < within) depth = 0;
    if (isCode(index)) continue;
    if (depth > 0) {
      depth += DetailsBlockSyntax.unclosedDepth([line]);
    } else if (_opensSection(line)) {
      depth = DetailsBlockSyntax.unclosedDepth([line]);
      within = scanner.containers;
    }
  }
  return isCode(lines.length - 1) ||
      depth > 0 ||
      answerParts(before).last.kind == AnswerPartKind.thinking;
}

bool _opensSection(String line) => const DetailsBlockSyntax().pattern.hasMatch(
  line.substring(behindMarks.matchAsPrefix(line)!.end),
);

/// [text], which stood behind a drawing set in by [indent], with its own first
/// lines no longer set in that far: on its own they would be code.
String _setOut(String text, int indent) {
  if (indent == 0) return text;
  final lines = text.split('\n');
  for (final (index, line) in lines.indexed) {
    final blank = line.trim().isEmpty;
    final own = line.length - line.trimLeft().length;
    // The rest of the end marker's line.
    if (index == 0 || blank) continue;
    if (own < indent) break;
    lines[index] = line.substring(indent);
  }
  return lines.join('\n');
}

/// Where the last line of [content] starts if it may become a marker, else the
/// end of [content]. [read] is what stands before [from].
int _withoutHalfMarker(String content, String read, int from) {
  final line = content.lastIndexOf('\n') + 1;
  if (line < from) return content.length;
  final begun = content.substring(line).trim();
  return begun.isNotEmpty &&
          _start.startsWith(begun) &&
          !_isQuotedOrCode('$read${content.substring(from)}')
      ? line
      : content.length;
}
