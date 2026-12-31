import 'dart:collection';

import 'fences.dart';
import 'next_in_text.dart';

/// How a LaTeX span was delimited in the source.
enum MathDelimiter {
  /// `$…$`, inline.
  dollar,

  /// `$$…$$`, display.
  doubleDollar,

  /// `\(…\)`, inline.
  parenthesis,

  /// `\[…\]`, display.
  bracket,
}

/// One LaTeX span found by [MathTokenizer].
final class MathSpan {
  const MathSpan({
    required this.tex,
    required this.delimiter,
    required this.source,
  });

  /// The TeX between the delimiters, without the marks of a quote it stands in.
  /// Display and `\(…\)` spans are trimmed;
  /// a `$…$` span cannot start or end with whitespace.
  ///
  /// When spans nest (a later rule matching across an earlier token), this
  /// can contain another span's token. [MathTokenizer.restore] undoes that.
  final String tex;

  final MathDelimiter delimiter;

  /// The matched text, delimiters included, as it appeared in the input
  /// passed to [MathTokenizer.tokenize].
  final String source;

  /// Whether the span is display math (`$$…$$` or `\[…\]`).
  bool get isDisplay =>
      delimiter == MathDelimiter.doubleDollar ||
      delimiter == MathDelimiter.bracket;

  @override
  bool operator ==(Object other) =>
      other is MathSpan &&
      other.tex == tex &&
      other.delimiter == delimiter &&
      other.source == source;

  @override
  int get hashCode => Object.hash(tex, delimiter, source);

  @override
  String toString() => 'MathSpan(${delimiter.name}, $tex)';
}

/// Conduit's one rule for finding LaTeX in model output.
///
/// The rule is the one the mobile renderer has always used. It runs four
/// passes, in this order, each over the result of the previous one:
///
/// 1. `\[…\]`, display;
/// 2. `$$…$$`, display;
/// 3. `\(…\)`, inline;
/// 4. `$…$`, inline, with guards that keep prices out.
///
/// Each match is replaced by a token. A display token is wrapped in blank
/// lines so the markdown parser sees it as its own paragraph. Later passes
/// see the tokens rather than the TeX, so the order and the exact token text
/// are part of the rule: every consumer must go through this class rather
/// than re-running the patterns.
///
/// The `$…$` guards: no whitespace just inside either delimiter, no `$` or
/// backslash just before the opening one, and no newline inside. The closing
/// `$` must be followed by whitespace, `] ) , . ; : ! ?` or the end of the
/// input; or by `* _ ' ’ - " ” ~` or CJK when the span does not start like a
/// shell parameter, a quoted string or CJK text. So `**$E=mc^2$**`,
/// `$n$-th`, `"$x$"` and `数学$x$是` are math, while `$65,539 USD ... ~$42.6`,
/// `Use "$@" instead of "$*"` and `IFS=$'\n'` stay prose (the package tests
/// hold a price and shell corpus, and the cases where this still differs
/// from the rule the earlier desktop renderer used).
///
/// The tokenizer knows nothing about markdown. The mobile renderer runs it
/// over the whole message (outside `<details>` opening tags), code included;
/// [normalizeTextForPlainMarkdown] runs it over prose only.
final class MathTokenizer {
  /// A tokenizer whose first token is numbered [firstIndex]. Numbers keep
  /// rising across [tokenize] calls on one instance, so tokens never repeat.
  MathTokenizer({int firstIndex = 0}) : _next = firstIndex;

  /// Prefix of a display-math token.
  static const String blockTokenPrefix = '​​LATEX_BLOCK_';

  /// Prefix of an inline-math token.
  static const String inlineTokenPrefix = '​​LATEX_INLINE_';

  /// Suffix of every token.
  static const String tokenSuffix = '​​';

  /// Matches `$$...$$` (block LaTeX), non-greedy, multiline.
  static final _dollarBlockPattern = RegExp(
    r'\$\$([\s\S]+?)\$\$',
    multiLine: true,
  );

  /// What may follow a closing `$`, for any span: whitespace,
  /// `] ) , . ; : ! ?`, or the end of the input.
  static const _anyCloser = r'\s\]),.;:!?';

