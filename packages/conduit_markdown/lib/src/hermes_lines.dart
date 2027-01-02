import 'dart:math' show max, min;

import 'answer_parts.dart' show AnswerPartKind, answerParts;
import 'markdown_code_regions.dart' show offsetsInCode;

/// The longest text between a line's braces, as in Hermes Desktop
/// (`transcript-directives.ts`, `DIRECTIVE_BODY_MAX`).
const _longest = 2048;

// A name is one only where a word starts, so `std::vector` is none, or right
// behind another such line.
final _line = RegExp(
  '(?<=^|[\\s}])::([a-z][a-z0-9-]{0,63})\\{([^{}]{0,$_longest})\\}',
);
final _attribute = RegExp(
  r'''\s*([a-z][\w-]{0,63})=(?:"([^"]*)"|'([^']*)')(?=\s|$)''',
  caseSensitive: false,
);

/// Where a line begins, and its braces: none in its quoted words count, but
/// where quotes and braces don't pair up.
final _opens = RegExp(r'(?<=^|[\s}])::[a-z][a-z0-9-]{0,63}(?=\{)');
final _quoted = RegExp(
  """\\{(?:[^{}"']|"[^"]{0,$_longest}"|'[^']{0,$_longest}')*\\}""",
);
final _bare = RegExp(r'\{[^{}]*\}');

/// A line that has begun at the end of a text and is not closed.
final _begun = RegExp(
  '(?<=^|[\\s}]):(?::(?:([a-z][a-z0-9-]{0,63})(\\{[^{}]{0,$_longest})?)?)?\$',
);
final _blankLine = RegExp(r'\n[ \t]*\n');
final _spaces = RegExp(r'\s+');
final _gap = RegExp(r'\s*');

/// What stands before a line's words and before each line made of it: the
/// space and the marks of a quote.
final _lead = RegExp(r'^[ \t>]*');
final _listMark = RegExp(r'^(?:[-*+]|\d{1,9}[.)])[ \t]+$');

/// What makes a block of its own, or a link's definition, at the start of a
/// line.
final _opensBlock = RegExp(
  r'(?:\d{1,9}[.)]|#{1,6}|[*+-])(?:\s|$)|>|~~~|```|<[a-z/!?]|\[[^\]\n]+\]:|'
  r'([-*_])(?:[ \t]*\1){2,}[ \t]*$',
  caseSensitive: false,
  multiLine: true,
);

/// Before words, it keeps them from standing at the start of their line. A
/// backslash would show in a notification, and covers one sign of a run.
const _unseen = '\u200B';

const _questions = {'choice', 'multiselect', 'confirm'};
const _names = {..._questions, 'preview'};

/// The lines that ask, with those this can't read.
const _asking = {..._questions, 'form', 'ask'};

/// [text], an answer of Hermes's, with the lines it writes for the widgets of
/// its own desktop app (`::choice{title="…" options="A|B"}`) as Markdown to
/// read: a question with its answers as a list, and the name of the file a
/// `::preview` draws.
///
/// Only a line whose every attribute is known is changed, so that none goes
/// unseen; any other, and one in code or in the model's thinking, stays as it
/// was written. While the answer is [streaming], a line that has begun is left
/// out until it is whole.
String readableHermesLines(String text, {bool streaming = false}) {
  if (!text.contains('::') && !(streaming && text.endsWith(':'))) return text;
  final parts = answerParts(text);
  return [
    for (final (index, part) in parts.indexed)
      part.kind == AnswerPartKind.text
          ? _readable(part.source, open: streaming && index == parts.length - 1)
          : part.source,
  ].join();
}

/// A question Hermes asks with a `::choice`, a `::multiselect`, which takes
/// [several] answers, or a `::confirm`. Without [options], it is answered with a
/// yes or a no; [danger], a yes does harm.
typedef HermesLineQuestion = ({
  List<String> options,
  bool danger,
  bool several,
});

