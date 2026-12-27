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
  for (final (model, content, streaming, shown, hidden) in [
    (
      'hermes:agent:default',
      'Tell me: $line',
      false,
      'Which tide?',
      '::choice',
    ),
    ('hermes:agent:default', 'Tell me: ::choice{tit', true, 'Tell me:', '::'),
    ('demo-large', 'Tell me: $line', false, '::choice', '• '),
  ]) {
    testWidgets('$model, ${streaming ? 'written' : 'done'}: shows "$shown"', (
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
                ),
                isStreaming: streaming,
                showFollowUps: false,
                animateOnMount: false,
                onCopy: () {},
              ),
            ),
          ),
        ),
      );
      await tester.pump(const Duration(seconds: 1));
      await tester.pump(const Duration(seconds: 1));
      check(find.textContaining(shown, findRichText: true).evaluate())
          .isNotEmpty();
      check(find.textContaining(hidden, findRichText: true).evaluate())
          .isEmpty();
    });
  }
}
