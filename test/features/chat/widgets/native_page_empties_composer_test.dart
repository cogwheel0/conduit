import 'package:conduit/features/chat/providers/composer_draft_provider.dart';
import 'package:conduit/features/chat/views/native_chat_page_link.dart';
import 'package:conduit/features/chat/widgets/modern_chat_input.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/platform/conduit_platform_apis.g.dart';
import 'package:conduit/platform/native_chat_page.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_store.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../../../support/native_database.dart';

void main() {
  testWidgets('the draft under a shared text comes back once the native page '
      'empties the box by hand, and not before the answer to a send', (
    tester,
  ) async {
    final db = AppDatabase(NativeDatabase.memory());
    final store = ComposerDraftStore(db);
    final link = NativeChatPageLink(
      page: NativeChatPage(api: _PageApi()),
      onCoveredChanged: () {},
      handOffs: (_) => _NoHandOffs(),
    );
    addTearDown(link.dispose);
    final container = ProviderContainer(
      overrides: [
        composerDraftContextProvider.overrideWithValue((
          owner: (
            backend: 'example',
            account: 'paper',
            principal: 'reader',
            session: null,
          ),
          scope: 'new:',
          chatId: '',
          store: store,
          temporary: false,
        )),
        apiServiceProvider.overrideWithValue(null),
        reviewerModeProvider.overrideWithValue(false),
        isChatStreamingProvider.overrideWithValue(false),
        webSearchAvailableProvider.overrideWithValue(false),
        imageGenerationAvailableProvider.overrideWithValue(false),
      ],
    );
    String text() =>
        tester.widget<TextField>(find.byType(TextField)).controller!.text;
    try {
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            localizationsDelegates: conduitLocalizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: Scaffold(
              body: ModernChatInput(onSendMessage: (_) {}, nativePage: link),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), 'My draft');
      await tester.pumpAndSettle();
      container.read(prefilledInputTextProvider.notifier).set('Shared');
      await tester.pumpAndSettle();
      expect(text(), 'Shared');

      expect(link.composer!.applyDraft(null, ''), isTrue);
      await tester.pumpAndSettle();
      expect(text(), 'My draft');

      container.read(prefilledInputTextProvider.notifier).set('Shared');
      await tester.pumpAndSettle();
      // Another chat's send leaves the box as it is.
      link.composer!.sendStarted(1, 'another', queued: false);
      await tester.pumpAndSettle();
      expect(text(), 'Shared');
      link.composer!.sendStarted(2, null, queued: false);
      expect(link.composer!.applyDraft(null, ''), isTrue);
      await tester.pumpAndSettle();
      expect(text(), isEmpty);
      final kept = await pumpDatabaseOperation(
        tester,
        () => store.read('new:', ''),
      );
      expect(kept, contains('My draft'));

      // Refused, the page puts its words back; emptied by hand from there, or
      // sent once more and taken, the draft is back.
      link.composer!.sendSettled(2, false);
      expect(link.composer!.applyDraft(null, 'Shared'), isTrue);
      await tester.pumpAndSettle();
      link.composer!.sendStarted(3, null, queued: false);
      expect(link.composer!.applyDraft(null, ''), isTrue);
      await tester.pumpAndSettle();
      expect(text(), isEmpty);
      link.composer!.sendSettled(3, true);
      await tester.pumpAndSettle();
      expect(text(), 'My draft');

      // Queued, or handed to a running turn, it was taken too.
      container.read(prefilledInputTextProvider.notifier).set('Shared');
      await tester.pumpAndSettle();
      link.composer!.sendStarted(4, null, queued: true);
      expect(link.composer!.applyDraft(null, ''), isTrue);
      await tester.pumpAndSettle();
      expect(text(), isEmpty);
      link.composer!.sendSettled(4, true);
      await tester.pumpAndSettle();
      expect(text(), 'My draft');
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      container.dispose();
      await pumpDatabaseOperation(tester, db.close);
    }
  });
}

class _PageApi implements NativeChatPageHostApi {
  @override
  dynamic noSuchMethod(Invocation invocation) => Future<void>.value();
}

class _NoHandOffs extends Fake implements NativeChatPageHandOffs {}
