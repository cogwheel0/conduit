import 'package:markdown/markdown.dart' as md;

import 'markdown_code_regions.dart';

final _fencePattern = RegExp(r'^ {0,3}(`{3,}|~{3,})');
final _closingFencePattern = RegExp(r'^ {0,3}(`{3,}|~{3,})[ \t]*$');
final _htmlBlockStart = const md.HtmlBlockSyntax().pattern;
// The renderer's end conditions for HTML block kinds 1 to 5, which can span
// blank lines. Kinds 6 and 7 end at the next blank line.
final _htmlBlockEnds = <String, RegExp>{
  'condition_1': RegExp(
    '</(?:pre|script|style|textarea)>',
    caseSensitive: false,
  ),
  'condition_2': RegExp('-->'),
  'condition_3': RegExp(r'\?>'),
  'condition_4': RegExp('>'),
  'condition_5': RegExp(']]>'),
};
final _detailsOpenPattern = RegExp(r'<details\b', caseSensitive: false);
final _detailsClosePattern = RegExp(r'</details>', caseSensitive: false);
final _referenceDefinitionPattern = RegExp(r'^ {0,3}\[[^\]\n]+\]:');
final _indentedCodePattern = RegExp(r'^(?: {4}| {0,3}\t)');
final _thematicStarRulePattern = RegExp(r'^[ \t]*(?:\*[ \t]*){3,}$');

