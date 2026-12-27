import 'dart:convert';

import 'package:collection/collection.dart';
import 'package:parchment/parchment.dart';

import 'note_document_codec.dart';

/// How an editor that was given [markdown] writes it back.
String rewrittenNoteText(String markdown) =>
    markdownFromDocument(documentFromMarkdown(markdown));

/// [mine], what the editor writes for a page it was given as [source], with
/// each line that was not edited as it stands in [source], and what stands
/// between the lines.
///
/// The editor's document is a list of lines. It holds no table, no code
/// language and no level of a nested list, and its Markdown parts all lines
/// with blank ones, so writing it whole would lose them all to one letter typed
/// elsewhere. A line that was edited keeps what stood before its words, and a
/// new one between two that stand right under each other joins them.
///
/// [rewritten] is how the editor writes what it was given. Where the result
/// would be read as another document than [mine], that is [mine] itself.
String keepNoteText({
  required String source,
  required String mine,
  String Function(String markdown) rewritten = rewrittenNoteText,
}) {
  final editor = _last = _Editor(rewritten, _last);
  final old = _NoteLines.read(source, editor);
  final now = _NoteLines.read(mine, editor);
  final keys = old?.keysAfter(editor);
  if (old == null || now == null || keys == null) return mine;
  var kept = _Merge(old, keys, now).run();
  // The editor ends what it writes with a line break. A text without one has
  // been given its end.
  if (!mine.endsWith('\n')) kept = kept.trimRight();
  final read = _NoteLines.read(kept, editor);
  return read != null && _same(read, now, editor) ? kept : mine;
}

/// The pieces of a note's text as they were read, by whether an editor wrote
/// them back first.
typedef NoteTextPieces = Map<(String, bool), List<(String, String)>>;

/// Reads ahead, on a worker, what the first save of a page reads: the page's
/// text as it is stored, and as the editor writes it.
NoteTextPieces noteTextPieces((String stored, String mine) page) {
  final editor = _Editor(rewrittenNoteText, null);
  _NoteLines.read(page.$1, editor)?.keysAfter(editor);
  _NoteLines.read(page.$2, editor)?.keysAfter(editor);
  return editor._pieces;
}

/// Keeps [pieces] for the next [keepNoteText].
void rememberNoteTextPieces(NoteTextPieces pieces) {
  final before = _last?.rewritten == rewrittenNoteText ? _last?._pieces : null;
  _last = _Editor(rewrittenNoteText, null)
    .._pieces.addAll({...?before, ...pieces});
}

/// Whether an editor shows [a] and [b] as the same document.
bool sameNoteText(
  String a,
  String b, {
  String Function(String markdown) rewritten = rewrittenNoteText,
}) {
  final editor = _Editor(rewritten, _last);
  final one = _NoteLines.read(a, editor);
  final other = _NoteLines.read(b, editor);
  if (one == null || other == null) return rewritten(a) == rewritten(b);
  return _same(one, other, editor);
}

/// Whether [a] and [b] are the same lines, as they stand or once an editor
/// was given either or both.
bool _same(_NoteLines a, _NoteLines b, _Editor editor) {
  const same = ListEquality<String>();
  final (one, other) = (a.keys, b.keys);
  if (same.equals(one, other)) return true;
  final after = a.keysAfter(editor);
  if (same.equals(after, other)) return true;
  final others = b.keysAfter(editor);
  return others != null &&
      (same.equals(one, others) || same.equals(after, others));
}

/// The one before, as a note is saved again and again while it is written.
_Editor? _last;

/// What an editor makes of a piece of text. Two states of a note share most of
/// their pieces, so each is read once.
final class _Editor {
  _Editor(this.rewritten, _Editor? before)
    : _known = before?.rewritten == rewritten ? before!._pieces : const {};

  final String Function(String markdown) rewritten;
  final NoteTextPieces _known;
  final NoteTextPieces _pieces = {};

  List<(String, String)> read(String piece) =>
      _pieces[(piece, false)] ??= _known[(piece, false)] ?? _lines(piece);

  /// Its lines once the editor wrote them back.
  List<(String, String)> after(String piece) => _pieces[(piece, true)] ??=
      _known[(piece, true)] ?? _lines(rewritten(piece));

  List<(String, String)> _lines(String piece) {
    final lines = _documentLines(documentFromMarkdown(piece));
    return piece.startsWith('$_before\n') ? lines.sublist(1) : lines;
  }
}

