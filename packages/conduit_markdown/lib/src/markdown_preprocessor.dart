import 'package:html_unescape/html_unescape.dart';

import 'markup_blocks.dart';
import 'next_in_text.dart';
import 'fence_repairs.dart';
import 'fences.dart';
import 'reference_definitions.dart';
import 'reference_links.dart';
import 'semantic_details.dart';
import 'spoken_definitions.dart';

/// Content preprocessing, sanitization, and transformation for Markdown.
///
/// Provides:
/// - [normalize] - Prepares content for display (keeps reasoning blocks)
/// - [sanitize] - Cleans content for copy/API (removes reasoning blocks)
/// - [toPlainText] - Converts to plain text for TTS
/// - [softenInlineCode] - Breaks long inline code spans
class ConduitMarkdownPreprocessor {
  const ConduitMarkdownPreprocessor._();

  static final _htmlUnescape = HtmlUnescape();

  // ============================================================
  // Pre-compiled Patterns - Display/Sanitization
  // ============================================================

  static final _labelThenDashRegex = RegExp(
    r'^(\*\*[^\n*]+\*\*.*)\n([ \t]*-{3,}[ \t]*$)',
    multiLine: true,
  );
  static final _atxEnumRegex = RegExp(
    r'^(\s{0,3}#{1,6}[ \t]+\d+)\.([ \t]*)(\S)',
    multiLine: true,
  );
  static final _linkWithTrailingSpaces = RegExp(r'\[[^\]]+\]\([^\)]+\)\s{2,}$');
  static final _linkReferenceDefinition = RegExp(
    r'^[ ]{0,3}\['
    '$notAFootnote'
    r'([^\]\r\n]+)\]:[ \t]*(<[^>\r\n]*>|[^\s\r\n]+)(?:[ \t]+("[^"\r\n]*"|'
    r"'[^'\r\n]*'|\([^)]+\)))?[ \t]*$",
    multiLine: true,
    caseSensitive: false,
  );
  static final _multipleNewlines = RegExp(r'\n{3,}');

  /// All reasoning/thinking blocks.
  static final _reasoningBlocks = [
    MarkupBlock(
      RegExp(r'<details\s+type="(?:reasoning|code_interpreter)"'),
      closing: '</details>',
    ),
    MarkupBlock(
      RegExp(r'<(?:think|thinking|reasoning|reason|thought|Thought)(?=[\s>])'),
      closing: RegExp('</(?:think|thinking|reasoning|reason|thought|Thought)>'),
    ),
    const MarkupBlock(
      '<|begin_of_thought|>',
      hasAttributes: false,
      closing: '<|end_of_thought|>',
    ),
    const MarkupBlock('◁think▷', hasAttributes: false, closing: '◁/think▷'),
  ];
  static final _ttsReasoningDetailsBlocks = [
    MarkupBlock(
      RegExp(r'<details\b', caseSensitive: false),
      heading: RegExp(
        r'\s*<summary>\s*(?:Thought|Thinking|Reasoning)(?:\.{3}|…)?\s*</summary>',
        caseSensitive: false,
      ),
      closing: _detailsClose,
    ),
  ];
  static final _detailsClose = RegExp('</details>', caseSensitive: false);
  static final _attachedDetailsOpen = RegExp(
    r'[^\n]<details(?=[\s/>])',
    caseSensitive: false,
  );
  static final _toolCallsType = RegExp(
    r'''\stype\s*=\s*["']tool_calls["']''',
    caseSensitive: false,
  );
  static final _tagOrLineEnd = RegExp(r'[>\n]');

  /// Case-insensitive `<details` marker used by the open-tag normalizer.
  /// Exact tag-name boundary so custom elements such as `<details-panel>`
  /// are never rewritten.
  static final _detailsTagMarker = RegExp(
    r'<details(?=[\s/>])',
    caseSensitive: false,
  );
  static final _detailsTagHint = RegExp('<details', caseSensitive: false);

  /// Upper bound on how far a spanning `<details` open tag may be joined so a
  /// malformed tag cannot trigger an unbounded scan or a giant concatenated line.
  static const _detailsOpenTagJoinLimit = 256 * 1024;

  /// Aggregate cap on scanning across all `<details` markers in one
  /// [normalize] call, so inputs with many unterminated markers cannot
  /// produce quadratic synchronous work (streaming render freeze).
  static const _detailsOpenTagTotalScanBudget = 1024 * 1024;

  /// Code spans, backtick fences, and tilde fences (`~~~`).
  ///
  /// Tilde fences are masked alongside backtick fences so transforms never
  /// rewrite literal `<details>` examples inside them. CommonMark allows
  /// 0-3 leading spaces and an info string on the opening fence; the closing
  /// fence allows only spaces (up to three), optional trailing whitespace,
  /// and a delimiter run at least as long as the opening one (matched
  /// conservatively as an equal-length run via backreference — a longer
  /// closing run simply leaves the mask open, which is safe).
  static final _codeSpanOrFence = RegExp(
    r'(`+)([\s\S]*?)\1|'
    r'^ {0,3}(~{3,})[^\n]*\n[\s\S]*?^ {0,3}\3~*[ \t]*(?=\n|$)',
    multiLine: true,
  );
  static final _containersOnly = RegExp(
    r'^[ \t]*(?:>[ \t]*|(?:[-*+]|\d{1,9}[.)])[ \t]+)*$',
  );
  static final _fenceStart = RegExp(r'[ ]*(?:`{3,}[^`\n]*\n|~{3})');

