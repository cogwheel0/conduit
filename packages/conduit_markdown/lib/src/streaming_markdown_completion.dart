import 'package:markdown/markdown.dart' as md;

import 'math_spans.dart';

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
final _quotePrefixPattern = RegExp(r'^(?: {0,3}>[ \t]?)+');
final _quoteGapPattern = RegExp(r'^[ \t]');
final _containerPrefixPattern = RegExp(
  r'^[ \t>]*(?:(?:[-+*]|\d{1,9}[.)])[ \t]+[ \t>]*)*',
);
final _listMarkerPattern = RegExp(r'[^ \t>]');
final _emptyListItemPattern = RegExp(
  r'^[ \t>]*(?:(?:[-+*]|\d{1,9}[.)])(?:[ \t>]+|$))+$',
);
final _listItemPattern = RegExp(
  r'^ {0,3}(?:[-+*]|(\d{1,9})([.)])) {1,4}(?=[^ \t])',
);
final _atxHeadingPattern = RegExp(r'^ {0,3}#{1,6}(?:[ \t]|$)');
// Thematic breaks and setext underlines (and an empty `-` item): no
// emphasis pairs across them.
final _breakLinePattern = RegExp(
  r'^[ \t]*(?:(?:\*[ \t]*){3,}|(?:_[ \t]*){3,}|(?:-[ \t]*)+|=+[ \t]*)$',
);

