import 'dart:math' as math;

import 'package:markdown/markdown.dart' as md;

import 'code_tags.dart' show PictureSyntax;
import 'escaped_text.dart';

// package:markdown's inline parser tries every syntax at every character it
// has not consumed. Two built-in patterns have no start character and scan a
// whole run of word characters before failing:
//
// * the parser's own plain-text accelerator (`[A-Za-z0-9]+(?=\s)` once custom
//   syntaxes are present) needs whitespace after an alphanumeric run;
// * the GFM extended email autolink in AutolinkExtensionSyntax
//   (`[-_.+a-z0-9]+@...`) needs an `@` after a local-part run.
//
// On a long run with neither (base64, hashes, JWTs, minified payloads, a
// tool-call wall), every position costs the rest of the run, so parsing is
// quadratic: about a second for 5 KB and minutes for 50 KB. The syntaxes
// below keep the parser's output identical and make that work linear.

/// [md.ExtensionSet.gitHubWeb] with its extended autolink syntax replaced by
/// [LinearAutolinkExtensionSyntax], and with [EntityBehindBacktickSyntax].
///
/// Use with [LongAlphanumericRunSyntax] first in the document's inline
/// syntaxes. With [PictureSyntax], so not for making HTML of a text.
final md.ExtensionSet conduitGitHubWebExtensionSet = md.ExtensionSet(
  md.ExtensionSet.gitHubWeb.blockSyntaxes,
  List<md.InlineSyntax>.unmodifiable(<md.InlineSyntax>[
    EntityBehindBacktickSyntax(),
    for (final syntax in md.ExtensionSet.gitHubWeb.inlineSyntaxes)
      syntax is md.AutolinkExtensionSyntax
          ? LinearAutolinkExtensionSyntax()
          : syntax,
    PictureSyntax(),
  ]),
);

/// Reads an entity right behind a backtick, which [md.DecodeHtmlSyntax] leaves
/// as it is: an answer is stored with entities, so one often stands behind a
/// code span.
final class EntityBehindBacktickSyntax extends md.DecodeHtmlSyntax {
  @override
  bool tryMatch(md.InlineParser parser, [int? startMatchPos]) {
    final at = startMatchPos ?? parser.pos;
    if (at == 0 || parser.charAt(at - 1) != 0x60) return false;
    final entity = pattern.matchAsPrefix(parser.source, at);
    if (entity == null) return false;
    parser.writeText();
    if (onMatch(parser, entity)) parser.consume(entity[0]!.length);
    return true;
  }
}

/// Consumes a long run of ASCII letters and digits as plain text in one step,
/// so the plain-text accelerator is not retried at every character.
///
/// Inside such a run no other syntax can start. Every other inline syntax
/// needs a punctuation start character, and an extended URL autolink needs a
/// scheme or `www.` directly followed by `:` or `.`, which a run of
/// [minimumRunLength] characters cannot be. An email autolink can start in
/// the run only when the characters after it continue a local part up to an
/// `@`; that run is left to the default syntaxes. Consumed characters stay
/// ordinary text, exactly as the default syntaxes would leave them.
///
/// Must be the first inline syntax so it runs before the others.
final class LongAlphanumericRunSyntax extends md.InlineSyntax {
  LongAlphanumericRunSyntax() : super(r'(?!)');

  /// Runs shorter than this already cost linear work in total.
  static const int minimumRunLength = 16;

  final _LocalPartSpans _localParts = _LocalPartSpans();

  @override
  bool tryMatch(md.InlineParser parser, [int? startMatchPos]) {
    final source = parser.source;
    final start = startMatchPos ?? parser.pos;
    if (start >= source.length || !_isAlphanumeric(source.codeUnitAt(start))) {
      return false;
    }
    var end = start + 1;
    while (end < source.length && _isAlphanumeric(source.codeUnitAt(end))) {
      end += 1;
    }
    if (end - start < minimumRunLength) return false;
    if (_localParts.reachesAt(source, start)) return false;
    parser.advanceBy(end - start);
    return true;
  }

  @override
  bool onMatch(md.InlineParser parser, Match match) => false;
}