/// Returns a copy of [source] with unfinished inline markdown in its trailing
/// open block temporarily closed so streaming tokens do not flash raw markers.
///
/// Only the last top-level block (after the last blank line outside code
/// fences, `<details>` sections, multi-line HTML blocks, and display math) is
/// repaired:
///
/// - Unclosed `**`, `~~`, and `*` (excluding list markers, thematic breaks,
///   and spaced stars) close innermost first, before any trailing whitespace.
/// - Unclosed inline code spans close with matching backticks.
/// - Incomplete inline links such as `[text](https://ex` close with `)` while
///   incomplete images `![alt](https://ex` are left alone so a renderer does
///   not fetch a partial URL.
/// - Bare trailing openers with no content after them yet (such as `"the **"`
///   or `` "run `" ``) are dropped.
/// - Open code fences, `<details>` sections, HTML blocks/tags, and math spans
///   are left untouched.
String completeStreamingMarkdown(String source) {
  if (source.isEmpty) return source;
  if (!source.contains('*') &&
      !source.contains('~') &&
      !source.contains('`') &&
      !source.contains('[')) {
    return source;
  }

  final blockStart = _trailingOpenBlockStart(source);
  if (blockStart == null || blockStart >= source.length) return source;

  final head = source.substring(0, blockStart);
  var block = source.substring(blockStart);

  // Never inject closers into a block that contains semantic `<details>`
  // markup, such as a closing `</details>` line or an attached tag.
  if (_detailsOpenPattern.hasMatch(block) ||
      _detailsClosePattern.hasMatch(block)) {
    return source;
  }

  final verbatim = findVerbatimMarkdownRanges(block);
  var nextVerbatim = 0;
  final open = <({String marker, int at})>[];
  final drop = <int>[];
  var codeOpen = -1;
  var codeOpenRun = 0;
  var haltedInSpecial = false;

  var i = 0;
  while (i < block.length) {
    while (nextVerbatim < verbatim.length && verbatim[nextVerbatim].end <= i) {
      nextVerbatim += 1;
    }
    if (nextVerbatim < verbatim.length && verbatim[nextVerbatim].start <= i) {
      final range = verbatim[nextVerbatim];
      // Marks cannot pair across a code block.
      if (_startsCodeBlock(block, range.start)) open.clear();
      i = range.end;
      continue;
    }

    final c = block.codeUnitAt(i);

    // Skip lines that are star-based thematic breaks (`***`, `* * *`).
    if (i == 0 || block.codeUnitAt(i - 1) == 0x0A) {
      final lineEnd = block.indexOf('\n', i);
      final end = lineEnd < 0 ? block.length : lineEnd;
      if (_thematicStarRulePattern.hasMatch(block.substring(i, end))) {
        i = lineEnd < 0 ? block.length : lineEnd + 1;
        continue;
      }
    }

    // Backslash escapes and `\(…\)` / `\[…\]` math delimiters.
    if (c == 0x5C /* \ */) {
      if (i + 1 < block.length) {
        final next = block.codeUnitAt(i + 1);
        if (next == 0x28 /* ( */) {
          final close = block.indexOf(r'\)', i + 2);
          if (close < 0) {
            haltedInSpecial = true;
            break;
          }
          i = close + 2;
          continue;
        }
        if (next == 0x5B /* [ */) {
          final close = block.indexOf(r'\]', i + 2);
          if (close < 0) {
            haltedInSpecial = true;
            break;
          }
          i = close + 2;
          continue;
        }
      }
      i += 2;
      continue;
    }

    // Inline math (`$…$` and `$$…$$`). Leave currency like `$5` alone so
    // `"costs $5 for **bold"` still closes the bold span.
    if (c == 0x24 /* $ */) {
      if (i + 1 < block.length && block.codeUnitAt(i + 1) == 0x24) {
        final close = block.indexOf(r'$$', i + 2);
        if (close < 0) {
          haltedInSpecial = true;
          break;
        }
        i = close + 2;
        continue;
      }
      final close = _closingInlineDollar(block, i);
      if (close != null) {
        i = close + 1;
        continue;
      }
      i += 1;
      continue;
    }

    // Inline HTML tags (`<tag ...>` or `</tag>`): skip closed tags, and stop
    // repairing if a tag is still streaming open at the end of the block.
    if (c == 0x3C /* < */ && i + 1 < block.length) {
      final next = block.codeUnitAt(i + 1);
      if (_isHtmlTagStart(next)) {
        final close = _closingTagAngle(block, i + 1);
        if (close < 0) {
          haltedInSpecial = true;
          break;
        }
        i = close + 1;
        continue;
      }
    }

    // Inline code spans (CommonMark exact-length backtick run matching).
    if (c == 0x60 /* ` */) {
      var run = 1;
      while (i + run < block.length && block.codeUnitAt(i + run) == 0x60) {
        run += 1;
      }
      final close = _findClosingBacktickRun(block, i + run, run);
      if (close < 0) {
        codeOpen = i;
        codeOpenRun = run;
        break;
      }
      i = close + run;
      continue;
    }

    final String? marker;
    if (block.startsWith('**', i)) {
      marker = '**';
    } else if (block.startsWith('~~', i)) {
      marker = '~~';
    } else if (c == 0x2A /* * */ && !_isListStar(block, i)) {
      marker = '*';
    } else {
      marker = null;
    }

    if (marker == null) {
      i += 1;
      continue;
    }

    final prevIsSpace = i == 0 || _isWhitespace(block.codeUnitAt(i - 1));
    final nextIndex = i + marker.length;
    final nextIsSpace =
        nextIndex < block.length && _isWhitespace(block.codeUnitAt(nextIndex));

    final at = open.lastIndexWhere((entry) => entry.marker == marker);
    if (at >= 0 && !prevIsSpace) {
      open.removeAt(at);
    } else if (!nextIsSpace) {
      open.add((marker: marker, at: i));
    }
    i += marker.length;
  }

  if (haltedInSpecial) return source;

  var trailingCodeClosers = '';
  if (codeOpen >= 0) {
    final afterTicks = block.substring(codeOpen + codeOpenRun);
    if (afterTicks.trim().isEmpty) {
      drop.add(codeOpen);
    } else {
      trailingCodeClosers = '`' * codeOpenRun;
    }
  }

  // Drop bare trailing openers (including nested ones like `"the ***"` or
  // `"the **bold *"`), and close the remaining open markers innermost first.
  var effectiveEnd = codeOpen >= 0 && trailingCodeClosers.isEmpty
      ? block.substring(0, codeOpen).trimRight().length
      : block.trimRight().length;
  final closers = StringBuffer();
  for (final entry in open.reversed) {
    if (entry.at + entry.marker.length >= effectiveEnd) {
      drop.add(entry.at);
      effectiveEnd = block.substring(0, entry.at).trimRight().length;
    } else {
      closers.write(entry.marker);
    }
  }

  if (drop.isEmpty &&
      closers.isEmpty &&
      trailingCodeClosers.isEmpty &&
      (codeOpen >= 0 || !_endsInIncompleteLink(block.trimRight(), verbatim))) {
    return source;
  }

  if (drop.isNotEmpty) {
    for (final at in drop.toList()..sort((a, b) => b.compareTo(a))) {
      final len = _markerLengthAt(block, at);
      block = block.replaceRange(at, at + len, '');
    }
  }

  if (trailingCodeClosers.isNotEmpty) {
    block = '$block$trailingCodeClosers';
  }

  final trimmed = block.trimRight();
  final trailing = block.substring(trimmed.length);
  var body = trimmed;
  if (codeOpen < 0 && _endsInIncompleteLink(body, verbatim)) {
    body = '$body)';
  }
  return '$head$body$closers$trailing';
}