  // ============================================================
  // Pre-compiled Patterns - Plain Text (TTS)
  // ============================================================

  static final _codeBlock = RegExp(r'```[^\n]*\n[\s\S]*?```');
  static final _inlineCode = RegExp(r'`([^`]+)`');
  // Paired markdown formatting - only unambiguous markers for TTS
  // Single * and _ are skipped as they're ambiguous (math, variable names)
  static final _boldItalic = RegExp(r'\*\*\*([^*]+)\*\*\*');
  static final _bold = RegExp(r'\*\*([^*]+)\*\*');
  static final _strikethrough = RegExp(r'~~([^~]+)~~');
  // Single asterisk italic: only at word boundaries (space or line start/end)
  static final _italicAsterisk = RegExp(r'(?:^|\s)\*([^*\s]+)\*(?=\s|$)');
  // Single underscore italic: only when surrounded by spaces (not in identifiers)
  static final _italicUnderscore = RegExp(r'(?:^|\s)_([^_\s]+)_(?=\s|$)');
  static final _heading = RegExp(r'^#{1,6}\s+', multiLine: true);
  static final _listMarker = RegExp(
    r'^[\s]*(?:[-*+]|\d+\.)\s+',
    multiLine: true,
  );
  static final _blockquote = RegExp(r'^>\s*', multiLine: true);
  static final _horizontalRule = RegExp(
    r'^[\s]*[-*_]{3,}[\s]*$',
    multiLine: true,
  );

  /// Comprehensive emoji pattern for TTS cleanup.
  static final _emoji = RegExp(
    r'[\u{1F600}-\u{1F64F}]|' // Emoticons
    r'[\u{1F300}-\u{1F5FF}]|' // Misc Symbols and Pictographs
    r'[\u{1F680}-\u{1F6FF}]|' // Transport and Map
    r'[\u{1F1E0}-\u{1F1FF}]|' // Flags
    r'[\u{2600}-\u{26FF}]|' // Misc symbols
    r'[\u{2700}-\u{27BF}]|' // Dingbats
    r'[\u{1F900}-\u{1F9FF}]|' // Supplemental Symbols
    r'[\u{1FA00}-\u{1FA6F}]|' // Chess, cards
    r'[\u{1FA70}-\u{1FAFF}]|' // Symbols Extended-A
    r'[\u{FE00}-\u{FE0F}]|' // Variation Selectors
    r'[\u{1F018}-\u{1F270}]|' // Various
    r'[\u{238C}-\u{2454}]|' // Misc Technical
    r'[\u{20D0}-\u{20FF}]', // Combining Diacritical Marks
    unicode: true,
  );
  static final _whitespace = RegExp(r'\s+');

  // ============================================================
  // Public API
  // ============================================================

  /// Normalizes content for Markdown display.
  ///
  /// - Strips link reference definitions (including OpenAI annotations), and
  ///   gives each link that names one its address
  /// - Fixes common LLM fence issues
  /// - Preserves reasoning blocks for collapsible UI rendering
  static String normalize(String input) {
    if (input.isEmpty) return input;

    var output = input.contains('\r') ? input.replaceAll('\r\n', '\n') : input;

    // Before anything reads the output in a tag's value as the answer's text.
    output = withWholeOpeners(output);

    output = _stripLinkReferenceDefinitions(output);

    // Fix fence issues
    output = repairFences(output);

    // Fix Setext heading false positives
    if (output.contains('**') && output.contains('---')) {
      output = output.replaceAllMapped(
        _labelThenDashRegex,
        (match) => '${match[1]}\n\n${match[2]}',
      );
    }

    // Fix numeric heading parsing
    if (output.contains('#')) {
      output = output.replaceAllMapped(
        _atxEnumRegex,
        (match) => '${match[1]}.\u200C${match[2]}${match[3]}',
      );
    }

    // Separate consecutive links
    output = _separateConsecutiveLinks(output);

    // Nest `1) Step` + unindented `- detail` runs the way the model meant.
    output = _nestBulletsUnderOrderedItems(output);

    // An opening `<details ...>` tag whose quoted attribute values contain
    // real newlines (legal in HTML) has no `>` on its first line, so the
    // per-line block parser never matches it and the whole block renders as
    // raw text.
    //
    // Order matters: join first (finds the quote-balanced `>` across lines),
    // then escape any bare `<`/`>` inside the tag's quoted values so the tag
    // regex reaches the real end-of-tag. Escaping first would miss spanning
    // tags, and joining without escaping would leave a raw `<`/`>` (e.g. an
    // unescaped `<br>` from a result value) acting as a false tag terminator.
    //
    // The escaper cannot use `_detailsOpenTagSingleLine` for its match: that
    // regex stops at the first raw `>`, so multiple raw `<`/`>` in quoted
    // values only get escaped up to the first one. Instead, both transforms
    // run in one quote-aware scan that locates the true end-of-tag (the first
    // `>` outside quotes), joins if needed, and escapes quoted values.
    // Everything operates outside code spans and fences.
    //
    // The same masked pass drops a trailing semantic opener that was cut off
    // before its `>` (an interrupted stream saved mid-tag), which the block
    // parser could only show as raw text.
    if (output.contains('<') && _detailsTagHint.hasMatch(output)) {
      output = _maskCodeAndTransform(
        output,
        (masked, _) =>
            _dropTruncatedSemanticOpener(_normalizeDetailsOpenTags(masked)),
      );
    }

    // Raw model output can attach Open WebUI's tool-call block directly to
    // answer text. Put it on a Markdown block boundary without rewriting
    // literal examples inside code spans or fences.
    if (output.contains('<') && _attachedToolCalls(output).isNotEmpty) {
      output = _maskCodeAndTransform(
        output,
        (masked, _) => _detachToolCalls(masked),
      );
    }

    return output;
  }