/// The question [text], a finished answer of Hermes's, asks with one of its
/// lines; null where it asks none, or more than one, or in a way that
/// [readableHermesLines] leaves as it was written.
HermesLineQuestion? hermesLineQuestion(String text) {
  if (!text.contains('::')) return null;
  HermesLineQuestion? question;
  for (final part in answerParts(text)) {
    if (part.kind != AnswerPartKind.text) continue;
    final source = part.source;
    final opens = _opensOf(source);
    for (final line in opens) {
      if (!_asking.contains(line[0]!.substring(2))) continue;
      final match = _line.matchAsPrefix(source, line.start);
      if (question != null ||
          match == null ||
          !_standsAlone(source, opens, match)) {
        return null;
      }
      question = switch (_read(match[1]!, match[2]!)) {
        final read? when match[1] == 'confirm' || read.options.isNotEmpty => (
          options: read.options,
          danger: read.danger,
          several: match[1] == 'multiselect',
        ),
        _ => null,
      };
      if (question == null) return null;
    }
  }
  return question;
}

/// Whether [text], a finished answer of Hermes's, ends with a line that asks
/// something, also one that [hermesLineQuestion] has no answers for.
bool endsWithHermesQuestion(String text) {
  if (!text.contains('::')) return false;
  final last = answerParts(
    text,
  ).where((part) => part.source.trim().isNotEmpty).lastOrNull;
  if (last == null || last.kind != AnswerPartKind.text) return false;
  final source = last.source.trimRight();
  final line = _line
      .allMatches(source)
      .where((match) => match.end == source.length)
      .firstOrNull;
  if (line == null || !_asking.contains(line[1])) return false;
  final opens = _opensOf(source);
  return opens.any((open) => open.start == line.start) &&
      _standsAlone(source, opens, line);
}

/// Where the lines of [text] begin, but for those in code.
List<RegExpMatch> _opensOf(String text) {
  final opens = _opens.allMatches(text).toList();
  final inCode = offsetsInCode(text, [for (final line in opens) line.start]);
  return opens..removeWhere((line) => inCode.contains(line.start));
}

/// Whether [line] can ask: it is not in a table's row, nor in the words of another
/// of the lines that begin at [opens].
bool _standsAlone(String text, List<RegExpMatch> opens, Match line) =>
    !_inTable(text, line) && !_insideAnother(text, opens, line.start);

/// Whether the line of [text] that [match] is on is a table's row.
bool _inTable(String text, Match match) {
  final row = match.start == 0
      ? 0
      : text.lastIndexOf('\n', match.start - 1) + 1;
  final next = text.indexOf('\n', match.end);
  return text
      .substring(row, next < 0 ? text.length : next)
      .replaceAll(_line, '')
      .contains('|');
}