/// [md.AutolinkExtensionSyntax] that skips its pattern where it provably
/// cannot match.
///
/// The URL alternative needs `http://`, `https://`, `ftp://`, or `www.` at the
/// position, and the email alternative needs the local-part run starting
/// there to end at an `@`. When neither holds the pattern is not run, so the
/// email alternative no longer rescans a long local-part run at each of its
/// characters. Every match is still made by the original pattern.
///
/// A stored answer is HTML-escaped, and markdown decodes everything of it but
/// such an address: that is done here, where the document isn't encoded again.
final class LinearAutolinkExtensionSyntax extends md.AutolinkExtensionSyntax {
  static final RegExp _linkStart = RegExp(
    r'(?:https?|ftp):\/\/|www\.',
    caseSensitive: false,
  );

  final _LocalPartSpans _localParts = _LocalPartSpans();

  @override
  bool tryMatch(md.InlineParser parser, [int? startMatchPos]) {
    final source = parser.source;
    final start = startMatchPos ?? parser.pos;
    if (!source.startsWith(_linkStart, start) &&
        !_localParts.reachesAt(source, start)) {
      return false;
    }
    return super.tryMatch(parser, startMatchPos);
  }

  static final _percentEscape = RegExp('%[0-9A-Fa-f]{2}');

  @override
  bool onMatch(md.InlineParser parser, Match match) {
    final found = match[0]!;
    if (parser.encodeHtml || !found.contains('&')) {
      return super.onMatch(parser, match);
    }
    // What of it is the link is for the original to say.
    final alone = md.InlineParser(found, parser.document);
    super.onMatch(alone, match);
    // A `<` ends an address, escaped or not.
    final tag = found.indexOf('&lt;');
    final length = tag < 0 ? alone.pos : math.min(tag, alone.pos);
    final link = unescapeStoredText(found.substring(0, length));
    final address = link.startsWith(RegExp('www', caseSensitive: false))
        ? 'http://$link'
        : link;
    parser
      ..addNode(
        md.Element.text('a', link)
          ..attributes['href'] = address.splitMapJoin(
            _percentEscape,
            onMatch: (escape) => escape[0]!,
            onNonMatch: Uri.encodeFull,
          ),
      )
      ..consume(length);
    return true;
  }
}

/// [text] with what is escaped in the addresses that
/// [LinearAutolinkExtensionSyntax] makes links of taken out of its escape, as it
/// does itself: for a renderer that doesn't. A `<` is left alone, as is what
/// [skip] says of the place an address begins at.
String unescapeBareLinks(String text, {required bool Function(int) skip}) {
  if (!text.contains('&amp;')) return text;
  final syntax = LinearAutolinkExtensionSyntax();
  final document = md.Document(encodeHtml: false);
  final out = StringBuffer();
  var copied = 0;
  for (final start in LinearAutolinkExtensionSyntax._linkStart.allMatches(
    text,
  )) {
    if (start.start < copied || skip(start.start)) continue;
    final parser = md.InlineParser(text, document)
      ..pos = start.start
      ..start = start.start;
    if (!syntax.tryMatch(parser)) continue;
    out
      ..write(text.substring(copied, start.start))
      ..write(text.substring(start.start, parser.pos).replaceAll('&amp;', '&'));
    copied = parser.pos;
  }
  if (copied == 0) return text;
  out.write(text.substring(copied));
  return out.toString();
}

/// Answers whether the email local-part run (`[-_.+a-zA-Z0-9]+`) starting at a
/// position is followed by `@`. Every position in one run shares the answer,
/// so the last run is cached and each run is scanned once.
final class _LocalPartSpans {
  String? _source;
  int _start = -1;
  int _end = -1;
  bool _reachesAt = false;

  bool reachesAt(String source, int position) {
    if (position >= source.length ||
        !_isEmailLocalPart(source.codeUnitAt(position))) {
      return false;
    }
    if (identical(source, _source) && position >= _start && position < _end) {
      return _reachesAt;
    }
    var end = position + 1;
    while (end < source.length && _isEmailLocalPart(source.codeUnitAt(end))) {
      end += 1;
    }
    _source = source;
    _start = position;
    _end = end;
    _reachesAt = end < source.length && source.codeUnitAt(end) == 0x40;
    return _reachesAt;
  }
}

bool _isAlphanumeric(int unit) =>
    (unit >= 0x30 && unit <= 0x39) ||
    (unit >= 0x41 && unit <= 0x5A) ||
    (unit >= 0x61 && unit <= 0x7A);

// `[-_.+a-z0-9]`, case-insensitive, as in the extended email autolink.
bool _isEmailLocalPart(int unit) =>
    _isAlphanumeric(unit) ||
    unit == 0x2D ||
    unit == 0x5F ||
    unit == 0x2E ||
    unit == 0x2B;