  /// Removes Markdown link reference definitions while keeping other content.
  ///
  /// This is a cheaper targeted transform than [normalize] for callers that
  /// only need to hide reference-definition lines from display.
  static String stripLinkReferenceDefinitions(String input) {
    if (input.isEmpty || !input.contains(']:')) {
      return input;
    }
    return _stripLinkReferenceDefinitions(input.replaceAll('\r\n', '\n'));
  }

  /// Sanitizes content for clipboard copy or API submission.
  ///
  /// - Strips link reference definitions (including OpenAI annotations), and
  ///   gives each link that names one its address
  /// - Strips reasoning/thinking blocks
  /// - Normalizes whitespace
  ///
  /// With [wordsOnly], for speech and previews, such a link is its words.
  static String sanitize(String input, {bool wordsOnly = false}) {
    if (input.isEmpty) return input;

    return input
        .replaceAll('\r\n', '\n')
        .transform(
          (content) =>
              _stripLinkReferenceDefinitions(content, wordsOnly: wordsOnly),
        )
        .transform(
          (content) => _withoutBlocksOutsideCode(content, _reasoningBlocks),
        )
        .replaceAll(_multipleNewlines, '\n\n')
        .trim();
  }

  /// Whether clipboard sanitization leaves any text.
  ///
  /// Ordinary leading text survives every clipboard rule. Only markup,
  /// reference definitions and entities can remove or decode that prefix.
  /// A plain final line also survives when no block can close after it. A
  /// final `)` can close a reference definition whose parenthesized title
  /// started on an earlier line, so that line takes the full check.
  static bool hasClipboardText(String input) {
    final leadingText = input.trimLeft();
    if (leadingText.isEmpty) return false;
    if (!'<◁[&'.contains(leadingText[0])) return true;
    final trailingText = leadingText.trimRight();
    final lastLine = trailingText
        .substring(trailingText.lastIndexOf('\n') + 1)
        .trimLeft();
    if (!'<◁[&'.contains(lastLine[0]) &&
        !lastLine.contains('<') &&
        !lastLine.contains('◁') &&
        !lastLine.endsWith(')')) {
      return true;
    }
    return sanitizeForClipboard(input).isNotEmpty;
  }

  /// Sanitizes message content for copying while omitting internal tool calls.
  ///
  /// Tool-call markup inside code spans is preserved so documentation and
  /// examples are copied faithfully. Ordinary `<details>` blocks are also left
  /// untouched.
  ///
  /// [unescape] takes off the escapes of what is left; without it, all of them
  /// go, also those that code has as it was written.
  static String sanitizeForClipboard(
    String input, {
    String Function(String text)? unescape,
  }) {
    if (input.isEmpty) return input;

    final sanitized = sanitize(input);
    return _withoutBlocksOutsideCode(sanitized, toolCallBlocks)
        // Stored assistant content is HTML-escaped for the renderer; the
        // clipboard needs the literal text back (`"` not `&quot;`). API
        // replay deliberately does NOT decode — it cannot distinguish
        // model-typed entities from presentation escaping.
        .transform(unescape ?? _htmlUnescape.convert)
        .replaceAll(_multipleNewlines, '\n\n')
        .trim();
  }

  /// Converts markdown to plain text for text-to-speech.
  static String toPlainText(String input) {
    if (input.trim().isEmpty) return '';

    return sanitize(input, wordsOnly: true)
        .transform((text) => withoutBlocks(text, _ttsReasoningDetailsBlocks))
        .transform((text) => withoutBlocks(text, toolCallBlocks))
        .replaceAll(_codeBlock, '') // Remove code blocks
        .replaceAllMapped(_inlineCode, (m) => m[1] ?? '') // Keep code text
        .transform(_withoutImages)
        .transform(_inlineLinksAsTheirText)
        // Strip paired markdown formatting (preserves lone * and _ in text)
        .replaceAllMapped(_boldItalic, (m) => m[1] ?? '')
        .replaceAllMapped(_bold, (m) => m[1] ?? '')
        .replaceAllMapped(_strikethrough, (m) => m[1] ?? '')
        .replaceAllMapped(_italicAsterisk, (m) => ' ${m[1] ?? ''}')
        .replaceAllMapped(_italicUnderscore, (m) => ' ${m[1] ?? ''}')
        .replaceAll(_heading, '') // Strip # markers
        .replaceAll(_listMarker, '') // Strip list markers
        .replaceAll(_blockquote, '') // Strip > markers
        .replaceAll(_horizontalRule, '') // Remove ---
        .transform(_withoutTags)
        .transform(_htmlUnescape.convert) // Decode entities
        .replaceAll(_emoji, '') // Remove emojis
        .replaceAll(_whitespace, ' ') // Normalize whitespace
        .trim();
  }