  /// What may also follow a closing `$`, unless the span starts the way a
  /// shell parameter, a quoted string or CJK text does (see
  /// [_dollarInlinePattern]): emphasis (`*`, `_`), apostrophes (`'`, `’`),
  /// a hyphen, double quotes (`"`, `”`), a tilde, and CJK.
  ///
  /// `/`, `|` and `(` are deliberately absent. Each turns realistic prose
  /// into math: `5$/kg and 10$/kg`, a compact table row `|5$|Pears|10$|`, and
  /// `echo $PREFIX$(date)`.
  static const _closerAfterPlainStart = '*_\'\u2019\\-"\u201D~$_cjk';

  /// Han (with the supplementary planes' high surrogates), kana, Hangul, CJK
  /// symbols and punctuation, and the fullwidth and halfwidth forms other
  /// than Latin letters and digits.
  static const _cjk =
      r'\u1100-\u11FF\u3000-\u303F\u3040-\u30FF\u3130-\u318F\u31F0-\u31FF'
      r'\u3400-\u4DBF\u4E00-\u9FFF\uAC00-\uD7AF\uF900-\uFAFF\uFE30-\uFE4F'
      r'\uFF01-\uFF0F\uFF1A-\uFF20\uFF3B-\uFF40\uFF5B-\uFFDC\uD840-\uD8BF';

  /// Span starts that rule out [_closerAfterPlainStart]: shell special
  /// parameters (`$@`, `$*`, `$#`, `$?`, `$!`), quoting (`$'\n'`, `$"…"`),
  /// and CJK text (`5$和10$之间`, a price written after its number).
  static const _shellQuoteOrCjkStart = '@#?!*\'"$_cjk';

  /// Matches `$...$` (inline LaTeX).
  ///
  /// Excludes `$$`, escaped `\$`, and requires non-whitespace
  /// immediately after the opening `$` and before the closing
  /// `$`.
  ///
  /// Also requires a safe trailing boundary after the closing `$` so
  /// currency such as `$65,539 USD ... ~$42.6` stays prose: one of
  /// [_anyCloser] or the end of the input, or, when the span does not start
  /// with one of [_shellQuoteOrCjkStart], one of [_closerAfterPlainStart].
  /// Content never holds a `$`, so the closing `$` is always the next one on
  /// the line and the start check can look ahead to it.
  static final _dollarInlinePattern = RegExp(
    r'(?<!\$)(?<!\\)\$(?!\$)'
    '(?![$_shellQuoteOrCjkStart][^\\n\$]*\\\$(?![$_anyCloser]|\$))'
    r'(\S(?:[^\n$]*?\S)?)\$(?!\$)'
    '(?=[$_anyCloser$_closerAfterPlainStart]|\$)',
  );

  static final _anyCloserPattern = RegExp('[$_anyCloser]');
  static final _plainStartCloserPattern = RegExp(
    '[$_anyCloser$_closerAfterPlainStart]',
  );
  static final _shellQuoteOrCjkStartPattern = RegExp(
    '[$_shellQuoteOrCjkStart]',
  );

  /// Whether [follower], the character after a `$`, lets that `$` close an
  /// inline span whose content starts with [first], as
  /// [_dollarInlinePattern] decides: one of [_anyCloser], or, unless [first]
  /// is one of [_shellQuoteOrCjkStart], one of [_closerAfterPlainStart].
  static bool closesInlineMath(String first, String follower) =>
      (_shellQuoteOrCjkStartPattern.hasMatch(first)
              ? _anyCloserPattern
              : _plainStartCloserPattern)
          .hasMatch(follower);

  static final _blockToken = RegExp(
    '${RegExp.escape(blockTokenPrefix)}\\d+${RegExp.escape(tokenSuffix)}',
  );
  static final _token = RegExp(
    '(?:${RegExp.escape(blockTokenPrefix)}|${RegExp.escape(inlineTokenPrefix)})'
    '\\d+${RegExp.escape(tokenSuffix)}',
  );

