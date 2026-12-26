import 'package:markdown/markdown.dart' as md;

import 'next_in_text.dart';

/// An Open WebUI mention: `<@U:user_id|Name>` or `<@M:model_id|Label>`, from
/// [start] to [end] of its text. [kind] is its one capital letter; [label] is
/// null where the mention has none (`<@U:user_id>`).
typedef Mention = ({int start, int end, String kind, String id, String? label});

/// Finds the mentions of one text. The id holds neither `|` nor `>`, and the
/// label ends at the first `>`; either may hold anything else, line breaks
/// too.
final class MentionScanner {
  MentionScanner(this.text)
    : _opening = NextInText(text, '<@'),
      _bar = NextInText(text, '|'),
      _close = NextInText(text, '>');

  final String text;
  final NextInText _opening;
  final NextInText _bar;
  final NextInText _close;

  /// The mention that starts at [start], if one does.
  Mention? at(int start) {
    final id = start + 4;
    if (id >= text.length || !text.startsWith('<@', start)) return null;
    final kind = text.codeUnitAt(start + 2);
    if (kind < 0x41 || kind > 0x5A || text.codeUnitAt(start + 3) != 0x3A) {
      return null;
    }
    final close = _close.from(id);
    if (close == text.length) return null;
    final bar = _bar.from(id);
    final labelled = bar < close;
    final idEnd = labelled ? bar : close;
    if (idEnd == id || (labelled && close == bar + 1)) return null;
    return (
      start: start,
      end: close + 1,
      kind: String.fromCharCode(kind),
      id: text.substring(id, idEnd),
      label: labelled ? text.substring(bar + 1, close) : null,
    );
  }

  /// The mentions [wanted] accepts, in order. One it refuses is read again
  /// from its second character, as text that is no mention is.
  Iterable<Mention> where(bool Function(Mention mention) wanted) sync* {
    var start = _opening.from(0);
    while (start < text.length) {
      final mention = at(start);
      final taken = mention != null && wanted(mention);
      if (taken) yield mention;
      start = _opening.from(taken ? mention.end : start + 1);
    }
  }
}

/// Parses OpenWebUI mention tags as first-class inline nodes.
class MentionInlineSyntax extends md.InlineSyntax {
  MentionInlineSyntax() : super(r'(?!)');

  MentionScanner? _scanner;

  @override
  bool tryMatch(md.InlineParser parser, [int? startMatchPos]) {
    final source = parser.source;
    final start = startMatchPos ?? parser.pos;
    if (source.codeUnitAt(start) != 0x3C) return false;
    var scanner = _scanner;
    if (scanner == null || !identical(scanner.text, source)) {
      scanner = _scanner = MentionScanner(source);
    }
    final mention = scanner.at(start);
    final label = mention?.label;
    if (mention == null || label == null) return false;
    final element = md.Element.text('mention', '@$label');
    element.attributes['type'] = mention.kind;
    element.attributes['id'] = mention.id;
    parser
      ..writeText()
      ..addNode(element)
      ..consume(mention.end - start);
    return true;
  }

  @override
  bool onMatch(md.InlineParser parser, Match match) => false;
}
