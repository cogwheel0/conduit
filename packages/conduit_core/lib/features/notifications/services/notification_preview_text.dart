/// Plain-text notification previews, cleaned the way Conduit's push senders
/// clean them (docs/push/PROTOCOL.md §2, and `clean_text` / `clip` in
/// server-plugins/common/conduit_webpush/payload.py), so a reply previews the
/// same whether a push or the app itself posts it. Tables, rules, task boxes and
/// what is quoted within a quote are cleaned here only: a push still has them.
library;

import 'package:conduit_markdown/conduit_markdown.dart'
    show spokenAroundPluginDrawings;
import 'package:meta/meta.dart';

/// The longest preview, in code points (the protocol's `b` limit).
const int notificationPreviewLimit = 200;

/// The longest title, in code points (the protocol's `t` limit).
const int notificationTitleLimit = 100;

/// The most code points a preview is cleaned from (`CLEAN_INPUT_LIMIT` on
/// the server), those of its sections not counted. Some patterns below
/// backtrack on long runs of unclosed markup, and a channel message or a reply
/// can be any length, so they never see more than this.
const int notificationCleanInputLimit = 4000;

const String _ellipsis = '…';

final List<RegExp> _blocks = [
  RegExp(
    r'<details\b[^>]*>.*?</details\s*>',
    caseSensitive: false,
    dotAll: true,
  ),
  RegExp(r'<think\b[^>]*>.*?</think\s*>', caseSensitive: false, dotAll: true),
  RegExp(
    r'<thinking\b[^>]*>.*?</thinking\s*>',
    caseSensitive: false,
    dotAll: true,
  ),
  // A fence left open by a truncated or still-streaming reply runs to the end.
  RegExp(
    r'(^|\n)[ \t]*(```|~~~).*?(\n[ \t]*\2[ \t]*(?=\n|$)|$)',
    dotAll: true,
  ),
];
// How a section with reasoning or a tool call begins, and its end.
final RegExp _section = RegExp(
  r'<(details|thinking|think)\b',
  caseSensitive: false,
);
final Map<String, RegExp> _sectionEnds = {
  for (final tag in ['details', 'thinking', 'think'])
    tag: RegExp('</$tag\\s*>', caseSensitive: false),
};
// Link text can't contain brackets and a target can't contain parentheses,
// except one nested pair as in Wikipedia URLs. That keeps each attempt short,
// so a run of unclosed "[" or "(" takes linear time, not quadratic.
@visibleForTesting
final RegExp notificationImagePattern = RegExp(
  r'!\[([^\[\]]*)\]\([^()]*(?:\([^()]*\)[^()]*)*\)',
);
@visibleForTesting
final RegExp notificationLinkPattern = RegExp(
  r'\[([^\[\]]+)\]\([^()]*(?:\([^()]*\)[^()]*)*\)',
);
final RegExp _tag = RegExp(r'</?[A-Za-z][A-Za-z0-9-]*(\s[^<>]*)?/?>');
// The one of the push senders, which the app's own goes beyond.
final RegExp _pushedLineMarker = RegExp(
  r'^[ \t]*(#{1,6}[ \t]+|>[ \t]?|[-*+][ \t]+|\d+[.)][ \t]+)',
  multiLine: true,
);
final RegExp _lineBreak = RegExp(r'<br[ \t]*/?>', caseSensitive: false);
// A line across the text, or the one under a heading.
final RegExp _rule = RegExp(
  r'^[ \t]*(?:>[ \t]*)*'
  r'(?:([-*_])(?:[ \t]*\1){2,}|={3,})'
  r'[ \t\r]*$',
  multiLine: true,
);
// A heading with a shorter line under it, as deep in quotes as the heading is.
final RegExp _underlined = RegExp(
  r'^((?:[ \t]*>)*)([ \t]*[^\s>][^\n]*)\n\1[ \t]*(?:==?|--?)[ \t\r]*$',
  multiLine: true,
);
final RegExp _lineMarker = RegExp(
  r'^[ \t]*(?:>[ \t]*)*'
  r'(?:#{1,6}[ \t]+|(?:[-*+]|\d+[.)])[ \t]+(?:\[[ xX]\][ \t]+)?)?',
  multiLine: true,
);
final RegExp _cellEnd = RegExp(r'(?<!\\)\|');
final RegExp _tableRule = RegExp(r'^:?-+:?$');
final RegExp _emphasis = RegExp(r'(\*\*|__|~~|`)');
final RegExp _space = RegExp(r'\s+');
final RegExp _notQuote = RegExp('[^>]');

/// Turns a Markdown reply into one line of plain text: reasoning blocks
/// (`<details>`, `<think>`), fenced code, image and link markup, HTML tags and
/// Markdown markers go, a table's rows read as lists, and whitespace collapses.
///
/// Of a longer text only [notificationCleanInputLimit] code points are read,
/// beside its reasoning blocks: an answer can follow a thought of any length.
/// One left open there is dropped to the end, like an open code fence. The
/// result ends in `…` where something of the text was left out.
///
/// [asPushed]: as the push senders clean it, with a table's pipes and rules and
/// the source of a plugin's drawing.
String cleanNotificationText(String? text, {bool asPushed = false}) {
  if (text == null || text.isEmpty) return '';
  final (:kept, :cut) = _startWithoutSections(
    asPushed ? text : spokenAroundPluginDrawings(text),
  );
  var result = kept;
  for (final pattern in _blocks) {
    result = result.replaceAll(pattern, '\n');
  }
  result = result.replaceAllMapped(notificationImagePattern, (m) => m.group(1) ?? '');
  result = result.replaceAllMapped(notificationLinkPattern, (m) => m.group(1) ?? '');
  if (!asPushed) result = result.replaceAll(_lineBreak, ' ');
  result = result.replaceAll(_tag, '');
  if (asPushed) {
    result = result.replaceAll(_pushedLineMarker, '');
  } else {
    result = result.replaceAll(_rule, '');
    result = result.replaceAllMapped(_underlined, (m) => '${m[1]}${m[2]}');
    result = _withoutMarkersAndTables(result);
  }
  result = result.replaceAll(_emphasis, '');
  result = result.replaceAll(_space, ' ').trim();
  return cut && result.isNotEmpty ? '$result$_ellipsis' : result;
}

