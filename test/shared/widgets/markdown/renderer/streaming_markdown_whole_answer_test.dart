/// An answer's text is on screen as soon as its row is, and all of it is in
/// the frame its answer ends in: anything later moves what stands below it.
library;

import 'dart:async';
import 'dart:math' as math;

import 'package:checks/checks.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit/shared/widgets/markdown/answer_keeper.dart';
import 'package:conduit/shared/widgets/markdown/markdown_compile_service.dart';
import 'package:conduit/shared/widgets/markdown/markdown_config.dart'
    show debugHighlightWait;
import 'package:conduit/shared/widgets/markdown/renderer/conduit_markdown_widget.dart';
import 'package:conduit/shared/widgets/markdown/renderer/fading_words.dart';
import 'package:conduit/shared/widgets/markdown/streaming_markdown_widget.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/utils/streaming_markdown_preparation.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// Too long to be prepared in the frame while it streams.
String _answer(int paragraphs) => [
  for (var i = 0; i < paragraphs; i++)
    'Paragraph $i: the tide comes in slowly over the flat sand and turns.',
].join('\n\n');

/// Gives each answer once the test completes what is in [prepares] or
/// [compiles] for it.
class _SlowWorker extends MarkdownCompileService {
  _SlowWorker(this.prepares, List<Completer<void>> compiles)
    : super(
        workerManager: WorkerManager(),
        debugCompilePreparedOverride: (prepared) async {
          await _asked(compiles);
          return compilePreparedMarkdownSync(prepared);
        },
        debugCompilePreparedBatchOverride: (prepared) async {
          await _asked(compiles);
          return [for (final it in prepared) compilePreparedMarkdownSync(it)];
        },
      );

  final List<Completer<void>> prepares;

  static Future<void> _asked(List<Completer<void>> of) {
    final answer = Completer<void>();
    of.add(answer);
    return answer.future;
  }

  final _engine = StreamingMarkdownPreparationEngine();

  @override
  Future<MarkdownPreparationPatch> prepareStreamingContent(
    MarkdownPreparationRequest request, {
    bool allowSynchronous = false,
    bool widgetTest = false,
  }) async {
    await _asked(prepares);
    return _engine.prepare(request);
  }
}