  /// Cleans assistant output the way OpenWebUI does before TTS playback.
  ///
  /// This intentionally does less than [toPlainText]: it removes common
  /// markdown formatting and emojis while preserving newline boundaries so
  /// downstream chunk splitting matches OpenWebUI.
  static String cleanText(String input) {
    final trimmed = input.trim();
    if (trimmed.isEmpty) return '';

    // Presentation content is HTML-escaped for the renderer; TTS must speak
    // the literal text (`"` not "ampersand quot semicolon").
    return _htmlUnescape.convert(_openWebUiCleanText(trimmed)).trim();
  }

  /// [reply], which may still be [growing], without the reference definitions
  /// that the chat hides, for speaking it as it comes ([withoutDefinitions]).
  /// What looks like one in code is code.
  ///
  /// A link keeps the form it was written in, so what was said of it stays the
  /// same when its definition arrives.
  static String replyToSpeak(String reply, {required bool growing}) =>
      reply.contains('[')
      ? _maskCodeAndTransform(
          reply.replaceAll('\r\n', '\n'),
          (text, unmask) => withoutDefinitions(
            text,
            atMargin: _linkReferenceDefinition,
            asWritten: unmask,
            growing: growing,
          ),
        )
      : reply;

  /// Removes all `<details>` blocks the way OpenWebUI does outside code spans.
  static String removeAllDetails(String input) {
    if (input.isEmpty) return input;

    return _withoutBlocksOutsideCode(input, detailsBlocks);
  }

  /// Breaks long inline code spans for better wrapping.
  static String softenInlineCode(String input, {int chunkSize = 24}) {
    if (input.length <= chunkSize) return input;

    final buffer = StringBuffer();
    for (var i = 0; i < input.length; i++) {
      buffer.write(input[i]);
      if ((i + 1) % chunkSize == 0) {
        buffer.write('\u200B');
      }
    }
    return buffer.toString();
  }

  // ============================================================
  // Private Helpers
  // ============================================================

  /// Models often write a numbered step followed directly by its details as
  /// unindented bullets:
  ///
  /// ```text
  /// 1) Prepare the soil
  /// - Loosen the top layer.
  /// - Mix in compost.
  /// ```
  ///
  /// CommonMark reads the bullets as a separate top-level list (the marker is
  /// not indented past `1) `), which renders them flat beside the step with a
  /// list gap in between. Indent such a bullet run to the step's content
  /// column so it nests under the step, as the author intended.
  ///
  /// The rewrite only touches a bullet run that starts on the line right
  /// after a numbered item (or its wrapped continuation) at the same marker
  /// indent, and stops at the first blank line, so it never crosses a
  /// paragraph break (which keeps it stable under incremental streaming
  /// preparation, whose checkpoints sit on blank lines). Fenced code is left
  /// alone.
  static String _nestBulletsUnderOrderedItems(String input) {
    if (!_orderedItemGate.hasMatch(input) || !_bulletItemGate.hasMatch(input)) {
      return input;
    }

    final lines = input.split('\n');
    final fences = fenceRoles(lines);
    // Marker indent and content column of the numbered item that owns the
    // current run of lines, if any.
    int? orderedMarkerIndent;
    int? orderedContentColumn;
    // Indent of the first nested bullet and the spaces added to the run.
    int? nestBulletIndent;
    String? nestPrefix;
    // What was added to the line that opened the fence, and is to its code.
    var codePrefix = '';
    var changed = false;

    void reset() {
      orderedMarkerIndent = null;
      orderedContentColumn = null;
      nestBulletIndent = null;
      nestPrefix = null;
    }

    /// The spaces that [line], no code, is moved in by.
    String nest(String line, {required bool opensFence}) {
      if (line.trim().isEmpty) {
        reset();
        return '';
      }
      final indent = _leadingIndent(line);
      final ordered = _orderedItemLine.firstMatch(line);
      if (ordered != null &&
          (nestBulletIndent == null || indent <= nestBulletIndent!) &&
          !ordered[3]!.contains('\t')) {
        orderedMarkerIndent = ordered[1]!.length;
        orderedContentColumn =
            orderedMarkerIndent! + ordered[2]!.length + ordered[3]!.length;
        nestBulletIndent = null;
        nestPrefix = null;
        return '';
      }

      final isBullet = _isBulletLine(line);
      final startsBlock =
          _blockStartLine.hasMatch(line) || opensFence && !isBullet;
      final prefix = nestPrefix;
      if (prefix != null) {
        if (indent > nestBulletIndent! ||
            (indent == nestBulletIndent && isBullet)) {
          // A sibling bullet, or content nested deeper inside one.
          return prefix;
        }
        // Anything else is lazy paragraph continuation, which joins the
        // nested item's paragraph without indentation.
        if (startsBlock) reset();
        return '';
      }

      final bullet = isBullet ? _bulletItemLine.firstMatch(line) : null;
      if (bullet != null &&
          orderedMarkerIndent != null &&
          bullet[1]!.length == orderedMarkerIndent) {
        nestBulletIndent = bullet[1]!.length;
        return nestPrefix =
            ' ' * (orderedContentColumn! - orderedMarkerIndent!);
      }
      if (startsBlock) reset();
      return '';
    }

    for (final (index, line) in lines.indexed) {
      final fence = fences[index];
      final String added;
      if (fence == FenceRole.code || fence == FenceRole.closing) {
        added = line.trim().isEmpty ? '' : codePrefix;
        // Behind code of its own a numbered item takes in no bullets.
        if (codePrefix.isEmpty) reset();
      } else {
        added = nest(line, opensFence: fence == FenceRole.opening);
        codePrefix = added;
      }
      if (added.isEmpty) continue;
      lines[index] = '$added$line';
      changed = true;
    }

    return changed ? lines.join('\n') : input;
  }

