import 'package:html_unescape/html_unescape.dart';

import 'markdown_preprocessor.dart';
import 'message_segmenter.dart' show assistantContentPieces;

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
  /// and result are not for reading, and for [AnswerPartKind.text].
  final String body;
}

const _kinds = {
  'reasoning': AnswerPartKind.thinking,
  'tool_calls': AnswerPartKind.tool,
  'code_interpreter': AnswerPartKind.code,
};

final _unescape = HtmlUnescape();
final _attribute = RegExp(r'(\w+)="(.*?)"', dotAll: true);
final _opener = RegExp(r'^<details\b[^>]*>', caseSensitive: false);
final _closer = RegExp(r'</details\s*>\s*$', caseSensitive: false);
final _summary = RegExp(
  r'^\s*<summary>([\s\S]*?)</summary>',
  caseSensitive: false,
);

const _tag = r'(?:thinking|think|reasoning|reason|thought)';

/// Thinking a model wrote with tags of its own.
final _rawOpener = RegExp(
  '^\\s*(?:<($_tag)(?:\\s[^>]*)?>|<\\|begin_of_thought\\|>|◁think▷)',
  caseSensitive: false,
);
final _rawSection = RegExp(
  '<($_tag)(?:\\s[^>]*)?>([\\s\\S]*?)</\\1>|'
  r'<\|begin_of_thought\|>([\s\S]*?)<\|end_of_thought\|>|'
  r'◁think▷([\s\S]*?)◁/think▷|'
  // One the block parser does not see, as it opens within a line, and one
  // that was cut off.
  r'<details\s+type="(?:reasoning|tool_calls|code_interpreter)"[^>]*>'
  r'(?:[\s\S]*?</details\s*>|[\s\S]*$)',
  caseSensitive: false,
);

/// [content], an answer as stored, cut into its words, its thinking, the
/// tools it used and the code it ran, in order; joined, the sources are
/// [content] exactly. A tag shown in code is text.
List<AnswerPart> answerParts(String content) {
  final parts = <AnswerPart>[];
  var start = 0;
  // Told apart before any code is looked for: a stray backtick in the
  // thinking would pair up with one of the answer.
  if (_rawOpener.firstMatch(content) case final opener?) {
    final closer = switch (opener[1]) {
      final tag? => RegExp('</$tag>', caseSensitive: false),
      _ => RegExp(r'<\|end_of_thought\|>|◁/think▷'),
    };
    final close = closer.allMatches(content, opener.end).firstOrNull;
    start = close?.end ?? content.length;
    parts.add(
      AnswerPart(
        AnswerPartKind.thinking,
        content.substring(0, start),
        body: _plain(content.substring(opener.end, close?.start ?? start)),
      ),
    );
  }
  for (final piece in assistantContentPieces(content.substring(start))) {
    final section = piece.section ? _section(piece.source) : null;
    if (section != null) {
      parts.add(section);
    } else {
      _addText(parts, piece.source);
    }
  }
  return parts;
}

/// [content] without the model's thinking; all else as it is stored.
String withoutThinking(String content) {
  final parts = answerParts(content);
  if (!parts.any((part) => part.kind == AnswerPartKind.thinking)) {
    return content;
  }
  return [
    for (final part in parts)
      if (part.kind != AnswerPartKind.thinking) part.source,
  ].join().replaceAll(RegExp(r'\n{3,}'), '\n\n').trim();
}

void _addText(List<AnswerPart> parts, String text) {
  final masked = ConduitMarkdownPreprocessor.blankCode(text);
  var cursor = 0;
  for (final match in _rawSection.allMatches(masked)) {
    final source = text.substring(match.start, match.end);
    if (match.start > cursor) {
      parts.add(
        AnswerPart(AnswerPartKind.text, text.substring(cursor, match.start)),
      );
    }
    if (_section(source) case final section?) {
      parts.add(section);
    } else {
      final open = source.indexOf(RegExp('[>▷]')) + 1;
      final close = source.lastIndexOf(RegExp('[<◁]'));
      parts.add(
        AnswerPart(
          AnswerPartKind.thinking,
          source,
          body: _plain(source.substring(open, close)),
        ),
      );
    }
    cursor = match.end;
  }
  if (cursor < text.length) {
    parts.add(AnswerPart(AnswerPartKind.text, text.substring(cursor)));
  }
}

/// A `<details>` section of one of the [_kinds]; null for any other.
AnswerPart? _section(String source) {
  final trimmed = source.trimLeft();
  final opener = _opener.firstMatch(trimmed)?[0];
  if (opener == null) return null;
  final attributes = {
    for (final match in _attribute.allMatches(opener))
      match[1]!: _unescape.convert(match[2]!),
  };
  final kind = _kinds[attributes['type']];
  if (kind == null) return null;
  final inner = trimmed.substring(opener.length).replaceFirst(_closer, '');
  final summary = _summary.firstMatch(inner);
  if (kind == AnswerPartKind.tool) {
    return AnswerPart(
      kind,
      source,
      title: [attributes['display_label'], attributes['name']].firstWhere(
        (name) => name?.trim().isNotEmpty ?? false,
        orElse: () => '',
      )!,
    );
  }
  return AnswerPart(
    kind,
    source,
    title: _unescape.convert(summary?[1] ?? '').trim(),
    body: _plain(inner.substring(summary?.end ?? 0)),
  );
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
