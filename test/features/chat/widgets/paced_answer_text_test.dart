import 'package:checks/checks.dart';
import 'package:conduit/features/chat/providers/text_to_speech_provider.dart';
import 'package:conduit/features/chat/widgets/assistant_message_widget.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/platform/touch_exploration.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit/shared/widgets/chat_action_button.dart';
import 'package:conduit/shared/widgets/markdown/streaming_markdown_widget.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

class _InactiveTts extends TextToSpeechController {
  @override
  TextToSpeechState build() => const TextToSpeechState();
}

const _frame = Duration(microseconds: 16667);
final _words = [for (var n = 0; n < 40; n++) 'word$n'].join(' ');

/// An answer's row, whose text is given as it arrives.
class _Row {
  _Row(this.tester, {this.media = const MediaQueryData()});

  final WidgetTester tester;
  final MediaQueryData media;
  final container = ProviderContainer(
    overrides: [
      streamingHapticsEnabledProvider.overrideWithValue(false),
      textToSpeechControllerProvider.overrideWith(_InactiveTts.new),
    ],
  );

  Future<void> show(String text, {bool ended = false, String id = 'answer'}) =>
      tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            theme: AppTheme.light(TweakcnThemes.t3Chat),
            localizationsDelegates: conduitLocalizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            builder: (context, child) => MediaQuery(
              data: MediaQuery.of(context).copyWith(
                disableAnimations: media.disableAnimations,
                accessibleNavigation: media.accessibleNavigation,
              ),
              child: child!,
            ),
            home: Scaffold(
              body: SingleChildScrollView(
                child: AssistantMessageWidget(
                  message: ChatMessage(
                    id: id,
                    role: 'assistant',
                    content: text,
                    timestamp: DateTime(2026),
                    isStreaming: !ended,
                    metadata: ended ? const {'responseDone': true} : null,
                  ),
                  isStreaming: !ended,
                  showFollowUps: false,
                  animateOnMount: false,
                  onCopy: () {},
                  onRegenerate: () {},
                  onDelete: () {},
                ),
              ),
            ),
          ),
        ),
      );

  /// How much of the answer is drawn.
  int get drawn => tester
      .widgetList<StreamingMarkdownWidget>(find.byType(StreamingMarkdownWidget))
      .fold(0, (sum, it) => sum + it.content.length);

  bool get hasButtons => find.byType(ChatActionButton).evaluate().isNotEmpty;

  double get height =>
      tester.getSize(find.byType(AssistantMessageWidget)).height;

  Future<List<int>> frames(int count) async {
    final drawn = <int>[];
    for (var n = 0; n < count; n++) {
      await tester.pump(_frame);
      drawn.add(this.drawn);
    }
    return drawn;
  }

  /// The answer has begun, and [_words] has arrived at once.
  Future<void> begin() async {
    addTearDown(container.dispose);
    await show('');
    await tester.pump();
    await show(_words);
  }
}