/// The cells of a table's row, or null where [line] is none.
List<String>? _cells(String line) {
  if (!line.contains('|')) return null;
  final cells = line.trim().split(_cellEnd);
  if (cells.length > 1 && cells.first.isEmpty) cells.removeAt(0);
  if (cells.length > 1 && cells.last.isEmpty) cells.removeLast();
  return [for (final cell in cells) cell.replaceAll(r'\|', '|').trim()];
}

/// [text] without the markers of its lines, and with each table's cells between
/// commas and its rows between semicolons. Pipes that are no table's stay.
String _withoutMarkersAndTables(String text) {
  String bare(String line) => line.replaceAll(_lineMarker, '');
  if (!text.contains('|')) return bare(text);
  final lines = text.split('\n');
  final read = <String>[];
  for (var at = 0; at < lines.length; at++) {
    final line = bare(lines[at]);
    final head = _cells(line);
    final rule = at + 1 < lines.length ? _cells(bare(lines[at + 1])) : null;
    if (head == null ||
        rule == null ||
        rule.length != head.length ||
        !rule.every(_tableRule.hasMatch)) {
      read.add(line);
      continue;
    }
    final quotes = _markers(lines[at]).replaceAll(_notQuote, '');
    final rows = [head];
    for (at++; at + 1 < lines.length; at++) {
      // A heading, a list or another quote ends the table.
      if (_markers(lines[at + 1]) != quotes) break;
      final row = _cells(bare(lines[at + 1]));
      if (row == null) break;
      rows.add(row);
    }
    read.add(
      [for (final row in rows) row.where((cell) => cell.isNotEmpty).join(', ')]
          .where((row) => row.isNotEmpty)
          .join('; '),
    );
  }
  return read.join('\n');
}

/// What marks [line] as a quote, a heading or a list's item, without its spaces.
String _markers(String line) =>
    (_lineMarker.stringMatch(line) ?? '').replaceAll(_space, '');

/// [text], or of a longer one its first [notificationCleanInputLimit] code
/// points outside its sections, and whether more was left out than those.
///
/// Reads no part of [text] twice: it can be very long.
({String kept, bool cut}) _startWithoutSections(String text) {
  if (_endOf(notificationCleanInputLimit, text, 0) == null) {
    return (kept: text, cut: false);
  }
  final kept = StringBuffer();
  var room = notificationCleanInputLimit;
  var from = 0;
  while (true) {
    final section = _section.allMatches(text, from).firstOrNull;
    final to = section?.start ?? text.length;
    if (to - from > room) {
      final end = _endOf(room, text, from);
      if (end != null && end < to) {
        kept.write(text.substring(from, end));
        return (kept: kept.toString(), cut: true);
      }
    }
    final words = text.substring(from, to);
    kept.write(words);
    if (section == null) return (kept: kept.toString(), cut: false);
    kept.write('\n');
    room -= words.runes.length;
    final opened = text.indexOf('>', section.end);
    final closed = opened < 0
        ? null
        : _sectionEnds[section[1]!.toLowerCase()]!
              .allMatches(text, opened + 1)
              .firstOrNull;
    if (closed == null) return (kept: kept.toString(), cut: true);
    from = closed.end;
  }
}

/// Where the first [count] code points of [text] after [from] end, or null when
/// there are no more than that. Counted in code points, as the server counts.
int? _endOf(int count, String text, int from) {
  // At most one code point per UTF-16 unit.
  if (text.length - from <= count) return null;
  final runes = RuneIterator.at(text, from);
  for (var passed = 0; runes.moveNext(); passed++) {
    if (passed == count) return runes.rawIndex;
  }
  return null;
}

/// Cuts [text] to at most [limit] code points, ending in `…` when it was cut.
/// Never splits a surrogate pair.
String clipNotificationText(String? text, int limit) {
  final collapsed = (text ?? '').replaceAll(_space, ' ').trim();
  final runes = collapsed.runes;
  if (runes.length <= limit) return collapsed;
  final kept = String.fromCharCodes(runes.take(limit - 1)).trimRight();
  return '$kept$_ellipsis';
}

/// The preview of [text]: cleaned to plain text and clipped to
/// [notificationPreviewLimit] code points.
String notificationPreviewText(String? text) =>
    clipNotificationText(cleanNotificationText(text), notificationPreviewLimit);

/// Open WebUI stores a channel mention as `<@U:id|Label>`.
final RegExp _mention = RegExp(r'<([@#])[A-Z]:([^|<>]+)(?:\|([^<>]+))?>');

String _named(String content) =>
    content.replaceAllMapped(_mention, (m) => '${m[1]}${m[3] ?? m[2]}');

/// [notificationPreviewText] of channel message [content], whose mentions read `@Label`.
String channelPreviewText(String content) =>
    notificationPreviewText(_named(content));

/// Channel message [content] as the Conduit Push function previews it: a mention reads
/// `@Label` (`_MENTION` there), and the rest is cleaned as the push senders do.
String pushedChannelPreview(String content) => clipNotificationText(
  cleanNotificationText(_named(content), asPushed: true),
  notificationPreviewLimit,
);