/// A line put before a piece that does not begin its text: a character that
/// stands for nothing.
const _before = '\u{E000}';

/// One line of the document, and the line of the text it is read from.
final class _NoteLine {
  const _NoteLine({
    required this.text,
    required this.at,
    required this.key,
    required this.style,
  });

  final String text;

  /// Its number in the text.
  final int at;

  /// The same for two lines that hold and look the same.
  final String key;

  /// What kind of line it is: a list's item, a heading, a paragraph (empty).
  final String style;

  bool get isCode => style.contains('"block":"code"');
  bool get isParagraph => style.isEmpty;

  /// What stands before the words: `  - `, `> `, `3. `.
  String get start => _startOf(text, style);
}

/// What stands before the words of [line], which reads as [style].
String _startOf(String line, String style) {
  var end = _quote.matchAsPrefix(line)?.end ?? 0;
  if (style.contains('"block":"code"')) return line.substring(0, end);
  if (style.contains('"block"')) {
    end = _item.matchAsPrefix(line, end)?.end ?? end;
  }
  if (style.contains('"heading"')) {
    end = _heading.matchAsPrefix(line, end)?.end ?? end;
  }
  return line.substring(0, end);
}

final _quote = RegExp(r'> *');
final _item = RegExp(r' *(?:- +\[[ xX]\] +|[-*+] +|\d+[.)] +)');
final _heading = RegExp(r'#+ *');
final _fence = RegExp(r'(?:> *)? *```');
final _number = RegExp(r'\d+');

final class _NoteLines {
  const _NoteLines(this.source, this.lines, this._pieces);

  final List<String> source;
  final List<_NoteLine> lines;

  /// The text in pieces that read the same alone, and how many lines each has.
  final List<(String, int)> _pieces;

  List<String> get keys => [for (final line in lines) line.key];

  /// The least lines of a piece that ends with a blank one; another is three
  /// times as long. The document's codec takes four times as long for twice
  /// the text, and two states of a note mostly part at the same places.
  static const int _pieceLines = 8;

  /// Each line's key once an editor was given it and wrote it back, or null
  /// where that makes other lines of them.
  List<String>? keysAfter(_Editor editor) {
    final keys = <String>[];
    for (final (piece, count) in _pieces) {
      final after = editor.after(piece);
      if (after.length != count) return null;
      keys.addAll([for (final (key, _) in after) key]);
    }
    return keys;
  }

  /// The lines of [markdown] as the editor's document has them, or null where
  /// they can't be told from the text.
  static _NoteLines? read(String markdown, _Editor editor) {
    final source = markdown.split('\n');
    // As the document's codec reads it: line by line, a blank one being none.
    final places = <int>[];
    final cuts = <int>[0];
    var code = false;
    var begun = false;
    for (final (at, line) in source.indexed) {
      if (_fence.matchAsPrefix(line) != null) {
        code = !code;
        continue;
      }
      final words = line.length > (_quote.matchAsPrefix(line)?.end ?? 0);
      if (!code &&
          begun &&
          at - cuts.last >=
              (source[at - 1].isEmpty ? _pieceLines : 3 * _pieceLines)) {
        cuts.add(at);
      }
      if (code || words || places.isEmpty) places.add(at);
      begun |= line.trim().isNotEmpty;
    }
    final lines = <_NoteLine>[];
    final pieces = <(String, int)>[];
    for (final (index, from) in cuts.indexed) {
      final to = index + 1 < cuts.length ? cuts[index + 1] : source.length;
      // A text's start is read in its own way, which only the first one has.
      final piece = [
        if (index > 0) ...[_before, ''],
        ...source.sublist(from, to),
      ].join('\n');
      final read = editor.read(piece);
      pieces.add((piece, read.length));
      if (lines.length + read.length > places.length) return null;
      for (final (key, style) in read) {
        final at = places[lines.length];
        lines.add(_NoteLine(text: source[at], at: at, key: key, style: style));
      }
    }
    return lines.length == places.length
        ? _NoteLines(source, lines, pieces)
        : null;
  }

  /// What stands between line [index] and the next, or after the last.
  String after(int index) {
    final from = index < 0 ? -1 : lines[index].at;
    if (index + 1 == lines.length) {
      final rest = source.sublist(from + 1);
      return rest.isEmpty ? '' : '\n${rest.join('\n')}';
    }
    final to = lines[index + 1].at;
    final between = source.sublist(from + 1, to);
    if (index < 0) return between.map((line) => '$line\n').join();
    return '\n${between.map((line) => '$line\n').join()}';
  }
}