/// The offsets just after the blank lines in [source] that
/// [completeStreamingMarkdown] treats as block boundaries: outside code
/// fences, `<details>` sections, multi-line HTML blocks, and display math.
/// The text after such an offset completes the same way on its own as it does
/// at the end of [source], so incremental preparation may checkpoint there.
List<int> streamingMarkdownBlockBoundaries(String source) {
  final boundaries = <int>[];
  _trailingOpenBlockStart(source, boundaries);
  return boundaries;
}

/// Returns the start offset of the trailing open top-level prose block in
/// [source], or `null` when the source ends inside an open container or its
/// last block is or holds a code fence, `<details>` block, HTML block,
/// display math block, or link reference definition.
int? _trailingOpenBlockStart(String source, [List<int>? boundaries]) {
  String? openFence;
  RegExp? htmlEnd;
  var detailsDepth = 0;
  var inDoubleDollar = false;
  var bracketMathDepth = 0;

  var lastBlockStart = 0;
  var blockStarted = false;
  var blockHasContainer = false;

  var offset = 0;
  while (offset < source.length) {
    final newline = source.indexOf('\n', offset);
    final lineEnd = newline < 0 ? source.length : newline;
    final line = source.substring(offset, lineEnd);
    final nextOffset = newline < 0 ? source.length : newline + 1;

    if (openFence != null) {
      if (_closesFence(line, openFence)) {
        openFence = null;
      }
      offset = nextOffset;
      continue;
    }

    if (htmlEnd != null) {
      if (htmlEnd.hasMatch(line)) {
        htmlEnd = null;
      }
      offset = nextOffset;
      continue;
    }

    final inContainer =
        detailsDepth > 0 || inDoubleDollar || bracketMathDepth > 0;

    if (line.trim().isEmpty) {
      if (!inContainer && newline >= 0) boundaries?.add(nextOffset);
      if (!inContainer && blockStarted) {
        lastBlockStart = nextOffset;
        blockStarted = false;
        blockHasContainer = false;
      }
      offset = nextOffset;
      continue;
    }

    if (!inContainer && !blockStarted) {
      lastBlockStart = offset;
      blockStarted = true;
      blockHasContainer = false;
    }

    // Check for opening fenced code block.
    if (detailsDepth == 0) {
      final fence = _openingFence(line);
      if (fence != null) {
        if (!inContainer && offset == lastBlockStart) {
          blockHasContainer = true;
        }
        openFence = fence;
        offset = nextOffset;
        continue;
      }

      final html = line.trimLeft().startsWith('<')
          ? _htmlBlockStart.firstMatch(line)
          : null;
      if (html != null) {
        final end = _htmlBlockEnd(html);
        if (end != null) {
          if (!inContainer && offset == lastBlockStart) {
            blockHasContainer = true;
          }
          if (!end.hasMatch(line)) htmlEnd = end;
          offset = nextOffset;
          continue;
        }
        // Kind 7 cannot interrupt a paragraph; kind 6 can, and the rest of
        // the block is then HTML.
        if (!inContainer &&
            (html.namedGroup('condition_6') != null ||
                offset == lastBlockStart)) {
          blockHasContainer = true;
        }
      }
    }

    if (!inContainer &&
        offset == lastBlockStart &&
        (_referenceDefinitionPattern.hasMatch(line) ||
            _detailsOpenPattern.hasMatch(line) ||
            line.trimLeft().startsWith(r'$$') ||
            line.trimLeft().startsWith(r'\['))) {
      blockHasContainer = true;
    }

    // Track `<details>` nesting and multi-line display math outside inline
    // backtick spans on this line.
    final outside = _stripInlineBackticks(line);
    detailsDepth += _detailsOpenPattern.allMatches(outside).length;
    detailsDepth -= _detailsClosePattern.allMatches(outside).length;
    if (detailsDepth < 0) detailsDepth = 0;

    if (detailsDepth == 0) {
      var idx = 0;
      while (idx < outside.length) {
        final unit = outside.codeUnitAt(idx);
        if (unit == 0x5C /* \ */ && idx + 1 < outside.length) {
          final next = outside.codeUnitAt(idx + 1);
          if (next == 0x5B /* [ */) {
            bracketMathDepth += 1;
          } else if (next == 0x5D /* ] */ && bracketMathDepth > 0) {
            bracketMathDepth -= 1;
          }
          idx += 2;
          continue;
        }
        if (unit == 0x24 /* $ */ &&
            idx + 1 < outside.length &&
            outside.codeUnitAt(idx + 1) == 0x24) {
          inDoubleDollar = !inDoubleDollar;
          idx += 2;
          continue;
        }
        idx += 1;
      }
    }

    offset = nextOffset;
  }

  if (openFence != null ||
      htmlEnd != null ||
      detailsDepth > 0 ||
      inDoubleDollar ||
      bracketMathDepth > 0 ||
      !blockStarted ||
      blockHasContainer) {
    return null;
  }

  return lastBlockStart;
}