  static const FormulaPlace _atTheMargin = (
    before: '\n\n',
    after: '\n\n',
    margin: '',
    replaced: '',
  );

  /// The address of a link or a picture, `](` before it, or one that stands by
  /// itself: that has no sign of another script, nor a `|`, which ends a cell. One
  /// that begins with a formula is none.
  static final _address = RegExp(
    '\\]\\(\\s*(?!${_token.pattern})'
    r'(?:<(?:[^<>\n\\]|\\.)*>|'
    r'(?:[^\s()\\]|\\.|\((?:[^\s()\\]|\\.)*\))*)'
    '|https?://(?:[!-;=?-{}~]|${_token.pattern})*',
  );

  int _next;
  final Map<String, MathSpan> _spans = <String, MathSpan>{};

  /// What sets a display token apart, where that is not [_atTheMargin].
  final Map<String, FormulaPlace> _places = {};

  /// The numbers that the text has in words like a token's, its `_` escaped or
  /// not. No token takes one, so those words are never replaced.
  final _written = <String>{};

  static final _likeToken = RegExp(r'LATEX\\?_(?:BLOCK|INLINE)\\?_(\d+)');

  void _keepWritten(String text) {
    if (!text.contains('LATEX')) return;
    _written.addAll(_likeToken.allMatches(text).map((match) => match[1]!));
  }

  /// The number the next token will carry, or one before it.
  int get nextIndex => _next;

  /// Every span found so far, keyed by its token, in the order found.
  Map<String, MathSpan> get spans => UnmodifiableMapView(_spans);

  /// Whether [text] could hold a span at all. Every delimiter starts with
  /// `$` or a backslash.
  static bool mayContainMath(String text) =>
      text.contains(r'$') || text.contains('\\');

  /// Replaces every LaTeX span in [content] with a token and records it in
  /// [spans]. Display tokens are returned as `'\n\n<token>\n\n'`.
  String tokenize(String content) {
    if (!mayContainMath(content)) return content;
    _keepWritten(content);
    var result = content;

    if (result.contains(r'\[')) {
      result = _replaceBetween(result, r'\[', r'\]', (source, tex, before) {
        final key = _record(
          source,
          tex: _outOfQuote(tex, before).trim(),
          delimiter: MathDelimiter.bracket,
        );
        return '\n\n$key\n\n';
      });
    }

    if (result.contains(r'$$')) {
      final text = result;
      result = text.replaceAllMapped(_dollarBlockPattern, (match) {
        final key = _record(
          match[0]!,
          tex: _outOfQuote(match[1]!, () => _lineTo(text, match.start)).trim(),
          delimiter: MathDelimiter.doubleDollar,
        );
        return '\n\n$key\n\n';
      });
    }

    if (result.contains(r'\(')) {
      result = _replaceBetween(result, r'\(', r'\)', (source, tex, before) {
        return _record(
          source,
          tex: _outOfQuote(tex, before).trim(),
          delimiter: MathDelimiter.parenthesis,
        );
      });
    }

    if (result.contains(r'$')) {
      result = result.replaceAllMapped(_dollarInlinePattern, (match) {
        return _record(
          match[0]!,
          tex: match.group(1)!,
          delimiter: MathDelimiter.dollar,
        );
      });
    }

    return result;
  }

  static String _lineTo(String text, int index) => text.substring(
    index == 0 ? 0 : text.lastIndexOf('\n', index - 1) + 1,
    index,
  );

  // A stored thought has its marks escaped.
  static final _quoteMark = RegExp('>|&gt;');
  static final _quoteMarks = RegExp(r'^[ \t]*(?:(?:>|&gt;)[ \t]*)+');

  /// [tex], which begins behind [before] on its line, without the marks of the
  /// quote it stands in: every further line has them, too. A thought is one.
  /// [before] looks back along the line, so only a formula of several lines asks.
  static String _outOfQuote(String tex, String Function() before) {
    if (!tex.contains('\n')) return tex;
    final marks = _quoteMark
        .allMatches(_quoteMarks.stringMatch(before()) ?? '')
        .length;
    if (marks == 0) return tex;
    final mark = RegExp('^(?:[ \\t]*(?:>|&gt;)){$marks} ?');
    final [first, ...rest] = tex.split('\n');
    if (!rest.every(mark.hasMatch)) return tex;
    return [
      first,
      for (final line in rest) line.replaceFirst(mark, ''),
    ].join('\n');
  }