/// Each line of [document]: its key and its style.
List<(String, String)> _documentLines(ParchmentDocument document) {
  final lines = <(String, String)>[];
  var spans = <Object?>[];
  for (final operation in document.toDelta().toList()) {
    final data = operation.data;
    final style = operation.attributes;
    final parts = data is String ? data.split('\n') : [jsonEncode(data)];
    for (final (index, part) in parts.indexed) {
      if (index > 0) {
        final own = style == null || style.isEmpty
            ? ''
            : jsonEncode(
                Map.fromEntries(
                  style.entries.toList()
                    ..sort((a, b) => a.key.compareTo(b.key)),
                ),
              );
        lines.add((jsonEncode([spans, own]), own));
        spans = <Object?>[];
      }
      if (part.isEmpty) continue;
      spans.add([part, if (style != null && style.isNotEmpty) style]);
    }
  }
  return lines;
}

/// A line of the result, with the old line it is or was.
typedef _Placed = ({_NoteLine line, int? old, String text});

final class _Merge {
  _Merge(this.old, this.keys, this.now);

  final _NoteLines old;
  final List<String> keys;
  final _NoteLines now;

  String run() {
    final placed = _placed();
    if (placed.isEmpty) return '';
    final out = StringBuffer();
    final first = placed.first;
    if (first.old == 0 && first.line.isCode == old.lines.first.isCode) {
      out.write(old.after(-1));
    } else if (first.line.isCode) {
      out.write('```\n');
    }
    for (var index = 0; index < placed.length; index++) {
      out.write(placed[index].text);
      if (index + 1 < placed.length) out.write(_between(placed, index));
    }
    final last = placed.last;
    if (last.old == old.lines.length - 1 &&
        last.line.isCode == old.lines.last.isCode) {
      out.write(old.after(old.lines.length - 1));
    } else {
      if (last.line.isCode) out.write('\n```');
      if (old.source.last.isEmpty) out.write('\n');
    }
    return out.toString();
  }

  /// The lines as they are to be written: an old one as it stood, an edited one
  /// behind what stood before its words, a new one as the editor writes it.
  List<_Placed> _placed() {
    final from = _alignment();
    final gone = <String, List<int>>{};
    final taken = {for (final old in from) ?old};
    for (final (index, key) in keys.indexed) {
      if (!taken.contains(index)) (gone[key] ??= []).add(index);
    }
    final placed = <_Placed>[];
    for (final (index, line) in now.lines.indexed) {
      // Return pressed twice: a paragraph's end, which stands between lines.
      if (index > 0 && line.isParagraph && line.text.isEmpty) continue;
      final at = from[index];
      if (at != null && keys[at] == line.key) {
        placed.add((line: line, old: at, text: old.lines[at].text));
        continue;
      }
      if (at != null && old.lines[at].style == line.style) {
        placed.add((
          line: line,
          old: at,
          text: old.lines[at].start + line.text.substring(line.start.length),
        ));
        continue;
      }
      // One that was only moved.
      if (gone[line.key] case final moved?
          when at == null && moved.isNotEmpty) {
        final text = old.lines[moved.removeAt(0)].text;
        placed.add((line: line, old: null, text: text));
        continue;
      }
      placed.add((
        line: line,
        old: at,
        text: _likeItsNeighbour(line, placed.lastOrNull),
      ));
    }
    return placed;
  }

  /// A new item under one of the same kind begins as that one does.
  String _likeItsNeighbour(_NoteLine line, _Placed? above) {
    if (above == null || line.style.isEmpty || line.isCode) return line.text;
    if (above.line.style != line.style) return line.text;
    final start = _startOf(
      above.text,
      line.style,
    ).replaceFirstMapped(_number, (number) => '${int.parse(number[0]!) + 1}');
    return start + line.text.substring(line.start.length);
  }