String? _openingFence(String line) {
  final match = _fencePattern.firstMatch(line);
  if (match == null) return null;
  final fence = match[1]!;
  // CommonMark: backtick fence info strings cannot contain backticks.
  if (fence.codeUnitAt(0) == 0x60 && line.indexOf('`', match.end) >= 0) {
    return null;
  }
  return fence;
}

bool _closesFence(String line, String openFence) {
  final match = _closingFencePattern.firstMatch(line);
  if (match == null) return false;
  final fence = match[1]!;
  return fence.codeUnitAt(0) == openFence.codeUnitAt(0) &&
      fence.length >= openFence.length;
}

RegExp? _htmlBlockEnd(RegExpMatch match) {
  for (final entry in _htmlBlockEnds.entries) {
    if (match.namedGroup(entry.key) != null) return entry.value;
  }
  return null;
}

String _stripInlineBackticks(String line) {
  if (!line.contains('`')) return line;
  final out = StringBuffer();
  var i = 0;
  while (i < line.length) {
    if (line.codeUnitAt(i) != 0x60) {
      out.writeCharCode(line.codeUnitAt(i));
      i += 1;
      continue;
    }
    var run = 1;
    while (i + run < line.length && line.codeUnitAt(i + run) == 0x60) {
      run += 1;
    }
    final close = _findClosingBacktickRun(line, i + run, run);
    if (close < 0) {
      out.write(line.substring(i, i + run));
      i += run;
    } else {
      out.write(' ');
      i = close + run;
    }
  }
  return out.toString();
}

int _findClosingBacktickRun(String text, int start, int runLength) {
  var i = start;
  while (i < text.length) {
    if (text.codeUnitAt(i) != 0x60) {
      i += 1;
      continue;
    }
    var run = 1;
    while (i + run < text.length && text.codeUnitAt(i + run) == 0x60) {
      run += 1;
    }
    if (run == runLength) return i;
    i += run;
  }
  return -1;
}

int? _closingInlineDollar(String block, int openIndex) {
  final nextIndex = openIndex + 1;
  if (nextIndex >= block.length) return null;
  final next = block.codeUnitAt(nextIndex);
  if (_isWhitespace(next) || next == 0x24) return null;

  var i = nextIndex;
  while (i < block.length) {
    final unit = block.codeUnitAt(i);
    if (unit == 0x0A) return null;
    if (unit == 0x5C /* \ */) {
      i += 2;
      continue;
    }
    if (unit == 0x24 /* $ */) {
      final prev = block.codeUnitAt(i - 1);
      if (_isWhitespace(prev)) return null;
      if (i + 1 < block.length && _isDigit(block.codeUnitAt(i + 1))) {
        return null;
      }
      return i;
    }
    i += 1;
  }
  return null;
}