String _readable(String text, {required bool open}) {
  final known = [
    for (final match in _line.allMatches(text))
      if (_words(match[1]!, match[2]!) case final words?) (match, words),
  ];
  final last = open ? _beginsLine(text) : null;
  if (known.isEmpty && last == null) return text;
  final opens = _opens.allMatches(text).toList();
  final inCode = offsetsInCode(text, [
    for (final line in opens) line.start,
    if (last != null && (opens.isEmpty || opens.last.start < last)) last,
  ]);
  // One in code is no line: nothing stands in it.
  opens.removeWhere((line) => inCode.contains(line.start));
  known.removeWhere((line) => inCode.contains(line.$1.start));
  final lines = _outermost(text, opens, known);
  final begun = switch (last) {
    final at? when !inCode.contains(at) && !_insideAnother(text, opens, at) =>
      at,
    _ => null,
  };
  if (lines.isEmpty && begun == null) return text;
  final out = <String>[];
  var from = 0;
  // What stands before [from] on its line, when that is written already.
  var written = '';
  var (seen, inTable) = (-1, false);
  for (final (match, words) in lines) {
    final row = match.start == 0
        ? 0
        : text.lastIndexOf('\n', match.start - 1) + 1;
    if (row != seen) {
      (seen, inTable) = (row, _inTable(text, match));
    }
    // In a table's row it would end the table, or its bars be more cells.
    if (inTable) continue;
    final lineStart = max(from, row);
    final before = text.substring(lineStart, match.start);
    final lead = from > row ? '' : _lead.stringMatch(before)!;
    final own = before.substring(lead.length);
    final mark = _listMark.hasMatch(own) ? own : '';
    final inner = '${from > row ? written : lead}${' ' * mark.length}';
    out.add(text.substring(from, lineStart));
    if (own.trim().isEmpty || mark.isNotEmpty) {
      if (mark.isEmpty && _inParagraph(out)) out.add('${inner.trimRight()}\n');
      out.add('$lead$mark');
    } else {
      out.add('${before.trimRight()}\n${inner.trimRight()}\n$inner');
    }
    out.add(
      [
        for (final (index, word) in words.indexed)
          if (index == 0) word else '$inner$word'.trimRight(),
      ].join('\n'),
    );
    from = match.end;
    // What follows is a paragraph of its own, and no part of the list.
    final gap = _gap.matchAsPrefix(text, from)![0]!;
    if (from + gap.length >= (begun ?? text.length)) continue;
    if (_blankLine.hasMatch(gap)) continue;
    written = gap.contains('\n')
        ? gap.substring(gap.lastIndexOf('\n') + 1)
        : inner;
    out.add('\n${inner.trimRight()}\n$written');
    from += gap.length;
    // Words that went on in its line are no fence, heading or list now that
    // they begin one.
    if (!gap.contains('\n')) {
      if (_opensBlock.matchAsPrefix(text, from) != null) out.add(_unseen);
    }
  }
  final end = begun ?? text.length;
  if (end > from) out.add(text.substring(from, end));
  return out.join();
}

/// The [lines] of [text] that stand in no other: what does is a part of that
/// one, which reaches to where its paragraph ends if it isn't closed.
List<(RegExpMatch, List<String>)> _outermost(
  String text,
  List<RegExpMatch> begins,
  List<(RegExpMatch, List<String>)> lines,
) {
  if (lines.isEmpty) return lines;
  final opens = begins.iterator;
  var more = opens.moveNext();
  var end = 0;
  return [
    for (final line in lines)
      if (() {
        while (more && opens.current.start < line.$1.start) {
          end = max(end, _endOf(text, opens.current.end));
          more = opens.moveNext();
        }
        return end <= line.$1.start;
      }())
        line,
  ];
}

/// Whether what begins at [at] stands in a line of [text] that began before,
/// one of [opens].
bool _insideAnother(String text, List<RegExpMatch> opens, int at) => opens
    .takeWhile((line) => line.start < at)
    .any((line) => _endOf(text, line.end) > at);

/// Where the line of [text] whose braces open at [at] ends.
int _endOf(String text, int at) {
  final whole = _quoted.matchAsPrefix(text, at);
  if (whole != null && !_blankLine.hasMatch(whole[0]!)) return whole.end;
  var rest = text.substring(at, min(text.length, at + _longest + 2));
  final blank = rest.indexOf(_blankLine);
  if (blank >= 0) rest = rest.substring(0, blank);
  return at +
      (_bare.matchAsPrefix(rest)?.end ?? _balanced(rest) ?? rest.length);
}

/// Where the braces [text] begins with are closed, or null.
int? _balanced(String text) {
  var depth = 0;
  for (final brace in RegExp('[{}]').allMatches(text)) {
    depth += brace[0] == '{' ? 1 : -1;
    if (depth == 0) return brace.end;
  }
  return null;
}

