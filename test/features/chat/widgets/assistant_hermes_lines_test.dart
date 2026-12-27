import 'package:checks/checks.dart';
import 'package:conduit/features/chat/providers/text_to_speech_provider.dart';
import 'package:conduit/features/chat/widgets/assistant_message_widget.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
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
}