bool _isHtmlTagStart(int codeUnit) =>
    (codeUnit >= 0x41 && codeUnit <= 0x5A) || // A-Z
    (codeUnit >= 0x61 && codeUnit <= 0x7A) || // a-z
    codeUnit == 0x2F || // /
    codeUnit == 0x21 || // !
    codeUnit == 0x3F; // ?

int _closingTagAngle(String block, int start) {
  var quote = 0;
  for (var i = start; i < block.length; i += 1) {
    final unit = block.codeUnitAt(i);
    if (unit == 0x0A && quote == 0) return -1;
    if (quote != 0) {
      if (unit == quote) quote = 0;
      continue;
    }
    if (unit == 0x22 /* " */ || unit == 0x27 /* ' */) {
      quote = unit;
    } else if (unit == 0x3E /* > */) {
      return i;
    }
  }
  return -1;
}

bool _isListStar(String block, int index) {
  if (index + 1 >= block.length) return false;
  final next = block.codeUnitAt(index + 1);
  if (next != 0x20 && next != 0x09) return false;
  final lineStart = block.lastIndexOf('\n', index == 0 ? 0 : index - 1) + 1;
  final prefix = index == 0 ? '' : block.substring(lineStart, index);
  for (var i = 0; i < prefix.length; i += 1) {
    final unit = prefix.codeUnitAt(i);
    if (unit != 0x20 && unit != 0x09 && unit != 0x3E /* > */) return false;
  }
  return true;
}

bool _startsCodeBlock(String block, int start) {
  if (start > 0 && block.codeUnitAt(start - 1) != 0x0A) return false;
  final lineEnd = block.indexOf('\n', start);
  final line = block.substring(start, lineEnd < 0 ? block.length : lineEnd);
  return _indentedCodePattern.hasMatch(line) || _openingFence(line) != null;
}

/// Whether [body] ends in an inline link whose destination is still
/// streaming, such as `[text](https://ex`, with its brackets outside code
/// and not escaped. An image's link is not completed, so a renderer does not
/// fetch a partial URL.
bool _endsInIncompleteLink(String body, List<SourceRange> verbatim) {
  bool inVerbatim(int at) =>
      verbatim.any((range) => range.start <= at && at < range.end);

  for (var paren = body.length - 1; paren > 0; paren -= 1) {
    final unit = body.codeUnitAt(paren);
    if (unit == 0x29 /* ) */ || _isWhitespace(unit)) return false;
    if (unit != 0x28 /* ( */ ||
        body.codeUnitAt(paren - 1) != 0x5D /* ] */ ||
        _escapedAt(body, paren - 1) ||
        inVerbatim(paren - 1)) {
      continue;
    }
    for (var at = paren - 2; at >= 0; at -= 1) {
      final text = body.codeUnitAt(at);
      if (text == 0x0A) break;
      if (_escapedAt(body, at)) continue;
      if (text == 0x5D /* ] */ && !inVerbatim(at)) break;
      if (text == 0x5B /* [ */ && !inVerbatim(at)) {
        return at == 0 || body.codeUnitAt(at - 1) != 0x21 /* ! */;
      }
    }
  }
  return false;
}

bool _escapedAt(String text, int index) {
  var count = 0;
  for (var at = index - 1; at >= 0 && text.codeUnitAt(at) == 0x5C; at -= 1) {
    count += 1;
  }
  return count.isOdd;
}

int _markerLengthAt(String block, int at) {
  if (block.startsWith('**', at) || block.startsWith('~~', at)) return 2;
  if (block.codeUnitAt(at) == 0x60) {
    var run = 1;
    while (at + run < block.length && block.codeUnitAt(at + run) == 0x60) {
      run += 1;
    }
    return run;
  }
  return 1;
}

bool _isWhitespace(int unit) =>
    unit == 0x20 || unit == 0x09 || unit == 0x0A || unit == 0x0D;

bool _isDigit(int unit) => unit >= 0x30 && unit <= 0x39;