  static bool _isBulletLine(String line) =>
      _bulletItemLine.hasMatch(line) && !_blockStartLine.hasMatch(line);

  static int _leadingIndent(String line) {
    var width = 0;
    for (var index = 0; index < line.length; index += 1) {
      final char = line.codeUnitAt(index);
      if (char == 0x20) {
        width += 1;
      } else if (char == 0x09) {
        width += 4 - (width % 4);
      } else {
        break;
      }
    }
    return width;
  }

  static final _orderedItemGate = RegExp(
    r'^ {0,3}\d{1,9}[.)][ \t]',
    multiLine: true,
  );
  static final _bulletItemGate = RegExp(r'^ {0,3}[-*+][ \t]', multiLine: true);
  static final _orderedItemLine = RegExp(r'^( {0,3})(\d{1,9}[.)])([ \t]+)\S');
  static final _bulletItemLine = RegExp(r'^( {0,3})[-*+][ \t]+\S');

  /// Lines that start a new block instead of continuing a paragraph.
  static final _blockStartLine = RegExp(
    r'^ {0,3}(?:#{1,6}(?:[ \t]|$)|>|\||<[A-Za-z/!]|([-*_])(?:[ \t]*\1){2,}[ \t]*$)',
  );

  static String _separateConsecutiveLinks(String input) {
    if (!input.contains('](')) return input;
    final lines = input.split('\n');
    if (lines.length <= 1) return input;

    final buffer = StringBuffer();
    for (var i = 0; i < lines.length; i++) {
      final line = lines[i];
      buffer.write(line);
      if (i < lines.length - 1) buffer.write('\n');
      if (_linkWithTrailingSpaces.hasMatch(line)) buffer.write('\n');
    }
    return buffer.toString();
  }

  /// True when [input] contains a line shaped like a Markdown link reference
  /// definition.
  ///
  /// This is the exact trigger for [_stripLinkReferenceDefinitions]'s global
  /// rewrite (strip + newline collapse + trim), so the incremental streaming
  /// preparation engine gates on the same predicate: whenever this is false,
  /// normalization is guaranteed to have no non-local effects from reference
  /// definitions. A bare `contains(']:')` was previously used for both, which
  /// forced full re-preparation for any message merely mentioning `]:` (for
  /// example inside code).
  static bool hasLinkReferenceDefinitionLine(String input) =>
      input.contains(']:') && _linkReferenceDefinition.hasMatch(input);

  /// Strips Markdown link reference definitions outside code spans, but no
  /// line that only looks like one ([definitionsToHide]). A link that names one
  /// takes its address along ([linkByReference]).
  static String _stripLinkReferenceDefinitions(
    String input, {
    bool wordsOnly = false,
  }) {
    if (!hasLinkReferenceDefinitionLine(input)) return input;

    final stripped = _maskCodeAndTransform(input, (content, unmask) {
      final kept = StringBuffer();
      final references = <String, Reference>{};
      var end = 0;
      for (final (:line, end: lineEnd) in definitionsToHide(
        content,
        _linkReferenceDefinition.allMatches(content),
        asWritten: unmask,
      )) {
        kept.write(content.substring(end, line.start));
        end = lineEnd;
        // A bare `#` is a pipe's marker and leads nowhere.
        if (line[2] == '#') continue;
        final reference = inlineReference(line[2]!, line[3] ?? '');
        if (reference == null) continue;
        references.putIfAbsent(
          referenceName(unmask(line[1]!)),
          () => reference,
        );
      }
      kept.write(content.substring(end));
      return linkByReference(
        kept.toString(),
        references,
        unmask: unmask,
        wordsOnly: wordsOnly,
      );
    });
    return stripped.replaceAll(_multipleNewlines, '\n\n').trim();
  }

  /// [input] with each link that names a definition anywhere in it as one with
  /// that address of its own, and without the definitions: for a text that is
  /// drawn in parts.
  static String withOwnAddresses(String input) =>
      _stripLinkReferenceDefinitions(input.replaceAll('\r\n', '\n'));

  static String _openWebUiCleanText(String input) {
    return _openWebUiRemoveFormattings(_removeEmojis(input.trim()));
  }

  static String _withoutBlocksOutsideCode(
    String input,
    List<MarkupBlock> kinds,
  ) {
    // These rules require a markup opener. Probe only for its marker: matching
    // a full block before masking would also scan literal tags inside code.
    if (!input.contains('<') && !input.contains('◁')) return input;
    return _maskCodeAndTransform(
      input,
      (content, _) => withoutBlocks(content, kinds),
    );
  }