/// Returns a copy of [source] with unfinished inline markdown in its trailing
/// open block temporarily closed so streaming tokens do not flash raw markers.
///
/// Only the last top-level block (after the last blank line outside code
/// fences, `<details>` sections, multi-line HTML blocks, and display math) is
/// repaired:
///
/// - Unclosed `**`, `~~`, and `*` (excluding list markers, thematic breaks,
///   spaced stars, and runs inside a word) close innermost first, before any
///   trailing whitespace.
/// - Unclosed inline code spans close with matching backticks.
/// - Incomplete inline links such as `[text](https://ex` close with `)` while
///   incomplete images `![alt](https://ex` are left alone so a renderer does
///   not fetch a partial URL.
/// - Bare trailing openers with no content after them yet (such as `"the **"`
///   or `` "run `" ``) are dropped.
///
/// Where the block's structure is unclear mid-stream (HTML blocks, maths,
/// `<details>`, a fence inside a quote or list, or a line that may be
/// indented code) the block is returned exactly as it arrived: a raw marker
/// may show for a moment, but nothing the finished text lacks is added.
String completeStreamingMarkdown(String source) {
  if (source.isEmpty) return source;
  if (!source.contains('*') &&
      !source.contains('~') &&
      !source.contains('`') &&
      !source.contains('[')) {
    return source;
  }

  final openBlock = _trailingOpenBlock(source);
  if (openBlock == null || openBlock.start >= source.length) return source;
  final (start: blockStart, :listColumn) = openBlock;

  final head = source.substring(0, blockStart);
  var block = source.substring(blockStart);

  // Never inject closers into a block that contains semantic `<details>`
  // markup, such as a closing `</details>` line or an attached tag.
  if (_detailsOpenPattern.hasMatch(block) ||
      _detailsClosePattern.hasMatch(block)) {
    return source;
  }

  final fences = _fencedRegions(block, listColumn);
  if (fences == null) return source;

  // Source ranges shown verbatim (fences, code spans, tags, maths), in order.
  final verbatim = <(int, int)>[];
  var nextFence = 0;
  final open = <({String marker, int at, bool inWord})?>[];
  final openByMarker = <String, List<int>>{};
  void clearOpen() {
    open.clear();
    openByMarker.clear();
  }

  final drop = <int>[];
  var codeOpen = -1;
  var codeOpenRun = 0;
  var haltedInSpecial = false;
  var clearAtLineStart = false;
  final labels = <int>[];
  var imageStart = -1;

  var i = 0;
  while (i < block.length) {
    if (i == 0 || block.codeUnitAt(i - 1) == 0x0A) {
      if (clearAtLineStart) {
        clearOpen();
        clearAtLineStart = false;
      }
      if (nextFence < fences.length && fences[nextFence].$1 == i) {
        // Marks cannot pair across a code block.
        clearOpen();
        verbatim.add(fences[nextFence]);
        i = fences[nextFence].$2;
        nextFence += 1;
        continue;
      }
      if (_mayStartBlock(block.codeUnitAt(i))) {
        final lineEnd = block.indexOf('\n', i);
        final end = lineEnd < 0 ? block.length : lineEnd;
        final line = _outdent(block.substring(i, end), listColumn);
        if (_breakLinePattern.hasMatch(line)) {
          clearOpen();
          i = end;
          continue;
        }
        if (_atxHeadingPattern.hasMatch(line)) {
          clearOpen();
          clearAtLineStart = true;
        }
      }
    }

    final c = block.codeUnitAt(i);

    // Backslash escapes and `\(…\)` / `\[…\]` math delimiters.
    if (c == 0x5C /* \ */) {
      if (i + 1 < block.length) {
        final next = block.codeUnitAt(i + 1);
        if (next == 0x28 /* ( */ || next == 0x5B /* [ */) {
          final close = block.indexOf(next == 0x28 ? r'\)' : r'\]', i + 2);
          if (close < 0) {
            haltedInSpecial = true;
            break;
          }
          verbatim.add((i, close + 2));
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
        verbatim.add((i, close + 2));
        i = close + 2;
        continue;
      }
      final close = _closingInlineDollar(block, i);
      if (close != null) {
        verbatim.add((i, close + 1));
        i = close + 1;
        continue;
      }
      i += 1;
      continue;
    }

    // Inline HTML tags and autolinks (`<tag ...>`, `</tag>`, `<https://…>`):
    // skip closed ones, and stop repairing if one is still streaming open.
    if (c == 0x3C /* < */ && i + 1 < block.length) {
      final next = block.codeUnitAt(i + 1);
      if (_isHtmlTagStart(next)) {
        final close = _closingTagAngle(block, i + 1);
        if (close < 0) {
          haltedInSpecial = true;
          break;
        }
        verbatim.add((i, close + 1));
        i = close + 1;
        continue;
      }
    }

    // Inline code spans (CommonMark exact-length backtick run matching),
    // which end before the next code block.
    if (c == 0x60 /* ` */) {
      var run = 1;
      while (i + run < block.length && block.codeUnitAt(i + run) == 0x60) {
        run += 1;
      }
      final limit = nextFence < fences.length
          ? fences[nextFence].$1
          : block.length;
      final close = _findClosingBacktickRun(block, i + run, run, limit);
      if (close < 0) {
        if (limit < block.length) {
          i += run;
          continue;
        }
        codeOpen = i;
        codeOpenRun = run;
        break;
      }
      verbatim.add((i, close + run));
      i = close + run;
      continue;
    }

    if (c == 0x5B /* [ */) {
      labels.add(i);
      i += 1;
      continue;
    }

    // A link destination is not prose: skip `(…)` after `]`. An image whose
    // destination is still streaming is left as it is, label included.
    if (c == 0x5D /* ] */) {
      final label = labels.isEmpty ? -1 : labels.removeLast();
      if (i + 1 < block.length && block.codeUnitAt(i + 1) == 0x28 /* ( */) {
        final end = _linkDestinationEnd(block, i + 2);
        if (end >= 0) {
          i = end;
          continue;
        }
        if (label > 0 && block.codeUnitAt(label - 1) == 0x21 /* ! */) {
          imageStart = label - 1;
        }
        break;
      }
      i += 1;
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
    // A mark inside a word, as in `2*3` or `x**2`, may close a span or be
    // closed, but the repair never closes it.
    final inWord =
        i > 0 &&
        nextIndex < block.length &&
        _isWordChar(block.codeUnitAt(i - 1)) &&
        _isWordChar(block.codeUnitAt(nextIndex));

    final stack = openByMarker[marker];
    if (stack != null && stack.isNotEmpty && !prevIsSpace) {
      open[stack.removeLast()] = null;
    } else if (!nextIsSpace) {
      (openByMarker[marker] ??= <int>[]).add(open.length);
      open.add((marker: marker, at: i, inWord: inWord));
    }
    i += marker.length;
  }

  if (haltedInSpecial) return source;

  if (imageStart >= 0) {
    // Marks in the unfinished image's label pair only with each other, so
    // the text before it is completed on its own.
    final beforeImage = completeStreamingMarkdown(
      source.substring(0, blockStart + imageStart),
    );
    return '$beforeImage${block.substring(imageStart)}';
  }

  var trailingCodeClosers = '';
  if (codeOpen >= 0) {
    final afterTicks = block.substring(codeOpen + codeOpenRun);
    if (afterTicks.trim().isEmpty) {
      drop.add(codeOpen);
    } else {
      // A closer run must not merge with a backtick that ends the content.
      trailingCodeClosers =
          '${block.endsWith('`') ? ' ' : ''}${'`' * codeOpenRun}';
    }
  }

  // Drop bare trailing openers (including nested ones like `"the ***"` or
  // `"the **bold *"`), and close the remaining open markers innermost first.
  var effectiveEnd = codeOpen >= 0 && trailingCodeClosers.isEmpty
      ? block.substring(0, codeOpen).trimRight().length
      : block.trimRight().length;
  final closers = StringBuffer();
  for (final entry in open.reversed) {
    if (entry == null || entry.inWord) continue;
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
  // Closers must not turn the last line into a fence, as `~` and `~~`.
  final lastLine = '$body$closers'.substring(body.lastIndexOf('\n') + 1);
  if (_openingFence(lastLine.replaceFirst(_containerPrefixPattern, '')) !=
      null) {
    return source;
  }
  return '$head$body$closers$trailing';
}

/// The top-level fenced code blocks in [block] as `(start, end)` offsets,
/// the end at the closing fence's line end (or the block's end), or `null`
/// when [block] has a construct this repair does not read reliably: a fence
/// inside a quote, one of tildes inside a list item or an indented line, or a
/// line that may be indented code. One of backticks in a list item is as good as
/// top-level: the app's preprocessing ends it there. A [listColumn] is the content column of the list item
/// the block continues.
List<(int, int)>? _fencedRegions(String block, int? listColumn) {
  final fences = <(int, int)>[];
  String? fence;
  var nested = false;
  var fenceStart = 0;
  var prevEndsParagraph = true;
  var prevQuoteDepth = 0;
  var inQuote = false;
  var prevQuoteIndented = false;
  var offset = 0;
  while (offset < block.length) {
    final newline = block.indexOf('\n', offset);
    final lineEnd = newline < 0 ? block.length : newline;
    final nextOffset = newline < 0 ? block.length : newline + 1;
    if (lineEnd > offset && !_mayStartBlock(block.codeUnitAt(offset))) {
      prevEndsParagraph = false;
      prevQuoteDepth = 0;
      prevQuoteIndented = false;
      offset = nextOffset;
      continue;
    }
    final line = block.substring(offset, lineEnd);
    if (fence != null) {
      final code = nested ? line.trimLeft() : line;
      if (_closesFence(code, fence)) {
        fences.add((fenceStart, lineEnd));
        fence = null;
        prevEndsParagraph = true;
      }
      offset = nextOffset;
      continue;
    }
    final opening = _openingFence(line);
    if (opening != null) {
      fence = opening;
      nested = false;
      fenceStart = offset;
      inQuote = false;
      prevQuoteIndented = false;
      offset = nextOffset;
      continue;
    }
    final unprefixed = line.replaceFirst(_containerPrefixPattern, '');
    if (unprefixed.length != line.length) {
      final prefix = line.substring(0, line.length - unprefixed.length);
      if (_openingFence(unprefixed) case final opening?) {
        if (opening.startsWith('~') || prefix.contains('>')) return null;
        fence = opening;
        nested = true;
        fenceStart = offset;
        inQuote = false;
        prevQuoteIndented = false;
        offset = nextOffset;
        continue;
      }
      // The renderer may read a tab or five spaces after a list marker as
      // indented code.
      if ((prefix.contains('\t') || prefix.contains('     ')) &&
          _listMarkerPattern.hasMatch(prefix)) {
        return null;
      }
    }
    final outdented = _outdent(line, listColumn);
    final quotes = _quotePrefixPattern.stringMatch(outdented) ?? '';
    final content = outdented.substring(quotes.length);
    final indented = _indentedCodePattern.hasMatch(content);
    // Indented code cannot interrupt a paragraph; anywhere else, such as the
    // block's first line (which may belong to a list above it), it may be
    // code.
    if (prevEndsParagraph && indented) return null;
    // So may the text after a quote that opens here or follows a tab.
    final container = _containerPrefixPattern.stringMatch(line) ?? '';
    final lastQuote = container.lastIndexOf('>');
    final quoteDepth = '>'.allMatches(container).length;
    final tab = container.indexOf('\t');
    if ((quoteDepth > prevQuoteDepth || (tab >= 0 && tab < lastQuote)) &&
        _indentedCodePattern.hasMatch(
          line.substring(lastQuote + 1).replaceFirst(_quoteGapPattern, ''),
        )) {
      return null;
    }
    if (indented &&
        ('>'.allMatches(quotes).length > prevQuoteDepth ||
            (quotes.isEmpty && prevQuoteIndented))) {
      return null;
    }
    // The renderer ends a quote at an indented line without `>` that
    // follows an indented line in the quote.
    if (quotes.isNotEmpty) {
      inQuote = true;
    } else if (inQuote &&
        !indented &&
        _mayStartBlockAfterIndent(outdented) &&
        _startsBlockOutsideList(outdented)) {
      inQuote = false;
    }
    prevQuoteIndented = inQuote && indented;
    prevEndsParagraph =
        content.trim().isEmpty ||
        _atxHeadingPattern.hasMatch(content) ||
        _breakLinePattern.hasMatch(content) ||
        _emptyListItemPattern.hasMatch(line);
    if (prevEndsParagraph && quotes.isEmpty) inQuote = false;
    prevQuoteDepth = quoteDepth;
    offset = nextOffset;
  }
  if (fence != null) fences.add((fenceStart, block.length));
  return fences;
}

/// The offset after the link destination (and title) that starts at
/// [start], just after `](`, or -1 when it runs to the end of [text] open.
int _linkDestinationEnd(String text, int start) {
  var depth = 0;
  var quote = 0;
  var from = start;
  while (from < text.length &&
      (text.codeUnitAt(from) == 0x20 || text.codeUnitAt(from) == 0x09)) {
    from += 1;
  }
  // Parentheses inside `<…>` are part of the destination.
  if (from < text.length && text.codeUnitAt(from) == 0x3C /* < */) {
    for (from += 1; ; from += 1) {
      if (from >= text.length) return -1;
      final unit = text.codeUnitAt(from);
      if (unit == 0x0A) return from;
      if (unit == 0x5C /* \ */) {
        from += 1;
      } else if (unit == 0x3E /* > */) {
        from += 1;
        break;
      }
    }
  }
  for (var i = from; i < text.length; i += 1) {
    final unit = text.codeUnitAt(i);
    if (unit == 0x5C /* \ */) {
      i += 1;
    } else if (quote != 0) {
      if (unit == quote) quote = 0;
    } else if ((unit == 0x22 /* " */ || unit == 0x27 /* ' */) &&
        i > start &&
        _isWhitespace(text.codeUnitAt(i - 1))) {
      // A title follows the destination and a space; a quote inside the
      // destination is part of it.
      quote = unit;
    } else if (unit == 0x28 /* ( */) {
      depth += 1;
    } else if (unit == 0x29 /* ) */) {
      if (depth == 0) return i + 1;
      depth -= 1;
    } else if (unit == 0x0A) {
      return i;
    }
  }
  return -1;
}

/// The offsets just after the blank lines in [source] that
/// [completeStreamingMarkdown] treats as block boundaries: outside code
/// fences, `<details>` sections, multi-line HTML blocks, and display math.
/// The text after such an offset completes the same way on its own as it does
/// at the end of [source], so incremental preparation may checkpoint there.
List<int> streamingMarkdownBlockBoundaries(String source) {
  final boundaries = <int>[];
  _trailingOpenBlock(source, boundaries);
  return boundaries;
}

/// Returns the start offset of the trailing open top-level prose block in
/// [source], and the content column of the list item it continues, or
/// `null` when the source ends inside an open container or its last block
/// holds an HTML block or starts a `<details>` block, display math block, or
/// link reference definition.
({int start, int? listColumn})? _trailingOpenBlock(
  String source, [
  List<int>? boundaries,
]) {
  String? openFence;
  // A fence in a list item or an indented one; its blank lines are code.
  String? nestedFence;
  // Lines indented less than this are outside the fence's list item, and a
  // closing fence must be indented within this range. Unknown (`null`)
  // behind a quote or a tab, and for a backtick fence.
  int? nestedInside;
  var nestedCloseMin = 0;
  var nestedCloseMax = 0;
  var nestedAfterBlank = false;
  // An indented fence with no list marker may be indented code, and then a
  // line in it can open a fence of its own.
  var nestedMayBeCode = false;
  // Whether a line outside the fence after a blank line surely starts a new
  // block.
  var nestedEndsAtBlank = false;
  RegExp? htmlEnd;
  var detailsDepth = 0;
  var inDoubleDollar = false;
  var bracketMathDepth = 0;

  var lastBlockStart = 0;
  var blockStarted = false;
  var blockHasContainer = false;

  // The content column of the list item the current block is in, while
  // every line since the item line is one this walk reads with certainty.
  int? listColumn;
  String? listDelimiter;
  var listParagraphOpen = false;
  // The list context the current block began in, while it holds.
  int? blockListColumn;
  // A blank line after a list block is a boundary only if the next block
  // cannot continue the list item.
  int? pendingBoundary;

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

    if (nestedFence != null) {
      final blank = line.trim().isEmpty;
      final inside = nestedInside;
      if (inside == null) {
        final prefix = _containerPrefixPattern.stringMatch(line) ?? '';
        final unprefixed = line.substring(prefix.length);
        if (_listMarkerPattern.hasMatch(prefix)) {
          nestedFence = _openingFence(unprefixed) ?? nestedFence;
        } else if (_closesFence(unprefixed, nestedFence)) {
          nestedFence = null;
        }
        // An unindented line ends the list item, and its fence.
        if (nestedFence == null ||
            line.isEmpty ||
            ' \t>'.codeUnits.contains(line.codeUnitAt(0))) {
          nestedAfterBlank = blank;
          offset = nextOffset;
          continue;
        }
      } else {
        final indent = _leadingSpaces(line);
        if (blank ||
            indent >= inside ||
            line.codeUnitAt(indent) == 0x09 /* \t */ ||
            // Straight after a code line, the renderer takes a line that
            // starts no block into the fence lazily.
            (!nestedAfterBlank && !_startsBlockOutsideList(line))) {
          if (!blank &&
              indent >= nestedCloseMin &&
              indent <= nestedCloseMax &&
              _closesFence(line.substring(indent), nestedFence)) {
            nestedFence = null;
          }
          if (!blank && nestedMayBeCode) nestedEndsAtBlank = false;
          nestedAfterBlank = blank;
          offset = nextOffset;
          continue;
        }
      }
      nestedFence = null;
      // The line is outside the list item; after a blank line it starts a
      // new block.
      if (nestedAfterBlank && nestedEndsAtBlank) {
        boundaries?.add(offset);
        blockStarted = false;
      }
    }

    final inContainer =
        detailsDepth > 0 || inDoubleDollar || bracketMathDepth > 0;

    if (line.trim().isEmpty) {
      if (!inContainer && newline >= 0) {
        if (listColumn != null) {
          pendingBoundary = nextOffset;
        } else {
          boundaries?.add(nextOffset);
        }
      }
      if (!inContainer && blockStarted) {
        lastBlockStart = nextOffset;
        blockStarted = false;
        blockHasContainer = false;
      }
      offset = nextOffset;
      continue;
    }

    final blockStart = !inContainer && !blockStarted;
    if (blockStart) {
      lastBlockStart = offset;
      blockStarted = true;
      blockHasContainer = false;
      blockListColumn = null;
      final column = listColumn;
      if (column != null) {
        final indent = _leadingSpaces(line);
        if (indent == 0) {
          if (pendingBoundary != null) boundaries?.add(pendingBoundary);
          listColumn = null;
        } else if (indent >= column &&
            indent < column + 4 &&
            line.codeUnitAt(indent) != 0x09 /* \t */) {
          blockListColumn = column;
          listParagraphOpen = false;
        } else {
          listColumn = null;
        }
        pendingBoundary = null;
      }
    }

    if (!inContainer) {
      final indent = _leadingSpaces(line);
      final item = indent < 4 && _mayStartListItem(line.codeUnitAt(indent))
          ? _listItemPattern.firstMatch(line)
          : null;
      if (item != null && !_breakLinePattern.hasMatch(line)) {
        final number = item[1];
        final delimiter = item[2];
        // An ordered list must start at 1 to interrupt a paragraph.
        if (!blockStart &&
            number != null &&
            int.parse(number) != 1 &&
            (listColumn == null || listDelimiter != delimiter)) {
          listColumn = null;
        } else {
          listColumn = item.end;
          listDelimiter = delimiter;
          listParagraphOpen = _isTextStart(line.codeUnitAt(item.end));
        }
      } else if (listColumn != null) {
        final textStart = _isTextStart(line.codeUnitAt(indent));
        if (line.codeUnitAt(indent) == 0x09 /* \t */) {
          listColumn = null;
        } else if (indent >= listColumn) {
          listParagraphOpen =
              textStart && (listParagraphOpen || indent < listColumn + 4);
        } else if (!listParagraphOpen || !textStart) {
          // Anything but a lazy paragraph line ends the list item.
          listColumn = null;
        }
      }
    }

    // Fences and HTML blocks open only outside `<details>` and display
    // maths. A block holding any HTML block line is left as it is.
    if (!inContainer) {
      final column = listColumn;
      final indent = _leadingSpaces(line);
      // The app's preprocessing ends a backtick fence in its list item, so only
      // where a tilde fence ends is read from the item.
      final itemFence =
          column != null && indent >= column && indent < column + 4
          ? _openingFence(line.substring(column))
          : null;
      if (column != null &&
          itemFence != null &&
          itemFence.codeUnitAt(0) == 0x7E /* ~ */) {
        nestedFence = itemFence;
        nestedInside = column;
        nestedCloseMin = column;
        nestedCloseMax = column + 3;
        nestedAfterBlank = false;
        nestedMayBeCode = false;
        nestedEndsAtBlank = true;
        listColumn = null;
        blockListColumn = null;
        offset = nextOffset;
        continue;
      }
      final fence = _openingFence(line);
      if (fence != null) {
        openFence = fence;
        listColumn = null;
        blockListColumn = null;
        offset = nextOffset;
        continue;
      }
      final nested = _nestedOpeningFence(line);
      if (nested != null) {
        nestedFence = nested.fence;
        nestedInside = nested.inside;
        nestedCloseMin = nested.closeMin;
        nestedCloseMax = nested.closeMax;
        nestedAfterBlank = false;
        nestedMayBeCode = nested.mayBeCode;
        nestedEndsAtBlank = nested.inside != null;
        listColumn = null;
        blockListColumn = null;
        offset = nextOffset;
        continue;
      }

      final html = line.trimLeft().startsWith('<')
          ? _htmlBlockStart.firstMatch(line)
          : null;
      if (html != null) {
        blockHasContainer = true;
        listColumn = null;
        blockListColumn = null;
        final end = _htmlBlockEnd(html);
        if (end != null) {
          if (!end.hasMatch(line)) htmlEnd = end;
          offset = nextOffset;
          continue;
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

    if (blockHasContainer ||
        detailsDepth > 0 ||
        inDoubleDollar ||
        bracketMathDepth > 0) {
      listColumn = null;
    }
    if (listColumn != blockListColumn) blockListColumn = null;

    offset = nextOffset;
  }

  if (openFence != null ||
      nestedFence != null ||
      htmlEnd != null ||
      detailsDepth > 0 ||
      inDoubleDollar ||
      bracketMathDepth > 0 ||
      !blockStarted ||
      blockHasContainer) {
    return null;
  }

  return (start: lastBlockStart, listColumn: blockListColumn);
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

/// The fence a line opens inside a list item or after an indent, the least
/// indent of a line inside its list item, and the indents a closing fence may
/// have. A fence in a quote alone needs no tracking: a blank line ends the
/// quote.
({String fence, int? inside, int closeMin, int closeMax, bool mayBeCode})?
_nestedOpeningFence(String line) {
  final prefix = _containerPrefixPattern.stringMatch(line) ?? '';
  final marker = _listMarkerPattern.hasMatch(prefix);
  if (!marker && (prefix.isEmpty || prefix.contains('>'))) return null;
  final fence = _openingFence(line.substring(prefix.length));
  if (fence == null) return null;
  // The app's preprocessing ends a backtick fence in its list item, so where it
  // ends is not read from that or its indent.
  if (prefix.contains('>') ||
      prefix.contains('\t') ||
      fence.codeUnitAt(0) == 0x60 /* ` */) {
    return (
      fence: fence,
      inside: null,
      closeMin: 0,
      closeMax: 0,
      mayBeCode: false,
    );
  }
  if (marker) {
    return (
      fence: fence,
      inside: prefix.length,
      closeMin: prefix.length,
      closeMax: prefix.length + 3,
      mayBeCode: false,
    );
  }
  // An indented fence sits zero to three columns right of its list item's
  // content, so only a closing fence at the same indent surely closes it.
  return (
    fence: fence,
    inside: prefix.length - 3,
    closeMin: prefix.length,
    closeMax: prefix.length,
    mayBeCode: true,
  );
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
  // Each run's next run of the same length, found once, so unmatched runs
  // do not rescan the line.
  final runs = <(int, int)>[];
  for (var i = 0; i < line.length;) {
    if (line.codeUnitAt(i) != 0x60) {
      i += 1;
      continue;
    }
    var run = 1;
    while (i + run < line.length && line.codeUnitAt(i + run) == 0x60) {
      run += 1;
    }
    runs.add((i, run));
    i += run;
  }
  final closing = List<int>.filled(runs.length, -1);
  final lastOfLength = <int, int>{};
  for (var r = runs.length - 1; r >= 0; r -= 1) {
    closing[r] = lastOfLength[runs[r].$2] ?? -1;
    lastOfLength[runs[r].$2] = r;
  }
  final out = StringBuffer();
  var cursor = 0;
  for (var r = 0; r < runs.length; r += 1) {
    final (start, length) = runs[r];
    if (start < cursor) continue;
    final close = closing[r];
    if (close < 0) continue;
    out
      ..write(line.substring(cursor, start))
      ..write(' ');
    cursor = runs[close].$1 + length;
  }
  out.write(line.substring(cursor));
  return out.toString();
}

int _findClosingBacktickRun(
  String text,
  int start,
  int runLength, [
  int? limit,
]) {
  final end = limit ?? text.length;
  var i = start;
  while (i < end) {
    if (text.codeUnitAt(i) != 0x60) {
      i += 1;
      continue;
    }
    var run = 1;
    while (i + run < end && text.codeUnitAt(i + run) == 0x60) {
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
      if (i + 1 < block.length &&
          !MathTokenizer.closesInlineMath(block[nextIndex], block[i + 1])) {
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
  for (var i = index - 1; i >= 0; i -= 1) {
    final unit = block.codeUnitAt(i);
    if (unit == 0x0A) break;
    if (unit != 0x20 && unit != 0x09 && unit != 0x3E /* > */) return false;
  }
  return true;
}

/// Whether [body] ends in an inline link whose destination is still
/// streaming, such as `[text](https://ex`, with its brackets outside code
/// and not escaped. An image's link is not completed, so a renderer does not
/// fetch a partial URL.
bool _endsInIncompleteLink(String body, List<(int, int)> verbatim) {
  bool inVerbatim(int at) {
    var low = 0;
    var high = verbatim.length;
    while (low < high) {
      final mid = (low + high) >> 1;
      if (verbatim[mid].$2 <= at) {
        low = mid + 1;
      } else {
        high = mid;
      }
    }
    return low < verbatim.length && verbatim[low].$1 <= at;
  }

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
      if (text != 0x5B /* [ */ && text != 0x5D /* ] */) continue;
      if (_escapedAt(body, at) || inVerbatim(at)) continue;
      if (text == 0x5D /* ] */) break;
      // A `)` inside an unfinished `<…>` address would not make a link.
      if (paren + 1 < body.length &&
          body.codeUnitAt(paren + 1) == 0x3C /* < */ &&
          !body.endsWith('>')) {
        return false;
      }
      return at == 0 || body.codeUnitAt(at - 1) != 0x21 /* ! */;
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

bool _startsBlockOutsideList(String line) =>
    _openingFence(line) != null ||
    _listItemPattern.hasMatch(line) ||
    _atxHeadingPattern.hasMatch(line) ||
    _breakLinePattern.hasMatch(line) ||
    line.trimLeft().startsWith('>') ||
    _htmlBlockStart.hasMatch(line);

bool _mayStartListItem(int unit) =>
    unit == 0x2D /* - */ ||
    unit == 0x2B /* + */ ||
    unit == 0x2A /* * */ ||
    (unit >= 0x30 && unit <= 0x39);

int _leadingSpaces(String line) {
  var count = 0;
  while (count < line.length && line.codeUnitAt(count) == 0x20) {
    count += 1;
  }
  return count;
}

/// [line] without the first [column] spaces, when it has that many.
String _outdent(String line, int? column) =>
    column != null && _leadingSpaces(line) >= column
    ? line.substring(column)
    : line;

/// Whether [unit] can only start paragraph text: a letter, or any character
/// beyond ASCII.
bool _isTextStart(int unit) =>
    (unit >= 0x41 && unit <= 0x5A) ||
    (unit >= 0x61 && unit <= 0x7A) ||
    unit >= 0x80;

bool _isWhitespace(int unit) =>
    unit == 0x20 || unit == 0x09 || unit == 0x0A || unit == 0x0D;

/// Whether a line starting with [unit] may be more than paragraph text.
bool _mayStartBlock(int unit) =>
    unit == 0x20 ||
    unit == 0x09 ||
    (unit >= 0x30 && unit <= 0x39) ||
    '>#*-+_=`~'.codeUnits.contains(unit);

bool _mayStartBlockAfterIndent(String line) {
  final indent = _leadingSpaces(line);
  if (indent >= line.length) return false;
  final unit = line.codeUnitAt(indent);
  return unit == 0x3C /* < */ || _mayStartBlock(unit);
}

bool _isWordChar(int unit) =>
    (unit >= 0x30 && unit <= 0x39) ||
    (unit >= 0x41 && unit <= 0x5A) ||
    (unit >= 0x61 && unit <= 0x7A);