void main() {
  testWidgets('what arrives at once is let out over many frames', (
    tester,
  ) async {
    final row = _Row(tester);
    await row.begin();
    final drawn = await row.frames(60);
    check(drawn.first).isLessThan(_words.length ~/ 4);
    check(drawn.toSet().length).isGreaterThan(20);
    check(drawn.last).equals(_words.length);
  });

  testWidgets('the buttons come with the last word, in room kept for them', (
    tester,
  ) async {
    final row = _Row(tester);
    await row.begin();
    await row.frames(3);
    await row.show(_words, ended: true);
    check(row.drawn).isLessThan(_words.length);
    check(row.hasButtons).isFalse();
    double room() =>
        tester.getSize(find.byKey(const ValueKey('answer-buttons'))).height;
    final kept = room();
    check(kept).isGreaterThan(0);
    var height = row.height;
    for (var n = 0; n < 20; n++) {
      await tester.pump(_frame);
      check(row.hasButtons).equals(row.drawn == _words.length);
      check(row.height).isGreaterOrEqual(height);
      check(room()).equals(kept);
      height = row.height;
    }
    check(row.hasButtons).isTrue();
    await tester.pump(const Duration(seconds: 2));
    check(row.height).equals(height);
  });

  testWidgets('Stop shows all that has arrived in the next frame', (
    tester,
  ) async {
    final row = _Row(tester);
    await row.begin();
    await row.frames(3);
    check(row.drawn).isLessThan(_words.length);
    row.container.read(stoppedAnswersProvider.notifier).add({'answer'});
    await tester.pump();
    check(row.drawn).equals(_words.length);
    await row.show(_words, ended: true);
    check(row.hasButtons).isTrue();
  });

  testWidgets('Stop holds for a row made after it, and not for the next answer '
      'in the same row', (tester) async {
    final row = _Row(tester);
    await row.begin();
    await row.frames(3);
    row.container.read(stoppedAnswersProvider.notifier).add({'answer'});
    await tester.pump();
    await tester.pumpWidget(const SizedBox());
    await row.show(_words);
    await row.show('$_words and more of it');
    await tester.pump(_frame);
    check(row.drawn).equals('$_words and more of it'.length);
    await row.show(_words, id: 'next');
    await row.show('$_words and more of it', id: 'next');
    await tester.pump(_frame);
    check(row.drawn).isLessThan('$_words and more of it'.length);
  });

  testWidgets('text put in the place of what arrived is let out by its own '
      'markup', (tester) async {
    final row = _Row(tester);
    addTearDown(row.container.dispose);
    await row.show('');
    await tester.pump();
    await row.show('**Low water\nand then');
    await row.frames(3);
    check(row.drawn).equals(0);
    await row.show('Low water\nand then');
    check((await row.frames(30)).last).equals('Low water\nand then'.length);
  });

  for (final (name, text) in [
    ('in a line', 'Write `<details>` around it. $_words'),
    ('alone in a line of code', 'So:\n\n```html\n<details>\n$_words'),
    ('escaped', 'So:\n\\<details>\n$_words'),
  ]) {
    testWidgets(
      'a section only written about, $name, is let out like the rest',
      (tester) async {
        final row = _Row(tester);
        addTearDown(row.container.dispose);
        await row.show('');
        await tester.pump();
        await row.show(text);
        final drawn = await row.frames(70);
        check(drawn.first).isLessThan(text.length ~/ 4);
        check(drawn.toSet().length).isGreaterThan(20);
        check(drawn.last).equals(text.length);
      },
    );
  }

  for (final (name, media) in [
    ('Reduce Motion', const MediaQueryData(disableAnimations: true)),
    ('a screen reader', const MediaQueryData(accessibleNavigation: true)),
  ]) {
    testWidgets('with $name all is drawn as it arrives', (tester) async {
      final row = _Row(tester, media: media);
      await row.begin();
      await tester.pump();
      check(row.drawn).equals(_words.length);
      await row.show(_words, ended: true);
      check(row.hasButtons).isTrue();
    });
  }

  testWidgets('another app that looks at the window takes nothing away, and '
      'touch exploration does, from when it is on', (tester) async {
    addTearDown(() => touchExploration.value = null);
    touchExploration.value = false;
    final row = _Row(
      tester,
      media: const MediaQueryData(accessibleNavigation: true),
    );
    await row.begin();
    await row.frames(3);
    check(row.drawn).isLessThan(_words.length ~/ 2);
    touchExploration.value = true;
    await tester.pump();
    check(row.drawn).equals(_words.length);
    await row.show('$_words and more');
    await tester.pump();
    check(row.drawn).equals('$_words and more'.length);
    await row.show('$_words and more', ended: true);
    check(row.hasButtons).isTrue();
  });

  testWidgets('a row made again while its answer runs shows what was there', (
    tester,
  ) async {
    final row = _Row(tester);
    addTearDown(row.container.dispose);
    await row.show(_words);
    check(row.drawn).equals(_words.length);
    await row.show('$_words and some more of it');
    await tester.pump(_frame);
    final drawn = await row.frames(4);
    check(drawn.first).isGreaterOrEqual(_words.length);
    check(drawn.first).isLessThan('$_words and some more of it'.length);
  });

  testWidgets('words before a tool call are out once that comes', (
    tester,
  ) async {
    const tool =
        '\n\n<details type="tool_calls" name="lookup" done="true" id="a">'
        '<summary>Tool Executed</summary></details>\n\n';
    final row = _Row(tester);
    await row.begin();
    await row.frames(3);
    await row.show('$_words$tool$_words');
    await tester.pump(_frame);
    check(row.drawn).isGreaterOrEqual('$_words$tool'.trimRight().length);
    check(row.drawn).isLessThan('$_words$tool$_words'.length);
    final drawn = await row.frames(60);
    check(drawn.last).equals('$_words$tool$_words'.length);
  });

  testWidgets('an answer opened finished is there at once, with its buttons', (
    tester,
  ) async {
    final row = _Row(tester);
    addTearDown(row.container.dispose);
    await row.show(_words, ended: true);
    check(row.drawn).equals(_words.length);
    check(row.hasButtons).isTrue();
  });
}
