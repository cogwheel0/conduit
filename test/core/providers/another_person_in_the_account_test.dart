import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit/core/providers/app_startup_providers.dart';
import 'package:conduit/core/services/media_upload_controller.dart';
import 'package:conduit/features/chat/widgets/modern_chat_input.dart';
import 'package:conduit/features/navigation/providers/sidebar_search_providers.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/auth/openwebui_account_owner_marker.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/chat/providers/attached_files_provider.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/providers/context_attachments_provider.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/persistence/account_scoped_preferences.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/providers/account_change_chats.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/ports/key_value_store.dart'
    show InMemoryKeyValueStore;
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../../support/native_database.dart';

const _entry = ServerConfig(
  id: 'entry',
  name: 'Lab',
  url: 'https://lab.example',
);
const _linnet = User(
  id: 'linnet',
  username: 'linnet',
  email: 'linnet@example.com',
  role: 'user',
);
const _wren = User(
  id: 'wren',
  username: 'wren',
  email: 'wren@example.com',
  role: 'user',
);

class _Auth extends AuthStateManager {
  @override
  Future<AuthState> build() async => _in(_linnet, 'token-linnet');

  void publish(AuthState next) => state = AsyncData(next);
}

AuthState _in(User user, String token) => AuthState(
  status: AuthStatus.authenticated,
  token: token,
  account: _entry.id,
  user: user,
);

class _NoIsolation extends OpenWebUiAccountStorageIsolation {
  @override
  void build() {}
}

class _NoModel extends SelectedModel {
  @override
  Null build() => null;
}

final class _Markers implements OpenWebUiAccountOwnerMarkerStore {
  @override
  OpenWebUiAccountOwnerMarker? read(String serverId) => null;

  @override
  Future<void> remove(String serverId) async {}

  @override
  Future<void> write(
    String serverId,
    OpenWebUiAccountOwnerMarker marker,
  ) async {}
}

/// Deals with the files that are left once [_ready] is done.
final class _SlowFiles extends MediaUploadController {
  _SlowFiles(super.ref, this._ready);

  final Future<void> _ready;

  @override
  Future<void> retireAttachmentOwnership(
    MediaAttachmentOwnershipSnapshot snapshot,
  ) async {
    await _ready;
    await super.retireAttachmentOwnership(snapshot);
  }
}

enum _Shown {
  storedChat,
  temporaryChat,
  newChat,

  /// Kept on this device, whoever is signed in.
  directChat,
  hermesChat;

  bool get isTheDevices => this == directChat || this == hermesChat;
}