  /// [text], tokenized, with the addresses of links and pictures as they were
  /// written: `Tide_\(chart\)` has escaped brackets, no formula.
  String restoreAddresses(String text) =>
      containsToken(text) && (text.contains('](') || text.contains('://'))
      ? text.replaceAllMapped(_address, (address) => restore(address[0]!))
      : text;

  /// [text] with each span from [open] to the first [close] after at least one
  /// character replaced by what [replace] makes of it, its content and what is
  /// before it on its line.
  ///
  /// Stops at the first [open] that nothing closes, as nothing closes a later
  /// one either. A pattern runs to the end of the text for each of them, which
  /// takes seconds on a long text full of them.
  static String _replaceBetween(
    String text,
    String open,
    String close,
    String Function(String source, String content, String Function() before)
    replace,
  ) {
    final buffer = StringBuffer();
    var copied = 0;
    while (true) {
      final start = text.indexOf(open, copied);
      if (start < 0) break;
      final content = start + open.length;
      if (content >= text.length) break;
      final end = text.indexOf(close, content + 1);
      if (end < 0) break;
      buffer
        ..write(text.substring(copied, start))
        ..write(
          replace(
            text.substring(start, end + close.length),
            text.substring(content, end),
            () => _lineTo(text, start),
          ),
        );
      copied = end + close.length;
    }
    if (copied == 0) return text;
    buffer.write(text.substring(copied));
    return buffer.toString();
  }

  String _record(
    String source, {
    required String tex,
    required MathDelimiter delimiter,
  }) {
    final display =
        delimiter == MathDelimiter.bracket ||
        delimiter == MathDelimiter.doubleDollar;
    while (_written.contains('$_next')) {
      _next++;
    }
    final key =
        '${display ? blockTokenPrefix : inlineTokenPrefix}${_next++}'
        '$tokenSuffix';
    _spans[key] = MathSpan(tex: tex, delimiter: delimiter, source: source);
    return key;
  }

  /// Whether [text] contains any token this class produces.
  static bool containsToken(String text) =>
      text.contains(blockTokenPrefix) || text.contains(inlineTokenPrefix);

  /// Replaces each token in [text] using [replace], which receives the
  /// token, its span, and what sets a display token apart, if that is still in
  /// place on both sides (it is consumed with the token when so). Unknown tokens
  /// are kept.
  String replaceTokens(
    String text,
    String Function(String token, MathSpan span, {required FormulaPlace? place})
    replace,
  ) {
    if (!containsToken(text)) return text;
    final out = StringBuffer();
    var copied = 0;
    for (final match in _token.allMatches(text)) {
      final token = match[0]!;
      final span = _spans[token];
      if (span == null) continue;
      var (start, end) = (match.start, match.end);
      var place = span.isDisplay ? _places[token] ?? _atTheMargin : null;
      if (place != null) {
        final from = start - place.before.length;
        if (from >= copied &&
            text.startsWith(place.before, from) &&
            text.startsWith(place.after, end)) {
          start = from;
          end += place.after.length;
        } else {
          place = null;
        }
      }
      out
        ..write(text.substring(copied, start))
        ..write(replace(token, span, place: place));
      copied = end;
    }
    return (out..write(text.substring(copied))).toString();
  }