  /// For each line of [now], the old one it is or was edited from.
  List<int?> _alignment() {
    final mine = [for (final line in now.lines) line.key];
    final from = List<int?>.filled(mine.length, null);
    var start = 0;
    while (start < keys.length &&
        start < mine.length &&
        keys[start] == mine[start]) {
      from[start] = start++;
    }
    var end = keys.length, mineEnd = mine.length;
    while (end > start &&
        mineEnd > start &&
        keys[end - 1] == mine[mineEnd - 1]) {
      from[--mineEnd] = --end;
    }
    final pairs = _common(
      keys.sublist(start, end),
      mine.sublist(start, mineEnd),
    ).map((pair) => (pair.$1 + start, pair.$2 + start));
    var (at, now_) = (start, start);
    for (final (oldLine, mineLine) in [...pairs, (end, mineEnd)]) {
      // What lies between two lines that stayed was edited, from the top.
      while (at < oldLine && now_ < mineLine) {
        from[now_++] = at++;
      }
      if (mineLine < mineEnd) from[mineLine] = oldLine;
      (at, now_) = (oldLine + 1, mineLine + 1);
    }
    return from;
  }

  /// What to write between line [index] of [placed] and the next.
  String _between(List<_Placed> placed, int index) {
    final (above, below) = (placed[index], placed[index + 1]);
    final parted = _emptyLinesBetween(above.line, below.line);
    final gap = _gap(placed, index);
    if (gap != null && !(parted && gap == '\n')) return gap;
    return switch ((above.line.isCode, below.line.isCode)) {
      (true, true) => '\n',
      (true, false) => '\n```\n\n',
      (false, true) => '\n\n```\n',
      _ =>
        !parted &&
                !above.line.isParagraph &&
                above.line.style == below.line.style
            ? '\n'
            : '\n\n',
    };
  }

  /// Whether the editor has an empty paragraph between the two.
  bool _emptyLinesBetween(_NoteLine above, _NoteLine below) =>
      !above.isCode &&
      now.source
              .sublist(above.at + 1, below.at)
              .where((line) => line.isEmpty)
              .length >
          1;

  /// What stood there before, where that still fits.
  String? _gap(List<_Placed> placed, int index) {
    bool code(int at) => old.lines[at].isCode;
    final (above, below) = (placed[index], placed[index + 1]);
    bool fits(int at) =>
        code(at) == above.line.isCode && code(at + 1) == below.line.isCode;
    final (from, to) = (above.old, below.old);
    if (from != null && to != null) {
      if (to <= from) return null;
      final gaps = [
        for (final at in {from, to - 1})
          if (fits(at)) old.after(at),
      ];
      // Of what stood on both sides of lines that are gone, the wider.
      return gaps.isEmpty
          ? null
          : gaps.reduce((a, b) => a.length >= b.length ? a : b);
    }
    // New lines between two old ones: what stood there goes where the kind of
    // line changes, or after them.
    var first = index, last = index + 1;
    while (first >= 0 && placed[first].old == null) {
      first--;
    }
    while (last < placed.length && placed[last].old == null) {
      last++;
    }
    if (first < 0 || last == placed.length) return null;
    final at = placed[first].old!;
    if (placed[last].old != at + 1) return null;
    final gap = old.after(at);
    final paragraphs = placed
        .sublist(first, last + 1)
        .every((line) => line.line.isParagraph);
    if (gap == '\n' && paragraphs) return '\n';
    final joins = to == at + 1
        ? above.line.style == placed[first].line.style ||
              above.line.isCode && code(at)
        : from == at &&
              below.line.isCode == placed[last].line.isCode &&
              below.line.isCode != code(at);
    return joins && fits(at) ? gap : null;
  }
}

/// The longest run of lines both have, as pairs of their places.
List<(int, int)> _common(List<String> a, List<String> b) {
  if (a.isEmpty || b.isEmpty) return const [];
  // Too much was changed to compare line by line: pasted over, say.
  if (a.length * b.length > 4000000) return const [];
  final width = b.length + 1;
  final longest = List<int>.filled((a.length + 1) * width, 0);
  for (var i = a.length - 1; i >= 0; i--) {
    for (var j = b.length - 1; j >= 0; j--) {
      longest[i * width + j] = a[i] == b[j]
          ? longest[(i + 1) * width + j + 1] + 1
          : longest[(i + 1) * width + j] >= longest[i * width + j + 1]
          ? longest[(i + 1) * width + j]
          : longest[i * width + j + 1];
    }
  }
  final pairs = <(int, int)>[];
  var (i, j) = (0, 0);
  while (i < a.length && j < b.length) {
    if (a[i] == b[j]) {
      pairs.add((i++, j++));
    } else if (longest[(i + 1) * width + j] >= longest[i * width + j + 1]) {
      i++;
    } else {
      j++;
    }
  }
  return pairs;
}
