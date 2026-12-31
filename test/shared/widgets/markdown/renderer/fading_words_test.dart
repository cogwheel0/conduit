import 'package:checks/checks.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit/shared/widgets/markdown/renderer/fading_words.dart';
import 'package:conduit/shared/widgets/markdown/streaming_markdown_widget.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const _frame = Duration(milliseconds: 16);

void main() {
  late FadingOrder order;
  setUp(() => order = FadingOrder());

  Future<RenderFadingWords> show(
    WidgetTester tester,
    List<String> paragraphs, {
    bool enabled = true,
    bool isWanted = true,
    bool isNew = false,
  }) async {
    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: Align(
          alignment: Alignment.topLeft,
          child: RepaintBoundary(
            child: FadingWords(
              enabled: enabled,
              isWanted: isWanted,
              isNew: isNew,
              order: order,
              child: Column(children: [for (final it in paragraphs) Text(it)]),
            ),
          ),
        ),
      ),
    );
    return tester.renderObject(find.byType(FadingWords));
  }

  testWidgets('words that come fade in one after the other, the rest stays', (
    tester,
  ) async {
    var words = await show(tester, ['Low water']);
    check(words.strengthAt(0, 0)).equals(1);
    words = await show(tester, ['Low water comes at six']);
    check(words.strengthAt(0, 4)).equals(1);
    check(words.strengthAt(0, 10)).equals(0);
    await tester.pump(const Duration(milliseconds: 60));
    final first = words.strengthAt(0, 11);
    final last = words.strengthAt(0, 20);
    check(first).isGreaterThan(last);
    check(last).isGreaterThan(0);
    check(first).isLessThan(1);
    await tester.pump(const Duration(milliseconds: 300));
    check(words.strengthAt(0, 20)).equals(1);
    // Nothing asks for frames any more.
    check(await tester.pumpAndSettle()).equals(1);
  });

  testWidgets(
    'the end of a word comes in with its beginning, and nothing before '
    'what stands in front of it',
    (tester) async {
      await show(tester, ['The']);
      var words = await show(tester, ['The range holds. The harbo']);
      await tester.pump(_frame);
      words = await show(tester, ['The range holds. The harbour wall']);
      for (var frame = 0; frame < 30; frame++) {
        final strengths = [
          for (var at = 4; at < 33; at++) words.strengthAt(0, at),
        ];
        check(
          because: 'frame $frame',
          words.strengthAt(0, 26),
        ).equals(words.strengthAt(0, 21));
        for (final (at, strength) in strengths.indexed.skip(1)) {
          check(
            because: 'frame $frame, $at',
            strength,
          ).isLessOrEqual(strengths[at - 1]);
        }
        await tester.pump(_frame);
      }
      check(words.strengthAt(0, 32)).equals(1);
    },
  );

  testWidgets('a next paragraph does not come in before the last one, nor does '
      'the wait grow while words come every frame', (tester) async {
    await show(tester, ['One']);
    final text = [for (var n = 0; n < 120; n++) 'word$n'];
    late RenderFadingWords words;
    for (var count = 2; count <= text.length; count += 2) {
      final (first, next) = count < 60
          ? (text.take(count), const <String>[])
          : (text.take(58), text.sublist(58, count));
      words = await show(tester, [
        'One ${first.join(' ')}',
        if (next.isNotEmpty) next.join(' '),
      ]);
      if (next.isNotEmpty) {
        check(because: 'word $count', words.strengthAt(1, 0)).isLessOrEqual(
          words.strengthAt(0, 'One ${first.join(' ')}'.length - 1),
        );
      }
      await tester.pump(_frame);
    }
    // The last word began at most a few frames after it came.
    await tester.pump(const Duration(milliseconds: 300));
    check(words.strengthAt(1, words.debugLengthOf(1) - 1)).equals(1);
  });

  testWidgets('a paragraph that comes fades, one built with the row does not', (
    tester,
  ) async {
    var words = await show(tester, ['Low water']);
    words = await show(tester, ['Low water', 'High water']);
    check(words.strengthAt(0, 0)).equals(1);
    check(words.strengthAt(1, 0)).equals(0);
    await tester.pumpWidget(const SizedBox());
    words = await show(tester, ['Low water'], isNew: true);
    check(words.strengthAt(0, 0)).equals(0);
  });

  testWidgets('words that come with the end of the text fade as well', (
    tester,
  ) async {
    await show(tester, ['Low water']);
    var words = await show(tester, ['Low water comes'], enabled: false);
    check(words.strengthAt(0, 12)).equals(0);
    await tester.pump(const Duration(milliseconds: 300));
    check(words.strengthAt(0, 12)).equals(1);
    words = await show(tester, ['Low water comes at six'], enabled: false);
    check(words.strengthAt(0, 18)).equals(1);
  });

  testWidgets('no longer wanted, words are there at once, also those that come '
      'with it, and fade as before from then on', (tester) async {
    await show(tester, ['Low water']);
    var words = await show(tester, ['Low water comes']);
    await tester.pump(_frame);
    check(words.strengthAt(0, 12)).isLessThan(1);
    words = await show(
      tester,
      ['Low water comes at six'],
      enabled: false,
      isWanted: false,
    );
    check(words.isFading).isFalse();
    check(await tester.pumpAndSettle()).equals(1);
    words = await show(tester, ['Low water comes at six again']);
    check(words.strengthAt(0, 18)).equals(1);
    check(words.strengthAt(0, 24)).equals(0);
  });

  testWidgets('text put in the place of another does not fade it again', (
    tester,
  ) async {
    await show(tester, ['Low water comes']);
    final words = await show(tester, ['Low tide comes']);
    check(words.strengthAt(0, 0)).equals(1);
    await tester.pump(_frame);
    check(words.strengthAt(0, 4)).isLessThan(1);
  });

  for (final (kind, before, after) in [
    ('bold words', 'Low **water**', 'Low **water comes**'),
    ('a list', '- Low water', '- Low water\n- High water'),
    ('a quote', '> Low water', '> Low water comes'),
    (
      'a table',
      '| Port |\n|---|\n| North |',
      '| Port |\n|---|\n| North tide |',
    ),
    ('code', '```python\nlow = 1', '```python\nlow = 1\nhigh = 2'),
    ('a heading', '# Low water', '# Low water comes'),
    ('a next paragraph', 'Low water.', 'Low water.\n\nThen high.'),
  ]) {
    testWidgets('in an answer, $kind fades', (tester) async {
      Future<void> write(String text) => tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            theme: AppTheme.light(TweakcnThemes.t3Chat),
            localizationsDelegates: conduitLocalizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: Scaffold(
              body: StreamingMarkdownWidget(content: text, isStreaming: true),
            ),
          ),
        ),
      );
      Iterable<RenderFadingWords> parts() =>
          tester.renderObjectList(find.byType(FadingWords));

      await write(before);
      await tester.pumpAndSettle();
      check(parts().any((it) => it.isFading)).isFalse();
      await write(after);
      await tester.pump(_frame);
      final fading = parts().where((it) => it.isFading).toList();
      check(fading).isNotEmpty();
      check(fading.every((it) => it.debugPaintsFading)).isTrue();
      await tester.pumpAndSettle();
      check(parts().any((it) => it.isFading)).isFalse();
    });
  }
}
