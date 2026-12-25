import 'package:conduit/features/chat/providers/text_to_speech_provider.dart';
import 'package:conduit/features/chat/widgets/assistant_message_widget.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/theme_extensions.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

class _InactiveTts extends TextToSpeechController {
  @override
  TextToSpeechState build() => const TextToSpeechState();
}

void main() {
  testWidgets("the model's name above an answer follows a change of theme", (
    tester,
  ) async {
    Future<Color?> shown(ThemeData theme) async {
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            apiServiceProvider.overrideWithValue(null),
            textToSpeechControllerProvider.overrideWith(_InactiveTts.new),
            streamingHapticsEnabledProvider.overrideWithValue(false),
          ],
          child: MaterialApp(
            theme: theme,
            themeAnimationDuration: Duration.zero,
            localizationsDelegates: conduitLocalizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: Scaffold(
              body: SingleChildScrollView(
                child: AssistantMessageWidget(
                  message: ChatMessage(
                    id: 'answer',
                    role: 'assistant',
                    content: 'Reeds.',
                    timestamp: DateTime(2026),
                    metadata: const {'responseDone': true},
                  ),
                  modelName: 'Heron',
                  isStreaming: false,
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
      await tester.pump();
      final name = find.text('Heron');
      expect(
        tester.widget<Text>(name).style?.color,
        tester.element(name).conduitTheme.textSecondary,
      );
      return tester.widget<Text>(name).style?.color;
    }

    final light = await shown(AppTheme.light(TweakcnThemes.conduit));
    expect(await shown(AppTheme.dark(TweakcnThemes.conduit)), isNot(light));
  });
}
