import 'package:markdown/markdown.dart' as md;

import 'linear_inline_syntaxes.dart' show conduitGitHubWebExtensionSet;
import 'reference_definitions.dart';

/// [text], whose code is put away, without the reference definitions that the
/// chat doesn't show: those it takes out line by line ([atMargin], by
/// [definitionsToHide]), and of what is left those that `package:markdown`
/// reads.
///
/// Still [growing], it ends before what may become one: that is never said and
/// then hidden.
String withoutDefinitions(
  String text, {
  required RegExp atMargin,
  required bool growing,
}) {
  if (growing) {
    final last = _unfinished.firstMatch(text);
    if (last != null) {
      final before = _without(text.substring(0, last.start), atMargin);
      if (_marker.hasMatch(last[0]!) ||
          _contained.matchAsPrefix(last[0]!) != null ||
          !continuesParagraph(before, before.length)) {
        return before;
      }
    }
  }
  return _without(text, atMargin);
}

String _without(String text, RegExp atMargin) {
  if (!text.contains(']:')) return text;
  final left = _cut(text, [
    for (final line in definitionsToHide(text, atMargin.allMatches(text)))
      (line.start, line.end),
  ]);
  return _cut(left, _read(left));
}

String _cut(String text, List<(int, int)> parts) {
  if (parts.isEmpty) return text;
  final kept = StringBuffer();
  var from = 0;
  for (final (start, end) in parts) {
    kept.write(text.substring(from, start));
    from = end;
  }
  kept.write(text.substring(from));
  return kept.toString();
}

/// Where the definitions stand that the parser finds in [text]. Each line that
/// looks like one has its number in its name, and that name is looked for among
/// the names the parser knows, so no rule about blocks is written again here.
List<(int, int)> _read(String text) {
  final lines = _definition.allMatches(text).toList();
  if (lines.isEmpty) return const [];
  final marked = StringBuffer();
  var from = 0;
  for (final (index, line) in lines.indexed) {
    final name = line.start + line[1]!.length;
    marked
      ..write(text.substring(from, name))
      ..write('$_mark$index$_mark');
    from = name;
  }
  marked.write(text.substring(from));
  // A block of code put away ends a paragraph, as a heading does.
  final source = marked.toString().replaceAll(_blockPutAway, '# x');
  final document = md.Document(extensionSet: conduitGitHubWebExtensionSet);
  try {
    md.BlockParser(
      source.split('\n').map(md.Line.new).toList(),
      document,
    ).parseLines();
  } catch (_) {
    // It fails on some broken ones: what it found by then counts.
  }
  final titled = <int, bool>{
    for (final MapEntry(:key, :value) in document.linkReferences.entries)
      if (_number.firstMatch(key) case final number?)
        int.parse(number[1]!): value.title != null,
  };
  return [
    for (final (index, line) in lines.indexed)
      if (titled[index] case final title?)
        (
          line.start,
          title
              ? line.end
              // What looked like its title is text.
              : line.start + line[1]!.length + line[2]!.length,
        ),
  ];
}

const _mark = '\uE0FF';
final _number = RegExp('$_mark(\\d+)$_mark');
final _blockPutAway = RegExp('\u0000[^\u0000\\n]*\u0001\u0000');

/// The start of a line in a quote or a list.
const _containers = r'(?: {0,3}(?:(?:>|(?:[-*+]|\d{1,9}[.)])[ \t])[ \t]*)+)?';
final _contained = RegExp(r'[ \t]*(?:>|(?:[-*+]|\d{1,9}[.)])[ \t])');

/// A blank, or the next line, which may be in a quote.
const _gap = r'(?:[ \t]+|[ \t]*\n[ \t>]*(?![ \t>]*\n))';

/// A line that looks like a definition: up to the end of its name, up to the
/// end of its address, and what may be its title.
final _definition = RegExp(
  '^($_containers {0,3}\\[(?:[^\\]\\\\\\n]|\\\\.)+)'
  '(\\]:$_gap?(?:<[^>\\n]*>|[^\\s<]\\S*))'
  '(?:$_gap(?:"(?:[^"\\\\]|\\\\.)*"|\'(?:[^\'\\\\]|\\\\.)*\'|'
  '\\((?:[^()\\\\]|\\\\.)*\\)))?[ \\t]*\$',
  multiLine: true,
);

/// The same at the end of a text, where it may not be all there yet.
final _unfinished = RegExp(
  '^$_containers {0,3}\\[(?:(?:[^\\]\\\\\\n]|\\\\.)*|'
  '(?:[^\\]\\\\\\n]|\\\\.)+\\](?::$_gap?(?:<[^>\\n]*|(?:<[^>\\n]*>|[^\\s<]\\S*)?'
  '(?:$_gap(?:"(?:[^"\\\\\\n]|\\\\.|$_inTitle)*"?|'
  '\'(?:[^\'\\\\\\n]|\\\\.|$_inTitle)*\'?|'
  '\\((?:[^()\\\\\\n]|\\\\.|$_inTitle)*\\)?)?)?[ \\t]*))?)(?![\\s\\S])',
  multiLine: true,
);

/// A line's end in a title, which ends with its paragraph.
const _inTitle = r'\n(?![ \t]*\n)';
final _marker = RegExp(r'\]:[ \t]*#?[ \t]*$');