  /// [text], tokenized, with each display token set apart where it stands: in a
  /// list item, a quote or a note, blank lines at the margin would end that. In a
  /// table's row, which no line can part, it is an inline one. In a section it
  /// stays where it is: that is read on its own.
  ///
  /// [written] is a line of [text] as it is in the answer, code that was hidden
  /// before with it.
  String _setApart(String text, String Function(String line)? written) {
    if (!text.contains(blockTokenPrefix)) return text;
    // An address keeps its formulas hidden, for [restoreAddresses] to put back.
    final lines = text
        .replaceAllMapped(
          _setApartAtTheMargin,
          (match) => match[_spans.containsKey(match[1]) ? 1 : 0]!,
        )
        .replaceAllMapped(_address, (address) => _inline(address[0]!))
        .split('\n');
    final out = StringBuffer();
    final scanner = FenceScanner();
    void read(String line) {
      final shown = restoreAddresses(line);
      (written?.call(shown) ?? shown).split('\n').forEach(scanner.read);
    }

    // A token that ended its line, in a container: what follows it depends on
    // the next line.
    ({String token, FormulaPlace place, FenceScanner words})? last;
    for (var (index, line) in lines.indexed) {
      var margin = '';
      if (last case (:final token, :final place, :final words)?) {
        last = null;
        final blank = '\n${place.margin.trimRight()}';
        read(place.margin.trimRight());
        // A line that went on in the item's or quote's paragraph without being
        // in it still does.
        final goesOn = _goesOnIn(words, line);
        if (goesOn) margin = place.margin;
        final after = goesOn ? '$blank\n$margin' : blank;
        _places[token] = (
          before: place.before,
          after: after,
          margin: place.margin,
          replaced: goesOn ? '${place.replaced}\n' : place.replaced,
        );
        out.write(after);
        if (!goesOn) out.write('\n');
      } else if (index > 0) {
        out.write('\n');
      }

      if (_row.hasMatch(line)) line = _inline(line);
      final displays = _displaysIn(line);
      var from = 0;
      for (final (number, match) in displays.indexed) {
        final token = match[0]!;
        final before = line.substring(from, match.start);
        from = match.end;
        final wasParagraph = scanner.inParagraph;
        read('$margin${before}x');
        out.write(before);
        if (scanner.inSection) {
          out.write(token);
          margin = '';
          continue;
        }
        if (!scanner.inContainer) {
          out.write('\n\n$token\n\n');
          read('');
          margin = '';
          continue;
        }
        margin = scanner.margin;
        final blank = margin.trimRight();
        final lead = !_marksAlone.hasMatch(before)
            ? '\n$blank\n$margin'
            : !wasParagraph || _itemAlone.hasMatch(before)
            ? ''
            : '${before.isEmpty ? blank : ''}\n$margin';
        out
          ..write(lead)
          ..write(token);
        final rest = number + 1 < displays.length ? null : line.substring(from);
        final ends = rest != null && rest.trim().isEmpty;
        final after = '\n$blank\n$margin';
        final place = (
          before: lead,
          after: ends ? '' : after,
          margin: margin,
          replaced: ends ? rest : '',
        );
        _places[token] = place;
        if (ends) {
          last = (token: token, place: place, words: scanner.copy());
          break;
        }
        out.write(after);
        read(blank);
      }
      if (last != null) continue;
      line = line.substring(from);
      out.write(line);
      if (line.isNotEmpty || margin.isEmpty) read('$margin$line');
    }
    return out.toString();
  }

  /// The display tokens in [line]. The answer can have words that look like one.
  List<Match> _displaysIn(String line) => [
    for (final match in _blockToken.allMatches(line))
      if (_spans.containsKey(match[0])) match,
  ];

  /// [text] with its display tokens as inline ones.
  String _inline(String text) => text.replaceAllMapped(_blockToken, (match) {
    final span = _spans.remove(match[0]);
    if (span == null) return match[0]!;
    return _record(
      span.source,
      tex: span.tex,
      delimiter: MathDelimiter.parenthesis,
    );
  });

  /// Whether [line], at the margin, goes on in the paragraph [words] ends with,
  /// that of a container.
  static bool _goesOnIn(FenceScanner words, String line) {
    if (!words.inParagraph || line.trim().isEmpty) return false;
    if (words.place(line).depth > 0 || _marked.hasMatch(line)) return false;
    final after = words.copy();
    return after.read(line) == FenceRole.none &&
        after.inParagraph &&
        after.margin == words.margin;
  }

