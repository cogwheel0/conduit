import 'package:checks/checks.dart';
import 'package:conduit/features/chat/providers/text_to_speech_provider.dart';
import 'package:conduit/features/chat/widgets/assistant_message_widget.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit_core/database/daos/outbox_https_only.dart';
import 'package:conduit_core/features/chat/providers/queued_completion_provider.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/openwebui_registry.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/services/optimized_storage_service.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mocktail/mocktail.dart';

class _NoSpeech extends TextToSpeechController {
  @override
  TextToSpeechState build() => const TextToSpeechState();
}

class _Storage extends Mock implements OptimizedStorageService {}

/// The card of a message whose server takes messages at https only.
void main() {
  final l10n = lookupAppLocalizations(const Locale('en'));

  testWidgets('it offers Use https in place of Retry, and says why the '
      'address stayed', (tester) async {
    const server = ServerConfig(
      id: 'account-1',
      name: 'Harbour',
      url: 'http://chat.example',
    );
    final storage = _Storage();
    when(() => storage.endpointSelection).thenReturn(const {});
    when(storage.getReviewerMode).thenAnswer((_) async => false);
    var asked = 0;
    when(storage.getOpenWebUiRegistryStrict).thenAnswer((_) async {
      asked++;
      // The account's server is gone from the saved ones.
      return OpenWebUiRegistry.empty.mergeServerConfigs([
        server.copyWith(url: 'http://other.example'),
      ]);
    });
    final message = ChatMessage(
      id: 'waiting',
      role: 'assistant',
      content: '',
      timestamp: DateTime(2024),
      isStreaming: true,
    );
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          textToSpeechControllerProvider.overrideWith(_NoSpeech.new),
          optimizedStorageServiceProvider.overrideWithValue(storage),
          activeServerProvider.overrideWith((_) async => server),
          queuedCompletionInfoForMessageProvider('waiting').overrideWith(
            (ref) => Stream<QueuedCompletionInfo?>.value(
              const QueuedCompletionInfo(
                databaseOwner: Object(),
                seq: 42,
                chatId: 'chat-1',
                scopedChatId: 'chat-1',
                assistantMessageId: 'waiting',
                phase: QueuedCompletionPhase.pending,
                isOffline: false,
                lastError: kHttpsOnlyError,
              ),
            ),
          ),
        ],
        child: MaterialApp(
          theme: AppTheme.light(TweakcnThemes.conduit),
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: AssistantMessageWidget(
              message: message,
              isStreaming: true,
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
    await tester.pump();

    expect(find.text(l10n.serverTakesHttpsOnly), findsOne);
    expect(find.text(l10n.retry), findsNothing);
    expect(find.text(l10n.cancel), findsOne);

    await tester.tap(find.text(l10n.serverHttpsOfferAccept));
    for (var i = 0; i < 5; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    check(asked).isGreaterThan(0);
    expect(find.text(l10n.errorMessage), findsOne);
    // It can be tried again.
    expect(find.text(l10n.serverHttpsOfferAccept), findsOne);
    await tester.pump(const Duration(seconds: 10));
  });
}
