import 'answer_parts.dart';
import 'details_block_syntax.dart';
import 'embed_utils.dart';
import 'fence_repairs.dart';
import 'markdown_preprocessor.dart';

const _start = '@@@VIZ-START';
const _end = '@@@VIZ-END';

final _startLine = RegExp(
  '^([ \\t]*)$_start[ \\t]*\\r?\$',
  multiLine: true,
);
final _markup = RegExp(r'\s*(?:<|&lt;)');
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
/// drawing is text, as what follows it can't be told from it.
List<String?> cutAtPluginDrawings(String content, {bool streaming = false}) {
  if (!content.contains(_start) && !streaming) return [content];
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
    if (_isQuotedOrCode('$read${content.substring(from, start.end)}')) continue;
    final begins =
        _markup.matchAsPrefix(content, start.end) != null ||
        streaming && _markupToCome.matchAsPrefix(content, start.end) != null;
    if (!begins) continue;
    final end = content.indexOf(_end, start.end);
    final next = _startLine.allMatches(content, start.end).firstOrNull?.start;
    if (end < 0 ? next != null || !streaming : next != null && next < end) {
      continue;
    }
    text(from, start.start);
    pieces.add(null);
    if (end < 0) return pieces;
    from = searched = end + _end.length;
    indent = start[1]!.length;
  }
  text(
    from,
    streaming ? _withoutHalfMarker(content, '$read', from) : content.length,
  );
  return pieces;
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

/// [content] without the drawings of [cutAtPluginDrawings]: its words, for a
/// copy or a preview.
String withoutPluginDrawings(String content, {bool streaming = false}) {
  final pieces = cutAtPluginDrawings(content, streaming: streaming);
  if (!pieces.contains(null)) return pieces.firstOrNull ?? '';
  return [
    for (final piece in pieces)
      if (piece != null) piece.trim(),
  ].join('\n\n');
}

/// [withoutPluginDrawings] for a voice, a notification or a shortcut: an answer
/// that was cut off within a drawing ends before it.
String spokenAroundPluginDrawings(String content) =>
    withoutPluginDrawings(content, streaming: true);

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
/// what the model thinks.
bool _isQuotedOrCode(String before) {
  final fences = readFences(before);
  bool isCode(int line) =>
      fences.lines[line] == FencedLine.code ||
      fences.lines[line] == FencedLine.nested ||
      fences.indented.contains(line);
  final lines = before.split('\n');
  return isCode(lines.length - 1) ||
      DetailsBlockSyntax.unclosedDepth([
            for (final (index, line) in lines.indexed)
              if (!isCode(index)) line,
          ]) >
          0 ||
      answerParts(before).last.kind == AnswerPartKind.thinking;
}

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