  /// Where a tool-call block's opening tag, all of it up to its type on one
  /// line, directly follows other text on its line.
  static Iterable<int> _attachedToolCalls(String input) sync* {
    final end = NextInText(input, _tagOrLineEnd);
    final type = NextInText(input, _toolCallsType);
    for (final match in _attachedDetailsOpen.allMatches(input)) {
      final at = type.from(match.end);
      // The blank before the type may be the line break itself.
      if (at < input.length && at <= end.from(match.end)) yield match.start + 1;
    }
  }

  static String _detachToolCalls(String input) {
    final buffer = StringBuffer();
    var copied = 0;
    for (final start in _attachedToolCalls(input)) {
      buffer
        ..write(input.substring(copied, start))
        ..write('\n\n');
      copied = start;
    }
    buffer.write(input.substring(copied));
    return buffer.toString();
  }

  /// Case-insensitive `String.indexOf` for `<details` starting at [start].
  /// Returns -1 when not found.
  static int _nextDetailsMarker(String input, int start) {
    if (start >= input.length) return -1;
    for (final match in _detailsTagMarker.allMatches(input, start)) {
      return match.start;
    }
    return -1;
  }

  /// Masks code spans/fences and restores them after [transform] runs, so the
  /// transform never rewrites literal examples inside code. It gets a function
  /// that shows the code in a part of its text, too.
  static String _maskCodeAndTransform(
    String input,
    String Function(String masked, String Function(String part) unmask)
    transform,
  ) {
    final codeSpans = <String>[];
    var marker = '\u0000conduit-code-span-';
    while (input.contains(marker)) {
      marker = '\u0000$marker';
    }

    final masked = input.replaceAllMapped(_codeSpanOrFence, (match) {
      final index = codeSpans.length;
      codeSpans.add(match[0] ?? '');
      // A block says so: what stands under it is no part of a paragraph.
      final block =
          match[0]!.startsWith(_fenceStart) &&
          _containersOnly.hasMatch(
            input.substring(
              match.start == 0
                  ? 0
                  : input.lastIndexOf('\n', match.start - 1) + 1,
              match.start,
            ),
          );
      return '$marker$index${block ? '\u0001' : ''}\u0000';
    });
    // Restore every placeholder in one pass; a replaceAll per span rescans
    // the whole buffer K times. Placeholders inside removed matches no longer
    // exist, so only code from the retained content is restored.
    final placeholder = RegExp('${RegExp.escape(marker)}(\\d+)\u0001?\u0000');
    String unmask(String part) => codeSpans.isEmpty
        ? part
        : part.replaceAllMapped(placeholder, (match) {
            final index = int.parse(match[1]!);
            return index < codeSpans.length ? codeSpans[index] : match[0]!;
          });
    return unmask(transform(masked, unmask));
  }

  /// [dropTruncatedSemanticDetailsOpener] on code-masked content. A tag that
  /// would swallow masked code is not a stream cut mid-tag, so it stays.
  static String _dropTruncatedSemanticOpener(String masked) {
    final dropped = dropTruncatedSemanticDetailsOpener(masked);
    if (dropped.length == masked.length) return masked;
    return masked.contains('\u0000', dropped.length) ? masked : dropped;
  }

