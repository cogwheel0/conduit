import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/views/code_block.dart';
import 'package:conduit_core/features/chat/views/latex_preprocessor.dart';
import 'package:conduit_core/features/web_embed/chart_markup.dart';
import 'package:conduit_core/features/web_embed/web_embed_document.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/utils/source_presentation.dart';
import 'package:conduit_core/utils/source_reference_helper.dart';
import 'package:conduit_markdown/conduit_markdown.dart';
import 'package:test/test.dart';

typedef _Json = Map<String, dynamic>;

_Json _fixture(String name) =>
    jsonDecode(File('test/fixtures/$name.json').readAsStringSync()) as _Json;

List<_Json> _cases(_Json file, String key) => (file[key] as List).cast<_Json>();

void main() {
  final code = _fixture('transcript/code_blocks');
  for (final c in _cases(code, 'cases')) {
    test('fence ${c['language']} with ${c['code']}', () {
      final block = classifyCodeBlock(
        c['language'] as String,
        c['code'] as String,
      );
      check(block.language).equals(c['language'] as String);
      check(block.blockKind.name).equals(c['kind'] as String);
      check(block.inlinePreview).equals(c['inline'] as bool);
    });
  }
  test('highlight grammars and token roles', () {
    for (final entry in (code['grammars'] as _Json).entries) {
      check(codeHighlightLanguage(entry.key)).equals(entry.value as String);
    }
    check(codeTokenRoles.map((key, role) => MapEntry(key, role.name)))
        .deepEquals(code['tokenRoles']);
  });
  for (final c in _cases(code, 'limits')) {
    test('highlight limit $c', () {
      check(
        renderCodeAsPlainText(
          highlightLanguage: c['grammar'] as String,
          collapsed: c['collapsed'] as bool,
          lineCount: c['lines'] as int,
          sourceLength: c['source'] as int,
          displayedLength: c['displayed'] as int,
        ),
      ).equals(c['plain'] as bool);
    });
  }

  // What the producer writes for maths inside a sentence: the native
  // iPhone page lifts these same rows back out (`InlineMath`).
  for (final c in _cases(_fixture('transcript/inline_math'), 'cases')) {
    test('inline math ${c['name']}', () {
      check(
        normalizeTextForPlainMarkdown(c['input'] as String, hasSources: false),
      ).equals(c['markdown'] as String);
    });
  }

  for (final c in _cases(_fixture('transcript/math_spans'), 'cases')) {
    test('math ${c['name']}', () {
      final math = LatexPreprocessor();
      final text = math.extract(c['input'] as String);
      final restored = LatexPreprocessor.fromExpressions(
        math.blockExpressions,
        math.inlineExpressions,
      );
      for (final reader in [math, restored]) {
        final segments = reader.splitOnPlaceholders(text);
        check([
          for (final part in segments)
            {
              (!part.isLatex
                      ? 'text'
                      : part.isBlock
                      ? 'display'
                      : 'inline'):
                  part.content,
            },
        ]).deepEquals(c['expected']);
        check(segments.fold<int>(0, (n, part) => n + part.placeholderLength))
            .equals(text.length);
      }
    });
  }

  final citations = _fixture('transcript/citations');
  for (final c in _cases(citations, 'groups')) {
    test('citation group ${c['input']}', () {
      final numbers = SourceReferenceHelper.citationNumbers([
        for (final n in (c['numbers'] as List).cast<int?>())
          ChatSourceReference(citationNumber: n),
      ]);
      final parsed = CitationParser.parse(c['input'] as String);
      final ids = parsed?.single.citation?.sourceIds ?? const <int>[];
      final indices = CitationParser.sourceIndices(ids, numbers);
      if (c['expected'] == null) {
        check(indices).isNull();
      } else {
        check(indices).isNotNull().deepEquals(c['expected']);
      }
    });
  }
  for (final (i, c) in _cases(citations, 'previews').indexed) {
    test('citation preview $i', () {
      final source = ChatSourceReference.fromJson(c['source'] as _Json);
      final preview = citationPreview(source, 0);
      check(preview.title).equals(c['title'] as String);
      check(preview.message).equals(c['message'] as String?);
      for (final preferTitle in [false, true]) {
        check(citationBadgeTitle(source, 0, preferTitle: preferTitle))
            .equals(c[preferTitle ? 'titleBadge' : 'badge'] as String);
      }
    });
  }

  final embeds = _fixture('web_embed/content');
  for (final c in _cases(embeds, 'sources')) {
    test('embed address ${c['input']}', () {
      final input = c['input'] as String;
      check(webEmbedRemoteAddress(input)).equals(c['address'] as String?);
      check(resolveRemoteWebEmbedUri(input)?.toString())
          .equals(c['uri'] as String?);
    });
  }
  for (final (i, c) in _cases(embeds, 'charts').indexed) {
    test('chart markup $i', () {
      final chart = chartMarkup(c['input'] as String);
      check(chart.markup).equals(c['markup'] as String);
      check(chart.scripts).deepEquals(c['scripts']);
      check(chart.needsCanvas).equals(c['needsCanvas'] as bool);
    });
  }
}