  static final _setApartAtTheMargin = RegExp(
    '\n\n(${_blockToken.pattern})\n\n',
  );
  static final _marked = RegExp(r'^ {0,3}(?:>|(?:[-*+]|\d{1,9}[.)])[ \t])');
  static final _row = RegExp(r'^(?:[ \t]|>|&gt;)*\|.*\|[ \t]*$');
  static final _marksAlone = RegExp(
    r'^(?:[ \t]|>|&gt;|(?:[-*+]|\d{1,9}[.)])(?=[ \t]))*$',
  );
  static final _itemAlone = RegExp(r'(?:^|[ \t>])(?:[-*+]|\d{1,9}[.)])[ \t]+$');

  /// [text] with every token turned back into the source it replaced,
  /// nested tokens included. Inverts [tokenize] wherever the blank lines
  /// around display tokens are intact.
  String restore(String text) {
    var restored = text;
    // A later pass can match across an earlier token, so a span's source can
    // itself hold tokens; each round peels one level.
    for (var round = 0; round <= _spans.length; round++) {
      if (!containsToken(restored)) break;
      final next = replaceTokens(
        restored,
        (_, span, {required place}) => '${span.source}${place?.replaced ?? ''}',
      );
      if (next == restored) break;
      restored = next;
    }
    return restored;
  }
}

/// What sets a display formula apart where it stands: what is written [before]
/// and [after] its token, blank lines with the marks and the indent of its list
/// item or quote; the [margin] each of its own lines has there; and what of the
/// text [after] has [replaced].
typedef FormulaPlace = ({
  String before,
  String after,
  String margin,
  String replaced,
});

/// A whole `<details ...>` opening tag on one line. The display preparation
/// (`prepareAssistantMarkdown`) has already joined multi-line tags and
/// escaped `<`/`>` inside quoted values.
final _detailsOpening = RegExp(r'<details\b', caseSensitive: false);
final _tagOrLineEnd = RegExp(r'[>\n]');

/// [MathTokenizer.tokenize] over [text] except in fenced code and inside
/// `<details>` opening tags, as the mobile renderer extracts math.
///
/// Code stays as it is. A display token stands apart in the list item or quote
/// that its formula stands in.
///
/// Tool-call attributes carry JSON-encoded arguments and results whose
/// escaped text often looks like LaTeX delimiters (`\[`…`\]`, `$$`). Math
/// tokenizing them would split the tag (issue #677), so they are skipped.
///
/// [written] is a line as it is in the answer, for a [text] that hides its code.
String tokenizeMathOutsideDetailsTags(
  MathTokenizer tokenizer,
  String text, {
  String Function(String line)? written,
}) {
  if (!MathTokenizer.mayContainMath(text)) return text;
  // The code, too, which no formula is taken from.
  tokenizer._keepWritten(text);
  final lines = text.split('\n');
  final fenced = fencedLines(lines);
  if (!fenced.contains(true)) {
    return tokenizer._setApart(_tokenizeOutsideTags(tokenizer, text), written);
  }
  final parts = <String>[];
  for (var first = 0; first < lines.length;) {
    var end = first + 1;
    while (end < lines.length && fenced[end] == fenced[first]) {
      end++;
    }
    final part = lines.sublist(first, end).join('\n');
    parts.add(fenced[first] ? part : _tokenizeOutsideTags(tokenizer, part));
    first = end;
  }
  return tokenizer._setApart(parts.join('\n'), written);
}

String _tokenizeOutsideTags(MathTokenizer tokenizer, String text) {
  final opening = NextInText(text, _detailsOpening);
  final end = NextInText(text, _tagOrLineEnd);
  final buffer = StringBuffer();
  var copied = 0;
  var start = opening.from(0);
  while (start < text.length) {
    final close = end.from(start);
    if (close == text.length) break;
    if (text[close] == '>') {
      buffer
        ..write(tokenizer.tokenize(text.substring(copied, start)))
        ..write(text.substring(start, close + 1));
      copied = close + 1;
    }
    start = opening.from(close);
  }
  if (copied == 0) return tokenizer.tokenize(text);
  buffer.write(tokenizer.tokenize(text.substring(copied)));
  return buffer.toString();
}
