import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit/features/chat/providers/text_to_speech_provider.dart';
import 'package:conduit/features/chat/widgets/assistant_message_widget.dart';
import 'package:conduit/features/chat/widgets/choice_row.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit/shared/widgets/conduit_components.dart';
import 'package:conduit_core/features/chat/services/chat_draft_queue.dart';
import 'package:conduit_core/features/hermes/providers/hermes_thoughts_shown.dart';
import 'package:conduit_core/features/hermes/services/hermes_answer_text.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/services/settings_service.dart'
    show streamingHapticsEnabledProvider;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

class _Silent extends TextToSpeechController {
  @override
  TextToSpeechState build() => const TextToSpeechState();
}

void main() {
  const line = '::choice{title="Which tide?" options="High|Low"}';
  const hermes = 'hermes:agent:default';
  for (final (model, older, content, streaming, shown, hidden) in [
    (hermes, null, 'Tell me: $line', false, 'Which tide?', '::choice'),
    (hermes, null, 'Tell me: ::choice{tit', true, 'Tell me:', '::'),
    ('demo-large', null, 'Tell me: $line', false, '::choice', '• '),
    // An earlier version is read by its own model.
    ('demo-large', hermes, 'Tell me: $line', false, 'Which tide?', '::choice'),
    (hermes, 'demo-large', 'Tell me: $line', false, '::choice', '• '),
  ]) {
    testWidgets('$model, $older before it, '
        '${streaming ? 'written' : 'done'}: shows "$shown"', (
      tester,
    ) async {
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            textToSpeechControllerProvider.overrideWith(_Silent.new),
            streamingHapticsEnabledProvider.overrideWithValue(false),
          ],
          child: MaterialApp(
            theme: AppTheme.light(TweakcnThemes.t3Chat),
            localizationsDelegates: conduitLocalizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: Scaffold(
              body: AssistantMessageWidget(
                message: ChatMessage(
                  id: 'tide',
                  role: 'assistant',
                  content: content,
                  timestamp: DateTime.utc(2026),
                  model: model,
                  isStreaming: streaming,
                  versions: [
                    if (older != null)
                      ChatMessageVersion(
                        id: 'tide',
                        content: content,
                        timestamp: DateTime.utc(2026),
                        model: older,
                      ),
                  ],
                ),
                isStreaming: streaming,
                showFollowUps: false,
                animateOnMount: false,
                onCopy: () {},
                onRegenerate: () {},
              ),
            ),
          ),
        ),
      );
      await tester.pump(const Duration(seconds: 1));
      await tester.pump(const Duration(seconds: 1));
      if (older != null) {
        await tester.tap(find.bySemanticsLabel('Prev'));
        await tester.pump(const Duration(seconds: 1));
        await tester.pump(const Duration(seconds: 1));
      }
      check(find.textContaining(shown, findRichText: true).evaluate())
          .isNotEmpty();
      check(find.textContaining(hidden, findRichText: true).evaluate())
          .isEmpty();
    });
  }

  testWidgets('a question is answered by one tap, and offers none once it is '
      'answered', (tester) async {
    final sent = <String>[];
    var taken = Completer<bool>();
    final waits = NotifierProvider<_Shows, bool>(_Shows.new);
    late final ProviderContainer container;
    Future<void> show({
      String content = 'Tell me: $line',
      bool last = true,
      bool readOnly = false,
      bool older = false,
      String? place,
    }) async {
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            textToSpeechControllerProvider.overrideWith(_Silent.new),
            streamingHapticsEnabledProvider.overrideWithValue(false),
            activeChatHasWaitingMessageProvider.overrideWith((ref) => ref.watch(waits)),
          ],
          child: MaterialApp(
            theme: AppTheme.light(TweakcnThemes.t3Chat),
            localizationsDelegates: conduitLocalizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: Scaffold(
              body: AssistantMessageWidget(
                key: ValueKey(place ?? content),
                message: ChatMessage(
                  id: 'tide',
                  role: 'assistant',
                  content: content,
                  timestamp: DateTime.utc(2026),
                  model: hermes,
                  versions: [
                    if (older)
                      ChatMessageVersion(
                        id: 'tide',
                        content: content,
                        timestamp: DateTime.utc(2026),
                        model: hermes,
                      ),
                  ],
                ),
                showFollowUps: last,
                readOnly: readOnly,
                animateOnMount: false,
                onFollowUpSelected: (words) {
                  sent.add(words);
                  return taken.future;
                },
              ),
            ),
          ),
        ),
      );
      await tester.pump(const Duration(seconds: 1));
      await tester.pump(const Duration(seconds: 1));
    }

    Finder button(String words) => find.widgetWithText(ConduitButton, words);
    Future<void> tap(String words) async {
      await tester.tap(button(words), warnIfMissed: false);
      await tester.pump();
    }

    await show();
    container = ProviderScope.containerOf(
      tester.element(find.byType(AssistantMessageWidget)),
    );
    container.read(waits.notifier).set(false);
    await tester.pump(const Duration(seconds: 1));
    await tap('High');
    await tap('High');
    await tap('Low');
    check(sent).deepEquals(['High']);

    // The chat didn't take it: it can be tapped again.
    taken.complete(false);
    await tester.pump();
    taken = Completer<bool>();
    await tap('Low');
    check(sent).deepEquals(['High', 'Low']);
    taken.complete(true);
    await tester.pump();
    await tap('High');
    check(sent).deepEquals(['High', 'Low']);

    // A message that waits to be sent answers it, too.
    container.read(waits.notifier).set(true);
    await tester.pump(const Duration(seconds: 1));
    check(button('High').evaluate()).isEmpty();
    container.read(waits.notifier).set(false);
    await tester.pump(const Duration(seconds: 1));
    check(button('High').evaluate()).length.equals(1);

    await show(last: false);
    check(button('High').evaluate()).isEmpty();
    await show(readOnly: true);
    check(button('High').evaluate()).isEmpty();

    await show(older: true);
    check(button('High').evaluate()).length.equals(1);
    await tester.tap(find.bySemanticsLabel('Prev'));
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 1));
    check(button('High').evaluate()).isEmpty();

    await show(content: '::confirm{title="Go out?" danger="true"}');
    check(
      tester.widget<ConduitButton>(button('Yes')).isDestructive,
    ).isTrue();
    check(tester.widget<ConduitButton>(button('No')).isDestructive).isFalse();

    // Of several, those chosen go together, in the order they were asked in.
    sent.clear();
    taken = Completer<bool>();
    const several = '::multiselect{title="Which tides?" options="High|Low, late|Neap"}';
    await show(content: several);
    bool rests() => tester.widget<ConduitButton>(button('Send')).onPressed == null;
    Finder row(String words) => find.widgetWithText(ChoiceRow, words);
    Future<void> choose(String words) async {
      await tester.tap(row(words));
      await tester.pump();
    }

    check(rests()).isTrue();
    await choose('High');
    check(rests()).isFalse();
    await choose('High');
    check(rests()).isTrue();
    await choose('Neap');
    await choose('Low, late');

    // Built anew, as when it was out of view, it has them still.
    await show(content: several, last: false);
    check(find.byType(ChoiceRow).evaluate()).isEmpty();
    await show(content: several);
    check([
      for (final it in tester.widgetList<ChoiceRow>(find.byType(ChoiceRow)))
        it.selected,
    ]).deepEquals([false, true, true]);

    await tap('Send');
    await tap('Send');
    await choose('High');
    check(sent).deepEquals(['Low, late\nNeap']);
    taken.complete(false);
    await tester.pump();
    check(rests()).isFalse();

    // Regenerated, the answer keeps its id and asks something else: what was ticked
    // was for the question before, also of an answer that is there again.
    for (final place in [several, 'built anew']) {
      for (final other in ['Low|Ebb', 'Neap|Ebb']) {
        await show(content: several);
        check(rests()).isFalse();
        await show(
          content: '::multiselect{title="And then?" options="$other"}',
          place: place,
        );
        check([
          for (final it in tester.widgetList<ChoiceRow>(find.byType(ChoiceRow)))
            (it.label, it.selected),
        ]).deepEquals([for (final words in other.split('|')) (words, false)]);
        check(rests()).isTrue();
      }
    }
  });

  testWidgets('a thought goes where Hermes hides it, and is back once it shows '
      'it', (tester) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          textToSpeechControllerProvider.overrideWith(_Silent.new),
          streamingHapticsEnabledProvider.overrideWithValue(false),
          activeHermesThoughtsShownProvider.overrideWith(
            (ref) => ref.watch(_shows),
          ),
        ],
        child: MaterialApp(
          theme: AppTheme.light(TweakcnThemes.t3Chat),
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: AssistantMessageWidget(
              message: ChatMessage(
                id: 'tide',
                role: 'assistant',
                content: 'High at six.',
                timestamp: DateTime.utc(2026),
                model: hermes,
                metadata: withHermesThoughts(null, [(at: 0, text: 'The moon.')]),
              ),
              isStreaming: false,
              showFollowUps: false,
              animateOnMount: false,
              onCopy: () {},
              onRegenerate: () {},
            ),
          ),
        ),
      ),
    );
    final container = ProviderScope.containerOf(
      tester.element(find.byType(AssistantMessageWidget)),
    );
    for (final shows in [true, false, true]) {
      container.read(_shows.notifier).set(shows);
      await tester.pump(const Duration(seconds: 1));
      await tester.pump(const Duration(seconds: 1));
      check(find.textContaining('High at six.', findRichText: true).evaluate())
          .isNotEmpty();
      check(
        because: '$shows',
        find.textContaining('Thought', findRichText: true).evaluate(),
      ).length.equals(shows ? 1 : 0);
    }
  });
}

final class _Shows extends Notifier<bool> {
  @override
  bool build() => true;

  void set(bool value) => state = value;
}

final _shows = NotifierProvider<_Shows, bool>(_Shows.new);
