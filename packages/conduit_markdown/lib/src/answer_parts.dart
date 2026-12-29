import 'package:html_unescape/html_unescape.dart';

import 'markdown_code_regions.dart' show offsetsInCode;
import 'pictures_by_name.dart' show picturesByName;
import 'reasoning_parser.dart' show defaultReasoningTagPairs;
import 'semantic_details.dart' show semanticDetailsAt;

/// What an [AnswerPart] is.
enum AnswerPartKind {
  /// The answer's own words.
  text,

  /// What the model wrote before or between them.
  thinking,

  /// A tool it used.
  tool,

  /// Code it ran, and what came of it.
  code,
}

/// One stretch of a stored answer.
final class AnswerPart {
  const AnswerPart(this.kind, this.source, {this.title = '', this.body = ''});

  final AnswerPartKind kind;

  /// The stretch as it is stored.
  final String source;

  /// The section's closed label ("Thought for 3 seconds"), or the tool's
  /// name, as plain text; empty when it has none, and for [AnswerPartKind.text].
  final String title;

  /// What the section holds, as plain text; empty for a tool, whose arguments
  /// and result are not for reading, and for [AnswerPartKind.text]. Thinking
  /// is without the tools and code that a server left inside it.
  final String body;
}

const _kinds = {
  'reasoning': AnswerPartKind.thinking,
  'tool_calls': AnswerPartKind.tool,
  'openai_builtin_tool': AnswerPartKind.tool,
  'code_interpreter': AnswerPartKind.code,
};

final _unescape = HtmlUnescape();
final _summary = RegExp(
  r'^\s*<summary>([\s\S]*?)</summary>',
  caseSensitive: false,
);
final _detailsTag = RegExp(
  r'<details(?=[\s/>])|(</details\s*>)',
  caseSensitive: false,
);

/// What may open a section: a `<details` tag, or one of the tags a model puts
/// around its thinking, by the list the transcript's own parser has.
final _opener = RegExp(
  [
    r'(?<details><details(?=[\s/>]))',
    for (final (index, (open, _)) in defaultReasoningTagPairs.indexed)
      '(?<tag$index>${_openerSource(open)})',
  ].join('|'),
  caseSensitive: false,
);

final _closers = [
  for (final (_, close) in defaultReasoningTagPairs)
    RegExp(RegExp.escape(close), caseSensitive: false),
];

String _openerSource(String tag) => RegExp(r'^<\w+>$').hasMatch(tag)
    ? '${tag.substring(0, tag.length - 1)}(?:\\s[^>]*)?>'
    : RegExp.escape(tag);

/// [content], an answer as stored, cut into its words, its thinking, the
/// tools it used and the code it ran, in order; joined, the sources are
/// [content] exactly. A tag shown in code is text, and a section that was cut
/// off goes on to the end.
List<AnswerPart> answerParts(String content) => _cut(content).toList();

/// Whether [content], an answer as stored, has thinking to read.
bool hasThinking(String content) => _cut(content).any(
  (part) =>
      part.kind == AnswerPartKind.thinking && readableThinking(part).isNotEmpty,
);

/// What there is to read in a [part] that is thinking: its pictures by name,
/// and without the references the chat hides.
String readableThinking(AnswerPart part) =>
    picturesByName(part.body, hidesUnused: true).trim();

/// With [inThinking], [content] is thinking, and only its tools and code are
/// cut out.
Iterable<AnswerPart> _cut(String content, {bool inThinking = false}) sync* {
  bool opens(RegExpMatch match) {
    if (match.namedGroup('details') == null) return !inThinking;
    final kind = _kinds[semanticDetailsAt(content, match.start)?.type];
    return kind != null && !(inThinking && kind == AnswerPartKind.thinking);
  }

  final openers = _opener.allMatches(content).where(opens).toList();
  var start = 0;
  while (true) {
    openers.removeWhere((opener) => opener.start < start);
    final opener = _firstOutsideCode(content, start, openers);
    final words = content.substring(start, opener?.start);
    if (words.isNotEmpty) yield AnswerPart(AnswerPartKind.text, words);
    if (opener == null) return;
    final part = opener.namedGroup('details') == null
        ? _tagged(content, opener)
        : _details(content, opener.start);
    yield part;
    start = opener.start + part.source.length;
  }
}

/// [content] without the model's thinking; all else as it is stored. Only
/// where a section was taken out are the blank lines around it made one.
String withoutThinking(String content) {
  final parts = answerParts(content);
  if (!parts.any((part) => part.kind == AnswerPartKind.thinking)) {
    return content;
  }
  final kept = StringBuffer();
  // What is written, but for the space at its end.
  var gap = '';
  var takenOut = false;
  for (final part in parts) {
    if (part.kind == AnswerPartKind.thinking) {
      takenOut = true;
      continue;
    }
    var source = part.source;
    if (takenOut) {
      final lead = _leadingSpace.firstMatch(source)![0]!;
      gap += lead;
      source = source.substring(lead.length);
      if (source.isEmpty) continue;
      if (kept.isNotEmpty) {
        final lines = '\n'.allMatches(gap).length;
        kept.write(
          lines > 0
              ? '\n' * (lines > 2 ? 2 : lines)
              : gap.isEmpty
              ? ''
              : ' ',
        );
      }
      takenOut = false;
    } else {
      kept.write(gap);
    }
    final end = source.trimRight().length;
    kept.write(source.substring(0, end));
    gap = source.substring(end);
  }
  if (!takenOut) kept.write(gap);
  return kept.toString();
}