/// Whether the line before the one [out] has come to holds words.
bool _inParagraph(List<String> out) {
  var line = '';
  for (final piece in out.reversed) {
    line = piece + line;
    if (line.length > 1 && line.lastIndexOf('\n', line.length - 2) >= 0) break;
  }
  if (!line.endsWith('\n')) return false;
  final start = line.length < 2
      ? 0
      : line.lastIndexOf('\n', line.length - 2) + 1;
  return line.substring(start).replaceAll('>', '').trim().isNotEmpty;
}

/// Where at the end of [text] a line has begun that may still become one this
/// changes.
int? _beginsLine(String text) {
  final match = _begun.firstMatch(
    text.substring(max(0, text.length - _longest - 80)),
  );
  if (match == null) return null;
  final name = match[1] ?? '';
  final body = match[2];
  final possible = body == null
      ? _names.any((known) => known.startsWith(name))
      : _names.contains(name) && !_blankLine.hasMatch(body);
  return possible ? text.length - match[0]!.length : null;
}

/// What a line's [name] and [body] say, or null to leave it. A `::preview` has
/// the name of its file for a title.
({String title, String description, List<String> options, bool danger})? _read(
  String name,
  String body,
) {
  if (!_names.contains(name) || _blankLine.hasMatch(body)) return null;
  final attributes = <String, String>{};
  var at = 0;
  while (at < body.length) {
    final match = _attribute.matchAsPrefix(body, at);
    if (match == null) {
      if (body.substring(at).trim().isNotEmpty) return null;
      break;
    }
    attributes[match[1]!.toLowerCase()] = (match[2] ?? match[3]!)
        .replaceAll(_spaces, ' ')
        .trim();
    at = match.end;
  }
  // Neither says anything to a reader.
  attributes.remove('id');
  final aside = attributes.remove(name == 'preview' ? 'height' : 'danger');
  final title = name == 'preview'
      ? attributes.remove('file')?.split(RegExp(r'[/\\]')).last ?? ''
      : attributes.remove('title') ?? '';
  final description = name == 'preview'
      ? ''
      : attributes.remove('description') ?? '';
  final options = name == 'confirm' || name == 'preview'
      ? const <String>[]
      : [
          for (final option in (attributes.remove('options') ?? '').split('|'))
            if (_label(option) case final label when label.isNotEmpty) label,
        ];
  if (title.isEmpty || attributes.isNotEmpty) return null;
  return (
    title: title,
    description: description,
    options: options,
    danger: name != 'preview' && aside?.toLowerCase() == 'true',
  );
}

/// The lines a line's [name] and [body] read as, or null to leave it.
List<String>? _words(String name, String body) {
  final read = _read(name, body);
  if (read == null) return null;
  final (:title, :description, :options, danger: _) = read;
  if (name == 'preview') {
    return [title.contains('`') ? _plain(title) : '`$title`'];
  }
  return [
    '**${_plain(title)}**',
    if (description.isNotEmpty) ...['', _plain(description)],
    if (options.isNotEmpty) '',
    for (final option in options) '- ${_plain(option)}',
  ];
}

/// `Claude=claude` shows "Claude" and answers "claude".
String _label(String option) {
  final at = option.lastIndexOf('=');
  final label = (at < 0 ? option : option.substring(0, at)).trim();
  return label.isEmpty ? option.trim() : label;
}

final _markup = RegExp(
  r'[\\`*\[\]<~$]|(?<![\p{L}\p{N}])_|_(?![\p{L}\p{N}])',
  unicode: true,
);
final _blockMark = RegExp(r'^(?:[#>+-](?=\s|$)|\d{1,9}[.)](?=\s|$))');

/// [value] as Markdown that reads as [value].
String _plain(String value) => value
    .replaceAllMapped(_markup, (match) => '\\${match[0]}')
    .replaceFirstMapped(_blockMark, (match) {
      final mark = match[0]!;
      return '${mark.substring(0, mark.length - 1)}\\${mark[mark.length - 1]}';
    });
