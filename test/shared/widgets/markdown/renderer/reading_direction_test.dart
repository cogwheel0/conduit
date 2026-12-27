import 'dart:math';

import 'package:conduit/features/chat/widgets/expanded_text_editor.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit/shared/widgets/markdown/markdown_compile_service.dart';
import 'package:conduit/shared/widgets/markdown/renderer/block_pieces.dart';
import 'package:conduit/shared/widgets/markdown/renderer/conduit_markdown_widget.dart';
import 'package:conduit/shared/widgets/markdown/renderer/details_block_widget.dart';
import 'package:conduit/shared/widgets/markdown/renderer/inline_renderer.dart';
import 'package:conduit/shared/widgets/markdown/renderer/markdown_style.dart';
import 'package:conduit/shared/widgets/markdown/renderer/reading_direction.dart';
import 'package:conduit_core/features/chat/providers/chat_reading_direction.dart';
import 'package:conduit_core/models/interface_settings.dart';
import 'package:conduit_core/utils/reading_direction.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:intl/intl.dart' as intl;
import 'package:material_ui/material_ui.dart';

const _width = 600.0;

Future<void> _show(
  WidgetTester tester,
  Widget child, {
  ChatTextDirection direction = ChatTextDirection.auto,
  ThemeData? theme,
}) => tester.pumpWidget(
  ProviderScope(
    child: MaterialApp(
      theme: theme ?? AppTheme.light(TweakcnThemes.t3Chat),
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: Scaffold(
        body: SingleChildScrollView(
          child: Align(
            alignment: Alignment.topLeft,
            child: SizedBox(
              width: _width,
              child: ReadingDirectionScope(direction: direction, child: child),
            ),
          ),
        ),
      ),
    ),
  ),
);

Future<void> _answer(
  WidgetTester tester,
  String markdown, {
  ChatTextDirection direction = ChatTextDirection.auto,
  ThemeData? theme,
}) => _show(
  tester,
  ConduitMarkdownWidget(
    compiledDocument: compilePreparedMarkdownSync(markdown),
  ),
  direction: direction,
  theme: theme,
);

/// Whether the paragraph that holds [text] reads right to left, and whether
/// it stands at the right of the page.
({bool rightToLeft, bool atRight}) _of(WidgetTester tester, String text) {
  final paragraph = tester.renderObject<RenderParagraph>(
    find.byWidgetPredicate(
      (widget) =>
          widget is RichText && widget.text.toPlainText().contains(text),
    ),
  );
  final boxes = paragraph.getBoxesForSelection(
    TextSelection(
      baseOffset: 0,
      extentOffset: paragraph.text.toPlainText().length,
    ),
  );
  final left = boxes.map((box) => box.left).reduce(min);
  final right = boxes.map((box) => box.right).reduce(max);
  final at = paragraph.localToGlobal(Offset.zero).dx;
  return (
    rightToLeft: paragraph.textDirection == TextDirection.rtl,
    atRight: at + left > _width - (at + right),
  );
}