  /// Normalizes `<details ...>` opening tags in one quote-aware scan:
  ///
  /// 1. **Join** — an opening tag whose quoted attribute values contain real
  ///    newlines (legal in HTML) has no `>` on its first line, so the per-line
  ///    block parser can't see it. The scan walks from `<details` to the first
  ///    `>` *outside quotes* and folds any newlines inside the tag.
  /// 2. **Escape** — raw `<`/`>` inside quoted attribute values (e.g. an
  ///    unescaped `<br>` from a scraped tool result) would otherwise masquerade
  ///    as tag terminators and cause the block parser to truncate the attribute
  ///    list. They become `&lt;`/`&gt;`.
  ///
  /// Both steps need the same true end-of-tag (first unquoted `>`) — a regex
  /// like `<details\b[^>\n]*>` stops at the first raw `>` and would only
  /// repair part of the tag, so this runs as a single state-machine pass.
  /// Tag matching is case-insensitive to match [DetailsBlockSyntax] behavior.
  static String _normalizeDetailsOpenTags(String input) {
    if (!_detailsTagMarker.hasMatch(input)) {
      return input;
    }
    // Fast path: nothing to do when no newlines/raw angles exist anywhere.
    final hasNewlines = input.contains('\n');
    final hasRawAngles = input.contains('<') || input.contains('>');
    if (!hasNewlines && !hasRawAngles) {
      return input;
    }

    final buffer = StringBuffer();
    var copyFrom = 0;
    var searchFrom = 0;
    var scannedTotal = 0;
    while (true) {
      final idx = _nextDetailsMarker(input, searchFrom);
      if (idx == -1) break;

      buffer.write(input.substring(copyFrom, idx));

      // Quote-aware scan to this tag's true end-of-tag. A quote character
      // only opens an attribute value right after `=` (optionally with
      // whitespace between them, as HTML permits), so apostrophes and
      // quotes in prose or unquoted contexts (e.g. "It's") cannot corrupt
      // the quote state. Single- and double-quoted values are both tracked;
      // HTML attribute values have no backslash escaping.
      var pos = idx;
      String? quote;
      var awaitingValue = false;
      var end = -1;
      final scanLimit =
          idx + (hasNewlines ? _detailsOpenTagJoinLimit : 64 * 1024);
      while (pos < input.length && pos < scanLimit) {
        final ch = input[pos];
        if (quote != null) {
          if (ch == quote) quote = null;
        } else if (ch == '"' || ch == "'") {
          if (awaitingValue) {
            quote = ch;
            awaitingValue = false;
          }
        } else if (ch == '=') {
          awaitingValue = true;
        } else if (ch == ' ' || ch == '\t' || ch == '\n' || ch == '\r') {
          // Keep any pending "awaiting value" state across whitespace.
        } else {
          awaitingValue = false;
        }
        if (quote == null && ch == '>') {
          end = pos;
          break;
        } else if (quote == null &&
            ch == '\n' &&
            pos > idx + 16 * 1024 &&
            !hasNewlines) {
          // Not actually a spanning-tag context; bail out to avoid leaking an
          // unterminated `<details` string across the whole buffer.
          break;
        }
        pos++;
      }
      scannedTotal += pos - idx + 1;
      if (scannedTotal > _detailsOpenTagTotalScanBudget) {
        // Aggregate budget exhausted: stop normalizing and copy the rest
        // verbatim so pathological input degrades to linear work. Resume
        // marker discovery past this tag on the next normalize() flush.
        buffer.write(input.substring(idx));
        return buffer.toString();
      }
      if (end != -1) {
        final tag = input.substring(idx, end + 1);
        // One that took in its section's end found the quote of other words.
        if (_detailsClose.hasMatch(tag) &&
            !tag.contains('\u0000') &&
            !_attributesAlone.hasMatch(tag) &&
            _bodyBehindTag.matchAsPrefix(input, end + 1) == null) {
          end = -1;
        }
      }
      if (end == -1) {
        if (_endOfUnfinished(input, idx) case final last?
            when pos < scanLimit) {
          buffer.write(
            input
                .substring(idx, last)
                .replaceAll('<', '&lt;')
                .replaceAll('>', '&gt;'),
          );
          searchFrom = copyFrom = last;
          continue;
        }
        // Unterminated tag — copy verbatim and continue after the marker.
        buffer.write(input.substring(idx, idx + '<details'.length));
        searchFrom = idx + '<details'.length;
        copyFrom = searchFrom;
        continue;
      }

      final tag = input.substring(idx, end + 1);
      if (tag.contains('\n')) {
        // Join: fold the newlines so the per-line parser can match the tag.
        buffer.write(_escapeAnglesInQuotedValues(tag.replaceAll('\n', ' ')));
      } else {
        buffer.write(_escapeAnglesInQuotedValues(tag));
      }
      searchFrom = end + 1;
      copyFrom = end + 1;
    }
    buffer.write(input.substring(copyFrom));
    return buffer.toString();
  }

  /// [input] with each of [spreadSemanticOpeners] on one line, but in fenced
  /// code, as that is once mended ([readFences]): there it is an example.
  static String withWholeOpeners(String input) =>
      withWholeSemanticOpeners(input, (whole) {
        final lines = readFences(whole).lines;
        return (line) => lines[line] == FencedLine.none;
      });

  /// Where the section ends that a tag at [start] opens whose value never does,
  /// if it is to be text: a `>` in the value would end the tag, and what is
  /// before it be lost. Open WebUI reads one that ends its line as the tag's.
  ///
  /// Null with masked code before that end, which can have the value's quote.
  static int? _endOfUnfinished(String input, int start) {
    if (_angleInLine.matchAsPrefix(input, start) == null) return null;
    final end = _detailsClose.allMatches(input, start).firstOrNull?.end;
    return end == null || input.substring(start, end).contains('\u0000')
        ? null
        : end;
  }

  static final _angleInLine = RegExp(
    r'<details(?:(?!</details)[^>])*(?:</details|>[^\n])',
    caseSensitive: false,
  );

  /// A tag with no word behind a closing quote, as other words' quote has.
  static final _attributesAlone = RegExp(
    r'^<details(?:\s+(?:open|[\w:-]+\s*=\s*'
    r'''(?:"[^"]*"|'[^']*'|[^\s"'>]+)))*\s*>$''',
    caseSensitive: false,
  );

  static final _bodyBehindTag = RegExp(r'[ \t]*(?:\n|$|<summary>)');

  /// Escapes raw `<`/`>` inside the quoted attribute values of a single-line
  /// `<details ...>` opening tag so the tag regex reaches the real
  /// end-of-tag instead of truncating at the first `>` (which silently drops
  /// attributes like `result`). Both single- and double-quoted values are
  /// tracked; a quote opens a value right after `=` (whitespace between them
  /// is permitted, as in HTML), so stray apostrophes cannot corrupt the
  /// state. HTML attribute values have no backslash escaping.
  static String _escapeAnglesInQuotedValues(String tag) {
    String? quote;
    var awaitingValue = false;
    var changed = false;
    final buffer = StringBuffer();
    for (var i = 0; i < tag.length; i++) {
      final ch = tag[i];
      if (quote != null) {
        if (ch == quote) quote = null;
        if (ch == '<') {
          buffer.write('&lt;');
          changed = true;
          continue;
        }
        if (ch == '>') {
          buffer.write('&gt;');
          changed = true;
          continue;
        }
      } else if (ch == '"' || ch == "'") {
        if (awaitingValue) {
          quote = ch;
          awaitingValue = false;
        }
      } else if (ch == '=') {
        awaitingValue = true;
      } else if (ch == ' ' || ch == '\t' || ch == '\n' || ch == '\r') {
        // Keep any pending "awaiting value" state across whitespace.
      } else {
        awaitingValue = false;
      }
      buffer.write(ch);
    }
    return changed ? buffer.toString() : tag;
  }

