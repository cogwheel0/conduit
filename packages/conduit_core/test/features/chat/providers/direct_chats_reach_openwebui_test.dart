import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart'
    show libreChatDatabaseProvider;
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

void main() {
  late bool warned;
  setUpAll(() {
    warned = driftRuntimeOptions.dontWarnAboutMultipleDatabases;
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  });
  tearDownAll(
    () => driftRuntimeOptions.dontWarnAboutMultipleDatabases = warned,
  );

  AppDatabase database() {
    final database = AppDatabase(NativeDatabase.memory());
    addTearDown(database.close);
    return database;
  }

  for (final (what, signedIn, store, libreChat, offered) in [
    ('a signed-in account with its store', true, true, false, true),
    // Opening still: a send waits for it, and is saved there.
    ('an account whose store is not open yet', true, false, false, true),
    ('an account signed out', false, true, false, false),
    ('LibreChat, an Open WebUI account beside it', true, true, true, false),
  ]) {
    test('where new Direct chats go is ${offered ? '' : 'not '}the user\'s to '
        'choose with $what', () {
      final container = ProviderContainer(
        overrides: [
          isAuthenticatedProvider2.overrideWithValue(signedIn),
          appDatabaseProvider.overrideWithValue(store ? database() : null),
          directLocalDatabaseProvider.overrideWithValue(database()),
          libreChatDatabaseProvider.overrideWithValue(
            libreChat ? database() : null,
          ),
          primaryAccountKindProvider.overrideWithValue(
            libreChat
                ? PrimaryAccountKind.libreChat
                : PrimaryAccountKind.openWebUi,
          ),
        ],
      );
      addTearDown(container.dispose);
      check(container.read(directChatsReachOpenWebUiProvider)).equals(offered);
      // Never missing where such a chat would be stored.
      final location = container
          .read(chatDatabaseRepositoryProvider)
          .chooseForNewDirectChat(
            DirectChatSyncPreference.syncWithOpenWebUiWhenAvailable,
          );
      if (signedIn && location.storage == ChatStorageKind.openWebUi) {
        check(offered).isTrue();
      }
    });
  }

  test('a store that cannot be opened takes neither the choice nor its page '
      'away', () {
    final container = ProviderContainer(
      retry: (_, _) => null,
      overrides: [
        isAuthenticatedProvider2.overrideWithValue(true),
        appDatabaseProvider.overrideWith(
          (_) => throw StateError('not opened'),
        ),
        primaryAccountKindProvider.overrideWithValue(
          PrimaryAccountKind.openWebUi,
        ),
      ],
    );
    addTearDown(container.dispose);
    check(container.read(directChatsReachOpenWebUiProvider)).isTrue();
  });
}