void main() {
  const right = (rightToLeft: true, atRight: true);
  const left = (rightToLeft: false, atRight: false);

  testWidgets('each paragraph and heading reads as its own text does', (
    tester,
  ) async {
    await _answer(
      tester,
      '## عنوان\n\nمرحبا بالعالم.\n\nHello world.\n\n'
      '`ls -la` יציג את הקבצים\n\n**שלום** Conduit',
    );
    expect(_of(tester, 'عنوان'), right);
    expect(_of(tester, 'مرحبا'), right);
    expect(_of(tester, 'Hello'), left);
    // Code at its start doesn't count.
    expect(_of(tester, 'יציג'), right);
    expect(_of(tester, 'שלום'), right);
  });

  testWidgets('a paragraph alone, as while an answer begins, too', (
    tester,
  ) async {
    await _answer(tester, 'مرحبا');
    expect(_of(tester, 'مرحبا'), right);
    await _answer(tester, 'مرحبا **بالعالم**');
    expect(_of(tester, 'مرحبا'), right);
  });

  testWidgets('a list has its numbers on the side where its text begins', (
    tester,
  ) async {
    await _answer(tester, '1. تفاح\n2. موز\n\nThen:\n\n1. apple\n2. pear');
    expect(_of(tester, 'تفاح'), right);
    expect(_of(tester, 'apple'), left);
    final numbers = find.text('1.');
    expect(numbers, findsNWidgets(2));
    expect(
      tester.getCenter(numbers.first).dx,
      greaterThan(tester.getCenter(find.textContaining('تفاح')).dx),
    );
    expect(
      tester.getCenter(numbers.last).dx,
      lessThan(tester.getCenter(find.textContaining('apple')).dx),
    );
  });

  testWidgets('a quote and an alert have their bar there, too', (tester) async {
    await _answer(tester, '> مرحبا\n\n> hello\n\n> [!NOTE]\n> ملاحظة');
    final bars = [
      for (final bar in find.byType(QuoteBar).evaluate())
        ((bar.widget as QuoteBar), Directionality.of(bar)),
    ];
    expect(bars.map((bar) => bar.$2), [TextDirection.rtl, TextDirection.ltr]);
    expect(_of(tester, 'مرحبا'), right);
    expect(_of(tester, 'hello'), left);
    expect(_of(tester, 'ملاحظة'), right);
  });

  testWidgets('a table has its first column there, and cells their own', (
    tester,
  ) async {
    await _answer(
      tester,
      '| الاسم | الرقم |\n| --- | --- |\n| Conduit | واحد |',
    );
    expect(
      tester.getCenter(find.textContaining('الاسم')).dx,
      greaterThan(tester.getCenter(find.textContaining('الرقم')).dx),
    );
    expect(_of(tester, 'Conduit').rightToLeft, isFalse);
    expect(_of(tester, 'واحد').rightToLeft, isTrue);
  });

  testWidgets('a column of a table has one edge, whatever its cells hold: the '
      "table's own start, or the side the column names", (tester) async {
    /// Where the words of each line stand. A space at a line's end hangs over.
    Iterable<Rect> lines(String text) {
      final paragraph = tester.renderObject<RenderParagraph>(
        find.byWidgetPredicate(
          (widget) =>
              widget is RichText && widget.text.toPlainText().contains(text),
        ),
      );
      final at = paragraph.localToGlobal(Offset.zero);
      final lines = <double, Rect>{};
      for (final word in RegExp(
        r'\S+',
      ).allMatches(paragraph.text.toPlainText())) {
        for (final box in paragraph.getBoxesForSelection(
          TextSelection(baseOffset: word.start, extentOffset: word.end),
        )) {
          final rect = box.toRect().shift(at);
          lines[rect.top] = lines[rect.top]?.expandToInclude(rect) ?? rect;
        }
      }
      return lines.values;
    }

    final long = List.filled(30, 'harbour').join(' ');
    final arabic = List.filled(30, 'ميناء').join(' ');
    for (final (rule, side) in const [
      ('---', 'start'),
      (':---', 'left'),
      ('---:', 'right'),
      (':---:', 'center'),
    ]) {
      for (final (head, cells, rightToLeft) in [
        ('المكان', ['Pier', 'الرصيف', long], true),
        ('Place', ['الرصيف', 'Pier', arabic, long], false),
      ]) {
        await _answer(
          tester,
          '| $head | $head 2 |\n| $rule | --- |\n'
          '${[for (final cell in cells) '| $cell | 1 |'].join('\n')}',
        );
        double edge(Rect line) => switch (side) {
          'center' => line.center.dx,
          'left' => line.left,
          'right' => line.right,
          _ => rightToLeft ? line.right : line.left,
        };
        final header = edge(
          tester.getRect(
            find.byWidgetPredicate(
              (widget) =>
                  widget is RichText && widget.text.toPlainText() == head,
            ),
          ),
        );
        for (final cell in cells) {
          for (final line in lines(cell)) {
            expect(
              edge(line),
              moreOrLessEquals(header, epsilon: 1),
              reason: '$rule, $cell under $head',
            );
          }
        }
        expect(_of(tester, 'Pier').rightToLeft, isFalse);
        expect(_of(tester, 'الرصيف').rightToLeft, isTrue);
      }
    }
  });

  testWidgets('a link at the head of a right-to-left column begins where the '
      'column does, in the colour links have there', (tester) async {
    await _answer(
      tester,
      '| [Pier](https://pier.example.test) | الوقت |\n| --- | --- |\n'
      '| الرصيف | [الظهر](https://noon.example.test) |\n',
      direction: ChatTextDirection.rightToLeft,
      // Its two link colours differ.
      theme: AppTheme.light(TweakcnThemes.catppuccin),
    );
    Rect line(String text) {
      final paragraph = tester.renderObject<RenderParagraph>(
        find.byWidgetPredicate(
          (widget) => widget is RichText && widget.text.toPlainText() == text,
        ),
      );
      return paragraph
          .getBoxesForSelection(
            TextSelection(baseOffset: 0, extentOffset: text.length),
          )
          .map((box) => box.toRect())
          .reduce((all, box) => all.expandToInclude(box))
          .shift(paragraph.localToGlobal(Offset.zero));
    }

    Color? color(String text) {
      Color? found;
      tester
          .widget<RichText>(
            find.byWidgetPredicate(
              (widget) =>
                  widget is RichText && widget.text.toPlainText() == text,
            ),
          )
          .text
          .visitChildren((span) {
            if (span is TextSpan && span.text == text) {
              found = span.style?.color;
            }
            return found == null;
          });
      return found;
    }

    expect(
      line('Pier').right,
      moreOrLessEquals(line('الرصيف').right, epsilon: 1),
    );
    expect(line('Pier').center.dx, greaterThan(line('الوقت').center.dx));
    final style = ConduitMarkdownStyle.fromTheme(
      tester.element(find.byType(ConduitMarkdownWidget)),
    );
    expect(style.tableHeaderLinkColor, isNot(style.linkColor));
    expect(color('Pier'), style.tableHeaderLinkColor);
    expect(color('الظهر'), style.linkColor);
  });

  testWidgets('a table opened to its end stays open when the setting changes', (
    tester,
  ) async {
    final rows = [for (var i = 0; i < 30; i++) '| مرسى $i | $i |'].join('\n');
    final table = '| المكان | الوقت |\n| --- | --- |\n$rows';
    for (final markdown in [
      table,
      '> ${table.replaceAll('\n', '\n> ')}',
      '- قائمة\n\n  ${table.replaceAll('\n', '\n  ')}',
    ]) {
      await _answer(tester, markdown);
      expect(find.textContaining('مرسى 29'), findsNothing);
      await tester.ensureVisible(find.byIcon(Icons.expand_more_rounded));
      await tester.tap(find.byIcon(Icons.expand_more_rounded));
      await tester.pump();
      for (final direction in ChatTextDirection.values.reversed) {
        await _answer(tester, markdown, direction: direction);
        expect(
          find.textContaining('مرسى 29'),
          findsOneWidget,
          reason: '$direction, $markdown',
        );
      }
      await tester.pumpWidget(const SizedBox());
    }
  });

  testWidgets('what a thought or a tool wrote reads as the setting says in '
      'its sheet, also one that is open', (tester) async {
    for (final details in [
      '<details type="reasoning" done="true" duration="6">\n'
          '<summary>Thought for 6 seconds</summary>\nHello there\n</details>',
      '<details type="tool_calls" done="true" id="call_1" name="tides" '
          'arguments="{}" result="&quot;high&quot;">\n'
          '<summary>Tool Executed</summary>\nHello there\n</details>',
    ]) {
      await _answer(tester, details, direction: ChatTextDirection.rightToLeft);
      await tester.tap(find.byType(MarkdownDetailsBlock));
      await tester.pumpAndSettle();
      expect(_of(tester, 'Hello there').rightToLeft, isTrue, reason: details);

      await _answer(tester, details, direction: ChatTextDirection.leftToRight);
      await tester.pumpAndSettle();
      expect(_of(tester, 'Hello there').rightToLeft, isFalse, reason: details);
      await tester.pumpWidget(const SizedBox());
    }
  });

  testWidgets('a table opened in a sheet stays open when the setting changes '
      'there', (tester) async {
    final rows = [for (var i = 0; i < 30; i++) '| مرسى $i | $i |'].join('\n');
    final details =
        '<details type="reasoning" done="true" duration="6">\n'
        '<summary>Thought for 6 seconds</summary>\n'
        '| المكان | الوقت |\n| --- | --- |\n$rows\n</details>';
    await _answer(tester, details);
    await tester.tap(find.byType(MarkdownDetailsBlock));
    await tester.pumpAndSettle();
    tester
        .widget<TextButton>(
          find.ancestor(
            of: find.byIcon(Icons.expand_more_rounded).last,
            matching: find.byWidgetPredicate((widget) => widget is TextButton),
          ),
        )
        .onPressed!();
    await tester.pumpAndSettle();
    expect(find.textContaining('مرسى 29'), findsOneWidget);
    await _answer(tester, details, direction: ChatTextDirection.leftToRight);
    await tester.pumpAndSettle();
    expect(find.textContaining('مرسى 29'), findsOneWidget);
  });

  testWidgets('a picture in a paragraph is not made anew as its first letter '
      'comes', (tester) async {
    Future<void> answer(String below) => _show(
      tester,
      ConduitMarkdownWidget(
        compiledDocument: compilePreparedMarkdownSync(
          '![tide](https://example.test/tide.png)\n$below',
        ),
        imageBuilder: (_, _, _) =>
            const SizedBox(key: ValueKey('picture'), width: 40, height: 40),
      ),
    );
    final picture = find.byKey(const ValueKey('picture'));
    await answer('');
    final before = tester.element(picture);
    await answer('1 2');
    expect(tester.element(picture), same(before));
    final at = tester.getRect(picture);
    expect(at.size, const Size(40, 40));
    expect(at.left, 0);
    await answer('1 2 مرحبا');
    expect(tester.element(picture), same(before));
  });

  testWidgets('a thought being written has its line where its words begin', (
    tester,
  ) async {
    for (final words in ['مرحبا', '`ls -la` יציג', '```\nls\n```\nמרחבא']) {
      await _answer(
        tester,
        '<details type="reasoning" done="false">\n'
        '<summary>Thinking…</summary>\n$words\n</details>',
      );
      if (words == 'مرحبا') {
        await tester.tap(find.byType(MarkdownDetailsBlock));
        await tester.pump(const Duration(seconds: 1));
      }
      final line = find.byWidgetPredicate(
        (widget) =>
            widget is DecoratedBox &&
            widget.decoration is BoxDecoration &&
            (widget.decoration as BoxDecoration).border is BorderDirectional,
      );
      expect(
        Directionality.of(tester.element(line.last)),
        TextDirection.rtl,
        reason: words,
      );
      expect(tester.getRect(line.last).right, greaterThan(_width / 2));
      expect(
        _of(tester, words.split(RegExp(r'\s')).last),
        right,
        reason: words,
      );
    }
  });

  testWidgets('the plain fields of a tool read as their text and the setting '
      'say', (tester) async {
    const call =
        '<details type="tool_calls" done="true" name="tides" '
        'arguments="{&quot;port&quot;:&quot;ميناء&quot;}" '
        'result="&quot;المد عند الظهر&quot;">\n<summary>Used</summary>\n'
        '</details>';
    TextDirection? field(String text) => tester
        .widget<SelectableText>(find.widgetWithText(SelectableText, text))
        .textDirection;
    await _answer(tester, call);
    await tester.tap(find.byType(MarkdownDetailsBlock));
    await tester.pumpAndSettle();
    expect(field('ميناء'), TextDirection.rtl);
    expect(field('المد عند الظهر'), TextDirection.rtl);
    await _answer(tester, call, direction: ChatTextDirection.leftToRight);
    await tester.pumpAndSettle();
    expect(field('ميناء'), TextDirection.ltr);
    expect(field('المد عند الظهر'), TextDirection.ltr);
  });

  testWidgets('the expanded message box turns as the inline one does', (
    tester,
  ) async {
    for (final (setting, text, direction) in const [
      (ChatTextDirection.auto, 'مرحبا', TextDirection.rtl),
      (ChatTextDirection.auto, 'Hello', TextDirection.ltr),
      (ChatTextDirection.rightToLeft, 'Hello', TextDirection.rtl),
    ]) {
      final controller = TextEditingController(text: text);
      addTearDown(controller.dispose);
      final now = ValueNotifier(setting);
      addTearDown(now.dispose);
      await tester.pumpWidget(
        ProviderScope(
          key: UniqueKey(),
          // An open chat's: a channel's message box doesn't go by it.
          overrides: [
            chatReadingDirectionProvider.overrideWithValue(
              ChatTextDirection.rightToLeft,
            ),
          ],
          child: MaterialApp(
            theme: AppTheme.light(TweakcnThemes.t3Chat),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: Scaffold(
              body: ExpandedTextEditorSheet(
                controller: controller,
                direction: now,
                onSend: () {},
                onClose: () {},
              ),
            ),
          ),
        ),
      );
      expect(
        tester
            .state<EditableTextState>(find.byType(EditableText))
            .renderEditable
            .textDirection,
        direction,
        reason: '$setting, $text',
      );
      // The account's setting can come later than the sheet.
      now.value = ChatTextDirection.leftToRight;
      await tester.pump();
      expect(
        tester
            .state<EditableTextState>(find.byType(EditableText))
            .renderEditable
            .textDirection,
        TextDirection.ltr,
      );
    }
  });

  testWidgets('code stays left to right, whatever is around it', (
    tester,
  ) async {
    await _answer(
      tester,
      '- قائمة `rm -rf` هنا\n\n  ```sh\n  echo مرحبا\n  ```',
      direction: ChatTextDirection.rightToLeft,
    );
    expect(_of(tester, 'echo').rightToLeft, isFalse);
    expect(
      tester
          .widget<Text>(
            find.descendant(
              of: find.byType(InlineCodeChip),
              matching: find.byType(Text),
            ),
          )
          .textDirection,
      TextDirection.ltr,
    );
  });

  testWidgets('the setting wins over the text, and may change', (tester) async {
    const text = 'Hello world.\n\nمرحبا بالعالم.';
    await _answer(tester, text, direction: ChatTextDirection.rightToLeft);
    expect(_of(tester, 'Hello'), right);
    expect(_of(tester, 'مرحبا'), right);
    await _answer(tester, text, direction: ChatTextDirection.leftToRight);
    expect(_of(tester, 'Hello'), left);
    expect(_of(tester, 'مرحبا'), left);
    await _answer(tester, text);
    expect(_of(tester, 'مرحبا'), right);
  });

  testWidgets('a message has each paragraph on its side, and is no wider '
      'than its text', (tester) async {
    await _show(
      tester,
      const Align(
        alignment: Alignment.topRight,
        child: DirectedPlainText('Hello there, world\nمرحبا\n123\nBye'),
      ),
    );
    final texts = find.descendant(
      of: find.byType(DirectedPlainText),
      matching: find.byType(Text),
    );
    expect(
      [for (final text in texts.evaluate()) (text.widget as Text).data],
      ['Hello there, world', 'مرحبا\n123', 'Bye'],
    );
    expect(
      [
        for (final text in texts.evaluate())
          (text.widget as Text).textDirection,
      ],
      [TextDirection.ltr, TextDirection.rtl, TextDirection.ltr],
    );
    expect(tester.getSize(find.byType(DirectedPlainText)).width, lessThan(500));

    await _show(tester, const DirectedPlainText('Hello\nthere'));
    expect(find.text('Hello\nthere'), findsOneWidget);
  });

  testWidgets('the message box turns as the first letter is typed, and keeps '
      'the keyboard', (tester) async {
    final controller = TextEditingController();
    final focus = FocusNode();
    addTearDown(controller.dispose);
    addTearDown(focus.dispose);
    await _show(
      tester,
      TypedTextDirection(
        controller: controller,
        child: TextField(controller: controller, focusNode: focus),
      ),
    );
    TextDirection direction() => tester
        .state<EditableTextState>(find.byType(EditableText))
        .renderEditable
        .textDirection;
    focus.requestFocus();
    await tester.pump();
    final before = tester.state(find.byType(EditableText));
    expect(direction(), TextDirection.ltr);
    await tester.enterText(find.byType(TextField), '1 م');
    await tester.pump();
    expect(direction(), TextDirection.rtl);
    await tester.enterText(find.byType(TextField), 'a');
    await tester.pump();
    expect(direction(), TextDirection.ltr);
    expect(focus.hasFocus, isTrue);
    expect(tester.state(find.byType(EditableText)), same(before));
  });

  test('the rule agrees with intl on mixed text', () {
    // intl takes an emoji for a letter that reads left to right, Arabic digits
    // for letters, and the scripts after NKo for left to right: none is in here.
    const pieces = [
      'a', 'Z', 'é', 'Ω', 'я', '中', 'ש', 'ל', 'م', 'ر', 'گ', 'ܐ', 'ހ', 'ﺱ', //
      ' ', '1', '.', '*', '«', '\n', '(', '—', '#',
    ];
    final random = Random(736);
    for (var i = 0; i < 20000; i++) {
      final text = [
        for (var j = random.nextInt(12); j >= 0; j--)
          pieces[random.nextInt(pieces.length)],
      ].join();
      final reads = readsRightToLeft(text);
      expect(reads ?? false, intl.Bidi.startsWithRtl(text), reason: text);
      expect(reads == false, intl.Bidi.startsWithLtr(text), reason: text);
    }
  });
}