  static String _removeEmojis(String input) {
    return input.replaceAll(_emoji, '');
  }

  /// [input] with every link and image, `[text](address)` or `[text][label]`,
  /// as its text. As a pattern this ran to the end of the text at each `[`
  /// that nothing closes.
  static String _linksAsTheirText(String input) {
    final opening = NextInText(input, '[');
    final bracket = NextInText(input, ']');
    final parenthesis = NextInText(input, ')');
    final buffer = StringBuffer();
    var copied = 0;
    var open = opening.from(0);
    while (open < input.length) {
      final textEnd = bracket.from(open + 1);
      final target = textEnd + 1;
      if (target >= input.length) break;
      final close = switch (input[target]) {
        '(' => parenthesis.from(target + 1),
        '[' => bracket.from(target + 1),
        _ => input.length,
      };
      final emptyAddress = input[target] == '(' && close == target + 1;
      if (close == input.length || emptyAddress) {
        open = opening.from(open + 1);
        continue;
      }
      final isImage = open > copied && input[open - 1] == '!';
      buffer
        ..write(input.substring(copied, isImage ? open - 1 : open))
        ..write(input.substring(open + 1, textEnd));
      copied = close + 1;
      open = opening.from(copied);
    }
    if (copied == 0) return input;
    buffer.write(input.substring(copied));
    return buffer.toString();
  }

  static String _withoutImages(String input) =>
      _replaceInlineLinks(input, '![', (text) => '');

  static String _inlineLinksAsTheirText(String input) =>
      _replaceInlineLinks(input, '[', (text) => text.isEmpty ? null : text);

  /// [input] with every `[text](address)` after [open] replaced by what
  /// [shown] makes of its text, or left where that is null.
  static String _replaceInlineLinks(
    String input,
    String open,
    String? Function(String text) shown,
  ) {
    final opening = NextInText(input, open);
    final bracket = NextInText(input, ']');
    final parenthesis = NextInText(input, ')');
    final buffer = StringBuffer();
    var copied = 0;
    var start = opening.from(0);
    while (start < input.length) {
      final textStart = start + open.length;
      final textEnd = bracket.from(textStart);
      if (textEnd == input.length) break;
      if (input.startsWith('(', textEnd + 1)) {
        final close = parenthesis.from(textEnd + 2);
        if (close == input.length) break;
        final text = shown(input.substring(textStart, textEnd));
        if (close > textEnd + 2 && text != null) {
          buffer
            ..write(input.substring(copied, start))
            ..write(text);
          copied = close + 1;
          start = opening.from(copied);
          continue;
        }
      }
      start = opening.from(start + 1);
    }
    if (copied == 0) return input;
    buffer.write(input.substring(copied));
    return buffer.toString();
  }

  /// [input] without anything between a `<` and the next `>`.
  static String _withoutTags(String input) {
    final opening = NextInText(input, '<');
    final closing = NextInText(input, '>');
    final buffer = StringBuffer();
    var copied = 0;
    var start = opening.from(0);
    while (start < input.length) {
      final close = closing.from(start + 1);
      if (close == input.length) break;
      if (close == start + 1) {
        start = opening.from(close);
        continue;
      }
      buffer.write(input.substring(copied, start));
      copied = close + 1;
      start = opening.from(copied);
    }
    if (copied == 0) return input;
    buffer.write(input.substring(copied));
    return buffer.toString();
  }

  static String _openWebUiRemoveFormattings(String input) {
    return input
        .replaceAll(_codeBlock, '')
        .replaceAll(RegExp(r'^\|.*\|$', multiLine: true), '')
        .replaceAllMapped(RegExp(r'(?:\*\*|__)(.*?)(?:\*\*|__)'), (m) {
          return m[1] ?? '';
        })
        .replaceAllMapped(RegExp(r'(?:[*_])(.*?)(?:[*_])'), (m) {
          return m[1] ?? '';
        })
        .replaceAllMapped(_strikethrough, (m) => m[1] ?? '')
        .replaceAllMapped(_inlineCode, (m) => m[1] ?? '')
        .transform(_linksAsTheirText)
        // A footnote's words are text, its number is not.
        .replaceAll(RegExp(r'^[ \t]*\[\^[^\]]*\]:[ \t]*', multiLine: true), '')
        .replaceAll(_heading, '')
        .replaceAll(_listMarker, '')
        .replaceAll(RegExp(r'^\s*>[> ]*', multiLine: true), '')
        .replaceAll(RegExp(r'^\s*:\s+', multiLine: true), '')
        .replaceAll(RegExp(r'\[\^[^\]]*\]'), '')
        .replaceAll(RegExp(r'\n{2,}'), '\n');
  }
}

/// Extension for chaining string transformations.
extension _StringTransform on String {
  String transform(String Function(String) fn) => fn(this);
}
