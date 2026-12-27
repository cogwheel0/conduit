import 'dart:math' show max;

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

const _questions = {'choice', 'multiselect', 'confirm'};
const _names = {..._questions, 'preview'};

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

String _readable(String text, {required bool open}) {
  final lines = [
    for (final match in _line.allMatches(text))
      if (_words(match[1]!, match[2]!) case final words?) (match, words),
  ];
  final begun = open ? _beginsLine(text) : null;
  if (lines.isEmpty && begun == null) return text;
  final inCode = offsetsInCode(text, [
    for (final (match, _) in lines) match.start,
    ?begun,
  ]);
  final out = <String>[];
  var from = 0;
  for (final (match, words) in lines) {
    if (inCode.contains(match.start)) continue;
    final lineStart = max(
      from,
      match.start == 0 ? 0 : text.lastIndexOf('\n', match.start - 1) + 1,
    );
    final before = text.substring(lineStart, match.start);
    // The bars of its options would be a table's cells.
    if (before.contains('|')) continue;
    final lead = lineStart == from && from > 0
        ? ''
        : _lead.stringMatch(before)!;
    final own = before.substring(lead.length);
    final mark = _listMark.hasMatch(own) ? own : '';
    final inner = '$lead${' ' * mark.length}';
    out.add(text.substring(from, lineStart));
    if (own.trim().isEmpty || mark.isNotEmpty) {
      if (mark.isEmpty && _inParagraph(out)) out.add('${lead.trimRight()}\n');
      out.add('$lead$mark');
    } else {
      out.add('${before.trimRight()}\n${lead.trimRight()}\n$lead');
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
    final indent = gap.contains('\n')
        ? gap.substring(gap.lastIndexOf('\n') + 1)
        : lead;
    out.add('\n${lead.trimRight()}\n$indent');
    from += gap.length;
  }
  final end = begun == null || inCode.contains(begun) ? text.length : begun;
  if (end > from) out.add(text.substring(from, end));
  return out.join();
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

/// The lines a line's [name] and [body] read as, or null to leave it.
List<String>? _words(String name, String body) {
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
  attributes
    ..remove('id')
    ..remove(name == 'preview' ? 'height' : 'danger');
  if (name == 'preview') {
    final file = attributes.remove('file')?.split(RegExp(r'[/\\]')).last ?? '';
    return file.isEmpty || attributes.isNotEmpty ? null : [_code(file)];
  }
  final title = attributes.remove('title') ?? '';
  final description = attributes.remove('description') ?? '';
  final options = name == 'confirm'
      ? const <String>[]
      : [
          for (final option in (attributes.remove('options') ?? '').split('|'))
            if (_label(option) case final label when label.isNotEmpty) label,
        ];
  if (title.isEmpty || attributes.isNotEmpty) return null;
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

String _code(String value) {
  var longest = 0;
  for (final run in RegExp('`+').allMatches(value)) {
    longest = max(longest, run[0]!.length);
  }
  final fence = '`' * (longest + 1);
  final pad = longest > 0 ? ' ' : '';
  return '$fence$pad$value$pad$fence';
}