/// Somebody else signs in to the account in use, whose session ended: its id
/// stays, and all that was on screen was the other's.
void main() {
  setUp(() {
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    addTearDown(PreferencesStore.debugReset);
  });

  // What is on screen goes as the session ends, but not once a sign-in is under
  // way before the files are dealt with, the app's own or somebody's.
  for (final shown in _Shown.values) {
    for (final (who, user) in [
      ('somebody else', _wren),
      ('the same', _linnet),
    ]) {
      testWidgets('$who signs in with ${shown.name} on screen', (tester) async {
        final databases = [
          AppDatabase(NativeDatabase.memory()),
          AppDatabase(NativeDatabase.memory()),
        ];
        final folder = Directory.systemTemp.createTempSync('reeds');
        addTearDown(() => folder.deleteSync(recursive: true));
        final file = File('${folder.path}/reeds.png')..writeAsBytesSync([1]);
        final filesDealtWith = Completer<void>();
        AppDatabase? open = databases.first;
        final container = ProviderContainer(
          overrides: [
            authStateManagerProvider.overrideWith(_Auth.new),
            openWebUiAccountOwnerMarkerStoreProvider.overrideWithValue(
              _Markers(),
            ),
            openWebUiAccountStorageIsolationProvider.overrideWith(
              _NoIsolation.new,
            ),
            activeServerProvider.overrideWith((ref) async => _entry),
            primaryAccountKindProvider.overrideWithValue(
              PrimaryAccountKind.openWebUi,
            ),
            appDatabaseProvider.overrideWith((ref) => open),
            openWebUiAccountAvailableProvider.overrideWithValue(true),
            apiServiceProvider.overrideWithValue(null),
            reviewerModeProvider.overrideWithValue(false),
            selectedModelProvider.overrideWith(_NoModel.new),
            mediaUploadControllerProvider.overrideWith(
              (ref) => _SlowFiles(ref, filesDealtWith.future),
            ),
            isChatStreamingProvider.overrideWithValue(false),
            webSearchAvailableProvider.overrideWithValue(false),
            imageGenerationAvailableProvider.overrideWithValue(false),
          ],
        );
        String box() => tester
            .widget<TextField>(find.byType(TextField).first)
            .controller!
            .text;
        try {
          await container.read(authStateManagerProvider.future);
          await container.read(activeServerProvider.future);
          container.read(openWebUiDatabaseAccessProvider.notifier).open();
          container
              .read(openWebUiCertifiedDatabaseServerProvider.notifier)
              .set(_entry.id);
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
          final cleanup = container.listen(
            userScopedProviderCleanupProvider,
            (_, _) {},
          );
          addTearDown(cleanup.close);
          final search = container.read(sidebarSearchFieldControllerProvider);
          final chat = switch (shown) {
            _Shown.storedChat => withChatStorageProvenance(
              Conversation(
                id: 'reeds',
                title: 'Reeds',
                createdAt: DateTime.utc(2026),
                updatedAt: DateTime.utc(2026),
              ),
              ChatStorageKind.openWebUi,
            ),
            _Shown.temporaryChat => asTheAccounts(
              Conversation(
                id: 'local:tide',
                title: 'Tide',
                createdAt: DateTime.utc(2026),
                updatedAt: DateTime.utc(2026),
              ),
            ),
            _Shown.newChat => null,
            _Shown.directChat => withChatStorageProvenance(
              Conversation(
                id: 'direct-local:pier',
                title: 'Pier',
                createdAt: DateTime.utc(2026),
                updatedAt: DateTime.utc(2026),
              ),
              ChatStorageKind.directLocal,
            ),
            _Shown.hermesChat => Conversation(
              id: 'local:hermes_s1',
              title: 'Ferry',
              metadata: const {'backend': 'hermes'},
              createdAt: DateTime.utc(2026),
              updatedAt: DateTime.utc(2026),
            ),
          };
          container.read(activeConversationProvider.notifier).set(chat);
          await tester.pumpAndSettle();
          await tester.enterText(
            find.byType(TextField).first,
            'Half a thought',
          );
          search.text = 'heron';
          container
              .read(contextAttachmentsProvider.notifier)
              .addNote(noteId: 'n1', displayName: 'Field notes');
          container.read(attachedFilesProvider.notifier).addFiles([
            LocalAttachment(file: file, displayName: 'reeds.png'),
          ]);
          final choice = accountScopedPreferenceKey(
            PreferenceKeys.defaultModel,
            _entry.id,
          );
          await PreferencesStore.put(choice, 'linnets-model');
          await tester.pumpAndSettle();

          final auth =
              container.read(authStateManagerProvider.notifier) as _Auth;
          open = null;
          container
              .read(openWebUiDatabaseAccessProvider.notifier)
              .reenterBootstrap();
          container
              .read(openWebUiCertifiedDatabaseServerProvider.notifier)
              .clear();
          auth.publish(const AuthState(status: AuthStatus.tokenExpired));
          container.invalidate(appDatabaseProvider);
          await tester.pump(const Duration(seconds: 3));
          final before = container.read(activeConversationProvider)?.id;
          check(before).equals(chat?.id);
          open = user == _linnet ? databases.first : databases.last;
          auth.publish(_in(user, 'token-new'));
          container.read(openWebUiDatabaseAccessProvider.notifier).open();
          container
              .read(openWebUiCertifiedDatabaseServerProvider.notifier)
              .set(_entry.id);
          container.invalidate(appDatabaseProvider);
          await tester.pumpAndSettle();

          filesDealtWith.complete();
          await tester.pumpAndSettle();

          final (left, words) = (
            container.read(activeConversationProvider)?.id,
            box(),
          );
          if (user == _wren) {
            check(left).equals(shown.isTheDevices ? chat!.id : null);
            check(words).isEmpty();
            check(container.read(attachedFilesProvider)).isEmpty();
            check(container.read(contextAttachmentsProvider)).isEmpty();
            check(search.text).isEmpty();
            check(PreferencesStore.getString(choice)).isNull();
          } else {
            check(left).equals(before);
            if (shown == _Shown.newChat) {
              check(words).equals('Half a thought');
            }
            check(search.text).equals('heron');
            check(PreferencesStore.getString(choice)).equals('linnets-model');
          }
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          container.dispose();
          for (final database in databases) {
            await pumpDatabaseOperation(tester, database.close);
          }
        }
      });
    }
  }
}
