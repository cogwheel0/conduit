final _fencePattern = RegExp(r'^ {0,3}(`{3,}|~{3,})');
final _closingFencePattern = RegExp(r'^ {0,3}(`{3,}|~{3,})[ \t]*$');
final _htmlBlockOpeners = <RegExp, String>{
  RegExp('^ {0,3}<!--'): '-->',
  RegExp(r'^ {0,3}<pre(?=[\s>]|$)', caseSensitive: false): '</pre>',
  RegExp(r'^ {0,3}<script(?=[\s>]|$)', caseSensitive: false): '</script>',
  RegExp(r'^ {0,3}<style(?=[\s>]|$)', caseSensitive: false): '</style>',
  RegExp(r'^ {0,3}<textarea(?=[\s>]|$)', caseSensitive: false): '</textarea>',
};
final _detailsOpenPattern = RegExp(r'<details\b', caseSensitive: false);
final _detailsClosePattern = RegExp(r'</details>', caseSensitive: false);
final _referenceDefinitionPattern = RegExp(r'^ {0,3}\[[^\]\n]+\]:');
final _thematicStarRulePattern = RegExp(r'^[ \t]*(?:\*[ \t]*){3,}$');
final _incompleteLinkPattern = RegExp(r'\[[^\]\n]*\]\([^)\s]*$');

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

  final open = <({String marker, int at})>[];
  final drop = <int>[];
  var codeOpen = -1;
  var codeOpenRun = 0;
  var haltedInSpecial = false;

  var i = 0;
  while (i < block.length) {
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
      (codeOpen >= 0 || !_hasIncompleteNonImageLink(block.trimRight()))) {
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
  if (codeOpen < 0 && _hasIncompleteNonImageLink(body)) {
    body = '$body)';
  }
  return '$head$body$closers$trailing';
}

/// Returns the start offset of the trailing open top-level prose block in
/// [source], or `null` when the source ends inside an open container or its
/// last block is a code fence, `<details>` block, HTML block, display math
/// block, or link reference definition.
int? _trailingOpenBlockStart(String source) {
  String? openFence;
  String? htmlCloser;
  var detailsDepth = 0;
  var inDoubleDollar = false;
  var bracketMathDepth = 0;

  var lastBlockStart = 0;
  var blockStarted = false;
  var blockStartsWithContainer = false;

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

    if (htmlCloser != null) {
      if (line.toLowerCase().contains(htmlCloser)) {
        htmlCloser = null;
      }
      offset = nextOffset;
      continue;
    }

    final inContainer =
        detailsDepth > 0 || inDoubleDollar || bracketMathDepth > 0;

    if (line.trim().isEmpty) {
      if (!inContainer && blockStarted) {
        lastBlockStart = nextOffset;
        blockStarted = false;
        blockStartsWithContainer = false;
      }
      offset = nextOffset;
      continue;
    }

    if (!inContainer && !blockStarted) {
      lastBlockStart = offset;
      blockStarted = true;
      blockStartsWithContainer = false;
    }

    // Check for opening fenced code block.
    if (detailsDepth == 0) {
      final fence = _openingFence(line);
      if (fence != null) {
        if (!inContainer && offset == lastBlockStart) {
          blockStartsWithContainer = true;
        }
        openFence = fence;
        offset = nextOffset;
        continue;
      }

      // Check for multi-line HTML block.
      final closer = _openingHtmlCloser(line);
      if (closer != null) {
        if (!inContainer && offset == lastBlockStart) {
          blockStartsWithContainer = true;
        }
        if (!line.toLowerCase().contains(closer)) {
          htmlCloser = closer;
        }
        offset = nextOffset;
        continue;
      }
    }

    if (!inContainer &&
        offset == lastBlockStart &&
        (_referenceDefinitionPattern.hasMatch(line) ||
            _detailsOpenPattern.hasMatch(line) ||
            line.trimLeft().startsWith(r'$$') ||
            line.trimLeft().startsWith(r'\['))) {
      blockStartsWithContainer = true;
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
      htmlCloser != null ||
      detailsDepth > 0 ||
      inDoubleDollar ||
      bracketMathDepth > 0 ||
      !blockStarted ||
      blockStartsWithContainer) {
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

String? _openingHtmlCloser(String line) {
  for (final entry in _htmlBlockOpeners.entries) {
    if (entry.key.hasMatch(line)) return entry.value;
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

bool _hasIncompleteNonImageLink(String body) {
  final match = _incompleteLinkPattern.firstMatch(body);
  if (match == null) return false;
  if (match.start > 0 && body.codeUnitAt(match.start - 1) == 0x21 /* ! */) {
    return false;
  }
  return true;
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