/// The blank lines before a text, or the space before its first word on the
/// same line: never what indents its first line.
final _leadingSpace = RegExp(r'^(?:(?:[ \t]*\r?\n)+|[ \t]*)');

/// What may stand before a `<details>` that the transcript's block parser takes
/// for a section.
final _blockIndent = RegExp(r'(?:^|\n) {0,3}$');

final _paragraphEnd = RegExp(r'\n[ \t]*\n');

/// The first of [openers] that [content] doesn't show as code, looked at from
/// [start], after the last section: a stray backtick in the thinking would pair
/// up with one of the answer. What is code there depends on nothing after the
/// paragraph it is in, so no more than that is parsed.
RegExpMatch? _firstOutsideCode(
  String content,
  int start,
  List<RegExpMatch> openers,
) {
  final details = {
    for (final opener in openers)
      if (opener.namedGroup('details') != null &&
          _blockIndent.hasMatch(
            content.substring(
              opener.start - 4 < start ? start : opener.start - 4,
              opener.start,
            ),
          ))
        opener.start - start,
  };
  for (var looked = 0, next = 1; looked < openers.length; next *= 2) {
    final last = looked + next < openers.length
        ? looked + next
        : openers.length;
    final end = _paragraphEnd
        .allMatches(content, openers[last - 1].end)
        .firstOrNull;
    final inCode = offsetsInCode(content.substring(start, end?.end), [
      for (final opener in openers.take(last)) opener.start - start,
    ], beginsBlock: details.contains);
    for (final opener in openers.take(last).skip(looked)) {
      if (!inCode.contains(opener.start - start)) return opener;
    }
    looked = last;
  }
  return null;
}

/// Thinking between tags of the model's own.
AnswerPart _tagged(String content, RegExpMatch opener) {
  final closer = _closers.indexed
      .firstWhere((it) => opener.namedGroup('tag${it.$1}') != null)
      .$2;
  final close = closer.allMatches(content, opener.end).firstOrNull;
  return AnswerPart(
    AnswerPartKind.thinking,
    content.substring(opener.start, close?.end),
    body: _plain(_withoutTools(content.substring(opener.end, close?.start))),
  );
}

/// The `<details>` section at [start], one of the [_kinds].
AnswerPart _details(String content, int start) {
  final (:type, :attributes, end: inside) = semanticDetailsAt(content, start)!;
  // With sections inside it, its own end is the one that closes them all; one
  // never closed goes to the last end there is, as the transcript has it.
  var depth = 1;
  Match? close;
  for (final tag in _detailsTag.allMatches(content, inside)) {
    if (tag[1] == null) {
      depth++;
      continue;
    }
    close = tag;
    if (--depth == 0) break;
  }
  final source = content.substring(start, close?.end);
  final kind = _kinds[type]!;
  String? attribute(String name) {
    final value = attributes[name];
    return value == null ? null : _unescape.convert(value);
  }

  if (kind == AnswerPartKind.tool) {
    return AnswerPart(
      kind,
      source,
      title: [attribute('display_label'), attribute('name')].firstWhere(
        (name) => name?.trim().isNotEmpty ?? false,
        orElse: () => '',
      )!,
    );
  }
  final inner = content.substring(inside, close?.start);
  final summary = _summary.firstMatch(inner);
  final body = inner.substring(summary?.end ?? 0);
  return AnswerPart(
    kind,
    source,
    title: _unescape.convert(summary?[1] ?? '').trim(),
    body: _plain(kind == AnswerPartKind.thinking ? _withoutTools(body) : body),
  );
}

/// [thinking] without the tools and code in it: a server that doesn't look for
/// a model's own tags leaves what it called in between there.
String _withoutTools(String thinking) {
  if (!_detailsTag.hasMatch(thinking)) return thinking;
  final parts = _cut(thinking, inThinking: true).toList();
  if (parts.every((part) => part.kind == AnswerPartKind.text)) return thinking;
  return [
    for (final part in parts)
      if (part.kind == AnswerPartKind.text)
        part.source.replaceFirst(_leadingSpace, '').trimRight(),
  ].where((text) => text.isNotEmpty).join('\n\n');
}

/// A section's text: entities decoded, and without the quote marks a server
/// puts before each line.
String _plain(String body) {
  final lines = _unescape.convert(body).trim().split('\n');
  final quoted = lines.every((line) => line.isEmpty || line.startsWith('>'));
  return (quoted
          ? lines.map((line) => line.replaceFirst(RegExp('^> ?'), ''))
          : lines)
      .join('\n')
      .trim();
}
