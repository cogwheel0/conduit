import 'dart:async';

import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit/shared/widgets/markdown/answer_keeper.dart';
import 'package:conduit/shared/widgets/markdown/compiled_markdown_document.dart';
import 'package:conduit/shared/widgets/markdown/markdown_compile_service.dart';
import 'package:conduit/shared/widgets/markdown/renderer/conduit_markdown_widget.dart';
import 'package:conduit/shared/widgets/markdown/renderer/details_group_widget.dart';
import 'package:conduit/shared/widgets/markdown/renderer/formula_picture.dart';
import 'package:conduit/shared/widgets/markdown/renderer/latex_rendering_server.dart';
import 'package:conduit/shared/widgets/markdown/streaming_markdown_widget.dart';
import 'package:conduit_core/services/semantic_message_builder.dart';
import 'package:conduit_core/services/structured_output.dart';
import 'package:conduit_core/services/structured_output_renderer.dart';
import 'package:conduit_markdown/conduit_markdown.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_tex/flutter_tex.dart';
import 'package:flutter_tex/src/tex_server/tex_rendering_cache.dart';
import 'package:flutter_tex/src/tex_server/tex_rendering_queue.dart';

void main() {
  Widget buildHarness(String content) {
    return ProviderScope(
      child: MaterialApp(
        theme: AppTheme.light(TweakcnThemes.t3Chat),
        home: Scaffold(
          body: SingleChildScrollView(
            child: ConduitMarkdownWidget(
              compiledDocument: compilePreparedMarkdownSync(content),
            ),
          ),
        ),
      ),
    );
  }

  final documents = <String, CompiledMarkdownDocument>{};

  setUp(LatexRenderingServer.debugReset);
  tearDown(LatexRenderingServer.debugReset);

  String? cached(String tex) =>
      TexRenderingCache.getCachedSVG(tex, MathInputType.teX);

  /// Has the renderer answer [svg] for [tex], in this test alone.
  void renders(String tex, String svg) {
    TexRenderingCache.updateCache('${MathInputType.teX.type}_$tex', svg);
    // The cache lets go only of its oldest, for a newer one.
    addTearDown(() {
      for (var i = 0; cached(tex) != null; i++) {
        TexRenderingCache.updateCache('newer than $tex: $i', svg);
      }
    });
  }

  /// What the app's MathJax answers for a command it does not know.
  const undefinedCommand =
      r'''<svg style="vertical-align: -0.452ex;" xmlns="http://www.w3.org/2000/svg" width="50.226ex" height="2.149ex" role="img" focusable="false" viewBox="0 -750 22200 950" xmlns:xlink="http://www.w3.org/1999/xlink"><defs></defs><g stroke="currentColor" fill="currentColor" stroke-width="0" transform="scale(1,-1)"><g data-mml-node="math" data-latex="\textcolor{red}{x}"><g data-mml-node="merror" data-mjx-error="Undefined control sequence \textcolor"><rect data-background="true" width="22200" height="950" y="-200"></rect><g data-mml-node="mtext" style="font-family: serif;"><text data-variant="-explicitFont" transform="scale(1,-1)" font-size="884px">Undefined control sequence \textcolor</text></g></g></g></g></svg>''';

  /// And for `\\textcolor{red}{x}y`.
  const redThenPlain =
      r'''<svg style="vertical-align: -0.464ex;" xmlns="http://www.w3.org/2000/svg" width="2.403ex" height="1.464ex" role="img" focusable="false" viewBox="0 -442 1062 647" xmlns:xlink="http://www.w3.org/1999/xlink"><defs><path id="MJX-1-NCM-I-1D465" d="M527 373C527 419 482 442 432 442C389 442 355 419 329 373C308 419 273 442 222 442C173 442 133 419 101 374C74 335 60 306 60 287C60 278 65 273 75 273C84 273 90 278 92 287C111 345 153 413 220 413C253 413 269 392 269 351C269 330 251 252 216 118C199 51 169 18 126 18C112 18 99 21 88 26C114 36 127 54 127 80C127 106 114 119 87 119C54 119 29 91 29 58C29 12 76-11 125-11C167-11 201 12 228 58C247 12 283-11 335-11C383-11 423 12 455 57C482 96 496 125 496 144C496 153 491 158 481 158C472 158 467 153 464 144C447 87 402 18 337 18C304 18 287 38 287 79C287 92 292 120 303 165L337 300C356 375 387 413 431 413C445 413 458 410 469 405C442 396 429 378 429 351C429 325 443 312 470 312C502 312 527 341 527 373Z"></path><path id="MJX-1-NCM-I-1D466" d="M163 442C118 442 83 417 58 367C39 328 29 301 29 286C29 277 34 272 45 272C59 272 60 278 64 293C87 372 119 412 160 412C173 412 180 403 180 385C180 369 175 346 164 317C126 214 107 145 107 108C107 32 154-13 231-13C264-13 295-1 323 23C288-109 233-175 158-175C124-175 101-164 89-142C129-140 149-121 149-85C149-60 136-47 109-47C72-47 50-78 50-115C50-170 100-205 158-205C273-205 367-99 392-1L486 377C489 388 490 396 490 401C490 421 479 431 458 431C442 431 429 423 420 408C414 387 409 369 406 354L342 97C332 61 279 16 234 16C196 16 177 41 177 92C177 134 194 198 227 284C240 319 247 343 247 357C247 406 212 442 163 442Z"></path></defs><g stroke="currentColor" fill="currentColor" stroke-width="0" transform="scale(1,-1)"><g data-mml-node="math" data-latex="\textcolor{red}{x}y"><g data-mml-node="mstyle" fill="red" stroke="red" data-latex="\textcolor{red}{x}"><g data-mml-node="mi" data-latex="x"><use data-c="1D465" xlink:href="#MJX-1-NCM-I-1D465"></use></g></g><g data-mml-node="mi" data-latex="y" transform="translate(572,0)"><use data-c="1D466" xlink:href="#MJX-1-NCM-I-1D466"></use></g></g></g></svg>''';

  Future<void> draw(WidgetTester tester, String tex, String svg) async {
    LatexRenderingServer.debugStartOverride = () async {};
    await LatexRenderingServer.ensureStarted();
    renders(tex, svg);
    await tester.pumpWidget(buildHarness('Status: \$$tex\$ today.'));
    await tester.runAsync(() => FormulaPicture.settled);
    await tester.pumpAndSettle();
  }

  group('a formula in a thought is drawn in its sheet', () {
    const thought =
        r'Two cases:'
        '\n'
        r'$$h(t) < 3$$'
        '\n'
        r'and \(h(0)=3\).';
    const tool =
        '<details type="tool_calls" done="true" id="c1" name="gauge" '
        'arguments="{}">\n<summary>Tool Executed</summary>\n</details>';
    String said({required bool done}) => renderSemanticMessageBlocks([
      SemanticDetailsBlock.reasoning(text: thought, done: done),
      if (done) const SemanticTextBlock('Three metres.'),
    ]);

    Future<void> open(
      WidgetTester tester,
      String content, {
      bool streaming = false,
    }) async {
      // Until the renderer has started, a formula shows its source.
      final never = Completer<void>();
      LatexRenderingServer.debugStartOverride = () => never.future;
      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            theme: AppTheme.light(TweakcnThemes.t3Chat),
            localizationsDelegates: conduitLocalizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: Scaffold(
              body: SingleChildScrollView(
                child: StreamingMarkdownWidget(
                  content: content,
                  isStreaming: streaming,
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump(const Duration(seconds: 1));
      final group = find.byType(MarkdownDetailsGroup);
      if (group.evaluate().isNotEmpty) {
        await tester.tap(group);
        await tester.pump(const Duration(seconds: 1));
      }
      await tester.tap(
        find.textContaining(RegExp('^(?:Thought|Thinking)')).last,
      );
      for (var frame = 0; frame < 10; frame++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
    }

    for (final (name, content, streaming) in [
      (
        'stored by the server',
        '<details type="reasoning" done="true" duration="4">\n'
            '<summary>Thought for 4 seconds</summary>\n'
            '&gt; Two cases:\n&gt; \$\$h(t) &lt; 3\$\$\n'
            '&gt; and \\(h(0)=3\\).\n</details>\nThree metres.',
        false,
      ),
      (
        'as output items',
        renderStructuredOutputBlocks([
          StructuredOutputReasoningBlock(text: thought, done: true),
          StructuredOutputTextBlock(text: 'Three metres.'),
        ]),
        false,
      ),
      ('written by the app', said(done: true), false),
      ('while it is written', said(done: false), true),
      ('beside a tool', '${said(done: true)}\n\n$tool', false),
      (
        'in a group with a tool',
        '$tool\n${renderSemanticMessageBlocks([SemanticDetailsBlock.reasoning(text: thought, done: true)])}\n\nThree metres.',
        false,
      ),
    ]) {
      testWidgets(name, (tester) async {
        await open(tester, content, streaming: streaming);
        expect(find.textContaining('LATEX', findRichText: true), findsNothing);
        expect(find.text('h(t) < 3'), findsOneWidget);
        expect(find.text('h(0)=3'), findsOneWidget);

        // A thought can be copied once it is whole.
        if (streaming) return;
        String? copied;
        final messenger = tester.binding.defaultBinaryMessenger;
        messenger.setMockMethodCallHandler(SystemChannels.platform, (
          call,
        ) async {
          if (call.method == 'Clipboard.setData') {
            copied = (call.arguments as Map)['text'] as String?;
          }
          return null;
        });
        addTearDown(
          () =>
              messenger.setMockMethodCallHandler(SystemChannels.platform, null),
        );
        await tester.tap(
          find.byKey(const ValueKey('reasoning-details-sheet-copy')),
        );
        await tester.pump(const Duration(seconds: 3));
        expect(copied, '> Two cases:\n> \$\$h(t) < 3\$\$\n> and \\(h(0)=3\\).');
      });
    }
  });

  test('steps with a formula each are one list', () {
    final document = compilePreparedMarkdownSync(
      prepareMarkdownContent(
        '1. Depth:\n   \$\$\n   d = 3\n   \$\$\n   in metres.\n'
        '2. Tide:\n\$\$h = 2\$\$\n3. Sum:\n   \\[ s = d + h \\]\n\nEnd.',
        streaming: false,
      ),
    );
    final [list, end] = document.nodes.cast<CompiledMarkdownElement>();
    expect((list.tag, end.textContent), ('ol', 'End.'));
    final steps = list.children.cast<CompiledMarkdownElement>().toList();
    expect(
      [for (final step in steps) step.children.first.textContent],
      ['Depth:', 'Tide:', 'Sum:'],
    );
    expect(steps.first.children.last.textContent, 'in metres.');
    expect(document.blockLatexExpressions, hasLength(3));
  });

  testWidgets('a formula shows no placeholder, wherever it stands', (
    tester,
  ) async {
    final never = Completer<void>();
    LatexRenderingServer.debugStartOverride = () => never.future;
    for (final (content, shown) in [
      (r'[at $h$ m](https://a.example/x)', 'h'),
      (r'~~at $h$ m~~', 'h'),
      (r'- ~~$h$~~', 'h'),
      (
        r'See ![at $h$ m](https://a.example/x.png) here.',
        r'See at $h$ m here.',
      ),
      (r'![at $h$ m](https://a.example/x.png)', r'PICTURE at $h$ m'),
      (r'Read [at $h$ m](https://a.example/x.pdf) now.', 'at h m'),
      (r'[at $h$ m](https://a.example/x.pdf)', 'at h m'),
    ]) {
      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            theme: AppTheme.light(TweakcnThemes.t3Chat),
            localizationsDelegates: conduitLocalizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: Scaffold(
              body: ConduitMarkdownWidget(
                compiledDocument: compilePreparedMarkdownSync(content),
                imageBuilder: (_, alt, _) => Text('PICTURE $alt'),
              ),
            ),
          ),
        ),
      );
      await tester.pump(const Duration(seconds: 1));
      expect(
        find.textContaining('LATEX', findRichText: true),
        findsNothing,
        reason: content,
      );
      expect(find.text(shown), findsOneWidget, reason: content);
    }
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 5));
  });

  test('a title, a body and a tool\'s result have a formula as the model wrote '
      'it, unescaped once', () {
    const stored = r'\(h &lt; 3 \text{&amp;lt;}\)';
    const written = r'\(h < 3 \text{&lt;}\)';
    for (final type in ['tool_calls', 'reasoning']) {
      final block = compilePreparedMarkdownSync(
        '<details type="$type" done="true" name="gauge">\n'
        '<summary>About $stored, not &amp;lt;</summary>\n'
        'It is $stored.\n</details>',
      ).blocks.whereType<CompiledMarkdownDetailsBlock>().single;
      expect(block.summaryText, 'About $written, not &lt;');
      expect(
        block.detailsData.toolCallData?.resultText ?? block.bodyMarkdown,
        'It is $written.',
      );
    }
  });

  testWidgets('a formula the renderer does not know shows its source', (
    tester,
  ) async {
    const tex = r'\textcolor{red}{x}';
    await draw(tester, tex, undefinedCommand);
    expect(find.text(tex), findsOneWidget);
    expect(find.byType(FormulaPicture), findsNothing);
  });

  testWidgets('a formula keeps the colours it names, and takes the text\'s for '
      'the rest', (tester) async {
    await draw(tester, r'\textcolor{red}{x}y', redThenPlain);
    final ink = tester
        .widget<RichText>(find.textContaining('Status:', findRichText: true))
        .text
        .style!
        .color!;
    // What was decoded, not the colour asked for.
    final paint = tester.widget<CustomPaint>(
      find.descendant(
        of: find.byType(FormulaPicture),
        matching: find.byType(CustomPaint),
      ),
    );
    final decoded = (paint.painter! as dynamic).picture as PictureInfo;
    final pixels = await tester.runAsync(() async {
      final image = await decoded.picture.toImage(
        decoded.size.width.ceil(),
        decoded.size.height.ceil(),
      );
      return image.toByteData();
    });
    final colours = <int>{
      for (var at = 0; at < pixels!.lengthInBytes; at += 4)
        if (pixels.getUint8(at + 3) == 255) pixels.getUint32(at),
    };
    int rgba(Color colour) =>
        (colour.toARGB32() << 8 & 0xFFFFFF00) | colour.toARGB32() >>> 24;
    expect(colours, containsAll([rgba(const Color(0xFFFF0000)), rgba(ink)]));
    expect(
      find.ancestor(
        of: find.byType(FormulaPicture),
        matching: find.byType(ColorFiltered),
      ),
      findsNothing,
    );
  });

  testWidgets('a formula still being written is plain text, and is drawn once '
      'it is whole', (tester) async {
    const tex = r'\textcolor{red}{x}y';
    const answer = 'Status: \$$tex\$ today, and more.';
    LatexRenderingServer.debugStartOverride = () async {};
    await LatexRenderingServer.ensureStarted();
    renders(tex, redThenPlain);
    final whole = answer.indexOf(tex) + tex.length + 1;
    for (var end = 1; end <= answer.length; end++) {
      await tester.pumpWidget(
        buildHarness(completeStreamingMarkdown(answer.substring(0, end))),
      );
      await tester.runAsync(() => FormulaPicture.settled);
      await tester.pump();
      final shown = answer.substring(0, end);
      expect(
        find.byType(Math2SVG),
        end < whole ? findsNothing : findsOneWidget,
        reason: shown,
      );
      if (end < whole) continue;
      expect(find.byType(FormulaPicture), findsOneWidget, reason: shown);
      expect(find.text(tex), findsNothing, reason: shown);
    }
  });

  testWidgets('a formula of a stored answer is drawn as it is written', (
    tester,
  ) async {
    const formulas = [
      r'A=\begin{bmatrix}1&2\\3&4\end{bmatrix}',
      r'\begin{cases}x,&x\ge 0\\-x,&x<0\end{cases}',
      r'\begin{aligned}a&=b\\&=c\end{aligned}',
      '|r|<1',
    ];
    LatexRenderingServer.debugStartOverride = () async {};
    await LatexRenderingServer.ensureStarted();
    for (final tex in formulas) {
      renders(tex, redThenPlain);
      for (final fence in [r'$', '\n\$\$\n']) {
        await tester.pumpWidget(
          buildHarness(
            prepareMarkdownContent(
              renderSemanticMessageBlocks([
                SemanticTextBlock.openWebUI('So $fence$tex$fence it is.'),
              ]),
              streaming: false,
            ),
          ),
        );
        await tester.runAsync(() => FormulaPicture.settled);
        await tester.pumpAndSettle();
        expect(find.byType(FormulaPicture), findsOneWidget, reason: tex);
        expect(find.text(tex), findsNothing, reason: tex);
      }
    }
  });

  testWidgets('visible markdown without latex does not start renderer', (
    tester,
  ) async {
    await tester.pumpWidget(buildHarness('Plain text only.'));
    await tester.pump();

    expect(LatexRenderingServer.debugStartInvocationCount, 0);
  });

  testWidgets(
    'visible latex markdown starts renderer once and shows text fallback while starting',
    (tester) async {
      final startupCompleter = Completer<void>();
      addTearDown(() {
        if (!startupCompleter.isCompleted) {
          startupCompleter.complete();
        }
      });
      LatexRenderingServer.debugStartOverride = () => startupCompleter.future;

      await tester.pumpWidget(
        buildHarness(r'Inline $x^2$ and $y^2$ formulas.'),
      );
      await tester.pump();

      expect(LatexRenderingServer.debugStartInvocationCount, 1);
      expect(find.text('x^2'), findsOneWidget);
      expect(find.text('y^2'), findsOneWidget);
    },
  );

  testWidgets(
    'mounted latex markdown retries after a transient startup failure',
    (tester) async {
      var attempts = 0;
      final retryCompleter = Completer<void>();
      addTearDown(() {
        if (!retryCompleter.isCompleted) {
          retryCompleter.complete();
        }
      });
      LatexRenderingServer.debugStartOverride = () {
        attempts += 1;
        if (attempts == 1) {
          return Future<void>.error(StateError('transient startup failure'));
        }
        return retryCompleter.future;
      };

      await tester.pumpWidget(buildHarness(r'Inline $x^2$ formula.'));
      await tester.pump();

      expect(LatexRenderingServer.debugStartInvocationCount, 1);
      expect(find.text('x^2'), findsOneWidget);

      await tester.pump(const Duration(milliseconds: 250));

      expect(LatexRenderingServer.debugStartInvocationCount, 2);
      expect(find.text('x^2'), findsOneWidget);
    },
  );

  testWidgets('latex retries survive a document update between failures', (
    tester,
  ) async {
    var attempts = 0;
    final retryCompleter = Completer<void>();
    addTearDown(() {
      if (!retryCompleter.isCompleted) {
        retryCompleter.complete();
      }
    });
    LatexRenderingServer.debugStartOverride = () {
      attempts += 1;
      if (attempts <= 2) {
        return Future<void>.error(
          StateError('transient startup failure $attempts'),
        );
      }
      return retryCompleter.future;
    };

    await tester.pumpWidget(buildHarness(r'Inline $x^2$ formula.'));
    await tester.pump();

    expect(LatexRenderingServer.debugStartInvocationCount, 1);
    expect(find.text('x^2'), findsOneWidget);

    await tester.pumpWidget(buildHarness(r'Updated inline $y^2$ formula.'));
    await tester.pump();

    expect(LatexRenderingServer.debugStartInvocationCount, 2);
    expect(find.text('y^2'), findsOneWidget);

    await tester.pump(const Duration(milliseconds: 250));

    expect(LatexRenderingServer.debugStartInvocationCount, 3);
    expect(find.text('y^2'), findsOneWidget);
  });

  testWidgets(
    'latex startup stops retrying after the retry budget is exhausted',
    (tester) async {
      LatexRenderingServer.debugStartOverride = () {
        return Future<void>.error(StateError('permanent startup failure'));
      };

      await tester.pumpWidget(buildHarness(r'Inline $x^2$ formula.'));
      await tester.pump();

      expect(LatexRenderingServer.debugStartInvocationCount, 1);

      var expectedAttempts = 1;
      for (var retry = 0; retry < debugMaxLatexStartupRetryCount; retry += 1) {
        final delay = Duration(
          milliseconds: 200 * (1 << (retry <= 3 ? retry : 3)),
        );
        await tester.pump(delay);
        expectedAttempts += 1;
        expect(
          LatexRenderingServer.debugStartInvocationCount,
          expectedAttempts,
        );
      }

      await tester.pump(const Duration(seconds: 5));

      expect(LatexRenderingServer.debugStartInvocationCount, expectedAttempts);
      expect(find.text('x^2'), findsOneWidget);
    },
  );

  testWidgets('a formula whose picture comes from the cache as its text is '
      'built anew waits for the others of its answer', (tester) async {
    final keeper = AnswerKeeper();
    addTearDown(keeper.dispose);
    Future<void> show({required bool cached}) => tester.pumpWidget(
      MaterialApp(
        home: AnswerKeeperScope(
          keeper: keeper,
          child: Column(
            children: [
              FormulaInTheMaking(
                isDrawn: cached,
                child: cached
                    ? const DrawnFormula(
                        source: Text('source'),
                        drawn: Text('drawn'),
                      )
                    : const SizedBox(),
              ),
              const FormulaInTheMaking(isDrawn: false, child: SizedBox()),
            ],
          ),
        ),
      ),
    );
    await show(cached: false);
    await show(cached: true);
    await tester.pump();
    expect(find.text('source'), findsOneWidget);
  });

  for (final (moment, tries) in [
    ('before its next try', 1),
    ('after its last try', debugMaxLatexStartupRetryCount + 1),
  ]) {
    testWidgets('an engine that did not start for one text and starts for '
        'another of its answer, $moment, draws both', (tester) async {
      final keeper = AnswerKeeper();
      addTearDown(keeper.dispose);
      // Another one would build every text anew.
      final theme = AppTheme.light(TweakcnThemes.t3Chat);
      Widget answer(List<String> parts) => MaterialApp(
        theme: theme,
        home: Scaffold(
          body: AnswerKeeperScope(
            keeper: keeper,
            child: Column(
              children: [
                for (final part in parts)
                  ConduitMarkdownWidget(
                    key: ValueKey(part),
                    compiledDocument: documents[part] ??=
                        compilePreparedMarkdownSync(part),
                  ),
              ],
            ),
          ),
        ),
      );
      final early = 'Early \$e^$tries\$ and \$g^$tries\$ here.';
      final later = 'Later \$f^$tries\$ here.';
      var starts = false;
      LatexRenderingServer.debugStartOverride = () async {
        if (!starts) throw StateError('no engine');
      };
      await tester.pumpWidget(answer([early]));
      await tester.pump(const Duration(milliseconds: 50));
      for (var i = 1; i < tries; i++) {
        await tester.pump(const Duration(seconds: 2));
      }
      expect(LatexRenderingServer.debugStartInvocationCount, tries);

      starts = true;
      // Not decoded by an earlier test: such a one waits for nothing.
      for (final (n, tex) in ['e^$tries', 'f^$tries'].indexed) {
        renders(tex, redThenPlain.replaceFirst('2.403ex', '2.4$tries${n}ex'));
      }
      final last = Completer<String>();
      TexRenderingCache.render(
        math: 'g^$tries',
        mathInputType: MathInputType.teX,
        onMissing: () =>
            TexRenderingRequest(future: last.future, cancel: () {}),
      ).future.ignore();
      Future<void> drawn() async {
        for (var i = 0; i < 4; i++) {
          await tester.pump(const Duration(milliseconds: 200));
          await tester.runAsync(() => FormulaPicture.settled);
        }
      }

      await tester.pumpWidget(answer([early, later]));
      await drawn();
      // All of an answer's formulas come in one frame.
      expect(find.text('e^$tries'), findsOneWidget);

      last.complete(redThenPlain.replaceFirst('2.403ex', '2.5${tries}ex'));
      await drawn();
      await tester.pumpAndSettle();
      expect(find.text('e^$tries'), findsNothing);
      expect(find.text('g^$tries'), findsNothing);
      expect(find.text('f^$tries'), findsNothing);
    });
  }
}
