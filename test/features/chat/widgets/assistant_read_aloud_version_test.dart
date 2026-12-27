import 'package:conduit/features/chat/providers/text_to_speech_provider.dart';
import 'package:conduit/features/chat/widgets/assistant_message_widget.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  testWidgets('Read Aloud says which version of an answer is shown', (
    tester,
  ) async {
    final read = <(String, String, String)>[];
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          textToSpeechControllerProvider.overrideWith(() => _Speech(read)),
          workerManagerProvider.overrideWithValue(_Inline()),
          isChatStreamingProvider.overrideWithValue(false),
        ],
        child: MaterialApp(
          theme: AppTheme.light(TweakcnThemes.t3Chat),
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: AssistantMessageWidget(
              message: ChatMessage(
                id: 'answer',
                role: 'assistant',
                content: 'Three herons.',
                timestamp: DateTime(2026),
                versions: [
                  ChatMessageVersion(
                    id: 'older',
                    content: 'Two herons.',
                    timestamp: DateTime(2026),
                  ),
                ],
              ),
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
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.volume_up_outlined));
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('Prev'));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.volume_up_outlined));
    await tester.pumpAndSettle();
    expect(read, [
      ('answer', 'answer', 'Three herons.'),
      ('answer', 'older', 'Two herons.'),
    ]);
  });
}

class _Speech extends TextToSpeechController {
  _Speech(this.read);

  final List<(String, String, String)> read;

  @override
  TextToSpeechState build() =>
      const TextToSpeechState(initialized: true, available: true);

  @override
  Future<void> readShown({
    required String messageId,
    required String shownId,
    required String text,
  }) async => read.add((messageId, shownId, text));
}

/// Runs its tasks at once.
class _Inline extends WorkerManager {
  _Inline() : super(maxConcurrentTasks: 1);

  @override
  Future<R> schedule<Q, R>(
    WorkerTask<Q, R> callback,
    Q message, {
    String? debugLabel,
  }) => Future<R>.value(callback(message));
}
