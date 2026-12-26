import 'package:conduit/features/chat/providers/composer_draft_provider.dart';
import 'package:conduit/features/chat/widgets/modern_chat_input.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_store.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../../../support/native_database.dart';

class _Active extends ActiveConversationNotifier {
  @override
  Conversation? build() => null;

  void show(Conversation chat) => state = chat;
}

class _Messages extends ChatMessagesNotifier {
  @override
  List<ChatMessage> build() => const [];
}

void main() {
  testWidgets('a new chat\'s words left before the storage was open are saved '
      'as it opens, with a read-only chat on screen', (tester) async {
    final db = AppDatabase(NativeDatabase.memory());
    AppDatabase? opened;
    final container = ProviderContainer(
      overrides: [
        appDatabaseProvider.overrideWith((ref) => opened),
        openWebUiAccountAvailableProvider.overrideWithValue(true),
        primaryAccountKindProvider.overrideWithValue(
          PrimaryAccountKind.openWebUi,
        ),
        activeServerProvider.overrideWith((ref) async => null),
        currentUserProvider2.overrideWithValue(null),
        activeConversationProvider.overrideWith(_Active.new),
        chatMessagesProvider.overrideWith(_Messages.new),
        apiServiceProvider.overrideWithValue(null),
        reviewerModeProvider.overrideWithValue(false),
        isChatStreamingProvider.overrideWithValue(false),
        webSearchAvailableProvider.overrideWithValue(false),
        imageGenerationAvailableProvider.overrideWithValue(false),
      ],
    );
    try {
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            localizationsDelegates: conduitLocalizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: Scaffold(body: ModernChatInput(onSendMessage: (_) {})),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), 'Pack the kite.');
      await tester.pumpAndSettle();
      (container.read(activeConversationProvider.notifier) as _Active).show(
        withChatStorageProvenance(
          Conversation(
            id: 'harbour',
            title: 'Harbour',
            userId: 'another-reader',
            createdAt: DateTime.utc(2026),
            updatedAt: DateTime.utc(2026),
          ),
          ChatStorageKind.openWebUi,
        ),
      );
      await tester.pumpAndSettle();
      final shown = container.read(composerDraftContextProvider);
      expect(shown.scope, 'readonly');

      opened = db;
      container.invalidate(appDatabaseProvider);
      await tester.pumpAndSettle();
      expect(container.read(composerDraftContextProvider), shown);
      final kept = await pumpDatabaseOperation(
        tester,
        () => ComposerDraftStore(db).read('new:', ''),
      );
      expect(kept, contains('Pack the kite.'));
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      container.dispose();
      await pumpDatabaseOperation(tester, db.close);
    }
  });
}
