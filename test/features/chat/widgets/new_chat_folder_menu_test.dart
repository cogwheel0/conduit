import 'package:conduit/features/chat/widgets/new_chat_folder_menu.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/folder.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

class _Folders extends Folders {
  @override
  Future<List<Folder>> build() async => const [
    Folder(id: 'boats', name: 'Boats'),
    Folder(id: 'tides', name: 'Tides'),
  ];
}

class _Selected extends SelectedModel {
  @override
  Model? build() => const Model(id: 'm', name: 'M');
}

class _Active extends ActiveConversationNotifier {
  @override
  Conversation? build() => null;
}

class _History extends DirectHistoryPolicyController {
  @override
  DirectHistoryPolicy build() => DirectHistoryPolicy.localOnly;
}

void main() {
  testWidgets('a new chat names its folder, and can be taken out and put '
      'back', (tester) async {
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    addTearDown(PreferencesStore.debugReset);
    final container = ProviderContainer(
      overrides: [
        appSettingsProvider.overrideWithValue(const AppSettings()),
        activeConversationProvider.overrideWith(_Active.new),
        selectedModelProvider.overrideWith(_Selected.new),
        primaryAccountKindProvider.overrideWithValue(
          PrimaryAccountKind.openWebUi,
        ),
        isAuthenticatedProvider2.overrideWithValue(true),
        directHistoryPolicyProvider.overrideWith(_History.new),
        activeServerProvider.overrideWith((ref) async => null),
        reviewerModeProvider.overrideWithValue(false),
        apiServiceProvider.overrideWithValue(null),
        foldersAvailableProvider.overrideWithValue(true),
        foldersProvider.overrideWith(_Folders.new),
      ],
    );
    addTearDown(container.dispose);
    await container.read(foldersProvider.future);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: AppTheme.light(TweakcnThemes.t3Chat),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: const Scaffold(body: Center(child: NewChatFolderMenu())),
        ),
      ),
    );
    final menu = find.byKey(const ValueKey('new-chat-folder'));
    expect(menu, findsNothing);

    await container.read(newChatFolderChoiceProvider.notifier).choose('boats');
    await tester.pumpAndSettle();
    expect(find.text('Boats'), findsOneWidget);

    await tester.tap(menu);
    await tester.pumpAndSettle();
    await tester.tap(find.text('No Folder').last);
    await tester.pumpAndSettle();
    expect(container.read(pendingFolderIdProvider), isNull);
    // The same new chat, with its words.
    expect(container.read(newChatDraftFolderProvider), isNull);
    expect(find.text('No Folder'), findsOneWidget);

    await tester.tap(menu);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Boats').last);
    await tester.pumpAndSettle();
    expect(container.read(pendingFolderIdProvider), 'boats');
    // Back in the usual one, it follows a new choice.
    await container.read(newChatFolderChoiceProvider.notifier).choose('tides');
    await tester.pumpAndSettle();
    expect(find.text('Tides'), findsOneWidget);
  });
}