void main() {
  Future<void> show(
    WidgetTester tester,
    String content, {
    required bool streaming,
    AnswerKeeper? keeper,
    MarkdownCompileService? service,
    String scope = 'answer',
  }) => tester.pumpWidget(
    ProviderScope(
      overrides: [
        if (service != null)
          markdownCompileServiceProvider.overrideWithValue(service),
      ],
      child: MaterialApp(
        theme: AppTheme.light(TweakcnThemes.t3Chat),
        localizationsDelegates: conduitLocalizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: SingleChildScrollView(
            child: StreamingMarkdownWidget(
              content: content,
              isStreaming: streaming,
              stateScopeId: scope,
              keeper: keeper,
              // As in the app: long text is prepared off the frame.
              debugTreatAsWidgetTest: false,
            ),
          ),
        ),
      ),
    ),
  );

  Future<void> leave(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    // The workers' idle time.
    await tester.pump(const Duration(minutes: 1));
  }

  testWidgets('a running answer built anew shows its text at once', (
    tester,
  ) async {
    await show(tester, _answer(20), streaming: true);

    check(tester.any(find.textContaining('Paragraph 19:'))).isTrue();
    await leave(tester);
  });

  testWidgets('the frame an answer ends in holds its last words', (
    tester,
  ) async {
    await show(tester, _answer(20), streaming: true);
    check(tester.any(find.textContaining('Paragraph 22:'))).isFalse();

    await show(tester, _answer(23), streaming: false);

    check(tester.any(find.textContaining('Paragraph 22:'))).isTrue();
    await leave(tester);
  });

  testWidgets(
    'the same text for another answer is drawn, though the worker had '
    'it already',
    (tester) async {
      final prepares = <Completer<void>>[];
      final compiles = <Completer<void>>[];
      final service = _SlowWorker(prepares, compiles);
      addTearDown(service.dispose);
      Future<void> answer() async {
        for (final asked in [prepares, compiles]) {
          for (final it in [...asked]) {
            it.complete();
          }
          asked.clear();
          await tester.pump(const Duration(milliseconds: 16));
        }
      }

      await show(tester, _answer(3), streaming: true, service: service);
      await show(tester, _answer(20), streaming: true, service: service);
      await tester.pump(const Duration(milliseconds: 16));
      check(prepares).isNotEmpty();
      await show(
        tester,
        _answer(20),
        streaming: true,
        service: service,
        scope: 'next',
      );
      for (var n = 0; n < 6; n++) {
        await answer();
      }
      check(tester.any(find.textContaining('Paragraph 19:'))).isTrue();
      await leave(tester);
    },
  );

  for (final (kind, text, end) in [
    ('paragraphs', _answer(60), ''),
    // As a thought does, whose block is closed behind it.
    ('words before others', _answer(60), '\n\nThe end of it.'),
    (
      'code',
      '```python\n${[for (var i = 0; i < 14; i++) 'low = [${'tide($i), ' * 18}]'].join('\n')}\n```',
      '',
    ),
  ]) {
    testWidgets('$kind that grow every frame are drawn on their way, however '
        'long the worker takes', (tester) async {
      final prepares = <Completer<void>>[];
      final compiles = <Completer<void>>[];
      final service = _SlowWorker(prepares, compiles);
      addTearDown(service.dispose);
      debugHighlightWait = () => _SlowWorker._asked(compiles);
      addTearDown(() => debugHighlightWait = null);
      // The worker answers each question three frames after it.
      final due = <(int, Completer<void>)>[];
      void answer(int frame) {
        for (final asked in [prepares, compiles]) {
          due.addAll([for (final it in asked) (frame + 3, it)]);
          asked.clear();
        }
        due.removeWhere((it) {
          if (it.$1 > frame) return false;
          it.$2.complete();
          return true;
        });
      }

      // Line breaks are not drawn, nor is the code's fence.
      int signs(String text) =>
          text.replaceAll(RegExp(r'\s|```(?:python)?'), '').length;
      int drawn() => tester
          .renderObjectList<RenderParagraph>(
            find.descendant(
              of: find.byType(ConduitMarkdownWidget),
              matching: find.byType(RichText),
            ),
          )
          .map((it) => it.text.toPlainText())
          .where((it) => it != 'Python')
          .fold(0, (sum, it) => sum + signs(it));

      /// How many characters of the code have a colour of their own.
      int coloured() {
        int count(InlineSpan span, Color? plain, {bool own = false}) {
          if (span is! TextSpan) return 0;
          final color = span.style?.color;
          final has = color == null ? own : color != plain;
          return (has ? span.text?.length ?? 0 : 0) +
              (span.children ?? const []).fold(
                0,
                (sum, it) => sum + count(it, plain, own: has),
              );
        }

        return tester
            .renderObjectList<RenderParagraph>(
              find.descendant(
                of: find.byType(FadingWordsSpot),
                matching: find.byType(RichText),
              ),
            )
            .fold(0, (sum, it) => sum + count(it.text, it.text.style?.color));
      }

      var colours = 0;
      var seen = 0;
      var still = 0;
      var longest = 0;
      for (var frame = 0; frame < 180; frame++) {
        final length = 900 + frame * 6;
        await show(
          tester,
          '${text.substring(0, length)}$end',
          streaming: true,
          service: service,
        );
        answer(frame);
        await tester.pump(Duration.zero);
        final now = drawn();
        check(because: 'frame $frame', now).isGreaterOrEqual(seen);
        still = now > seen ? 0 : still + 1;
        longest = math.max(longest, still);
        if (frame > 20) {
          // The one asked before, for as long as it takes, and this one, both
          // times: to be prepared, and to be compiled.
          check(
            because: 'frame $frame',
            signs('${text.substring(0, length)}$end') - now,
          ).isLessThan(6 * 18);
        }
        seen = now;
        if (kind == 'code') {
          // Those it has it keeps, and it gets more.
          final now = coloured();
          check(because: 'frame $frame', now).isGreaterOrEqual(colours);
          colours = now;
          if (frame == 60 || frame == 170) {
            check(because: 'frame $frame', now).isGreaterThan(length ~/ 20);
          }
        }
        await tester.pump(const Duration(milliseconds: 16));
      }
      check(because: 'frames without a word', longest).isLessThan(12);
      for (var frame = 180; frame < 200; frame++) {
        answer(frame);
        await tester.pump(const Duration(milliseconds: 16));
      }
      await leave(tester);
    });
  }

  for (final update in [false, true]) {
    testWidgets('a very long answer ${update ? 'that ends' : 'mounted ended'} '
        'says that it is not whole, and when it is', (tester) async {
      final keeper = AnswerKeeper();
      addTearDown(keeper.dispose);
      var told = 0;
      keeper.addListener(() => told++);
      final content = _answer(400);
      if (update) {
        await show(tester, _answer(3), streaming: true, keeper: keeper);
      }
      check(keeper.isWhole).isTrue();

      await show(tester, content, streaming: false, keeper: keeper);
      check(keeper.isWhole).isFalse();
      check(tester.any(find.textContaining('Paragraph 399:'))).isFalse();

      for (var i = 0; i < 200 && !keeper.isWhole; i++) {
        await tester.runAsync(pumpEventQueue);
        await tester.pump(const Duration(milliseconds: 16));
      }
      check(told).isGreaterThan(0);
      // Told for the frame to come.
      await tester.pump();
      check(keeper.isWhole).isTrue();
      check(tester.any(find.textContaining('Paragraph 399:'))).isTrue();
      await leave(tester);
    });
  }
}
