import 'dart:async';

import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_connection_store.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:riverpod/riverpod.dart';

/// Clears what is unsent for Hermes connections that are gone, in each storage
/// that has some as it opens: a connection can be deleted, or signed out of,
/// while an account's isn't open, and deleting can fail.
///
/// The host's start holds it. Nothing else does this: whoever reads or writes
/// a draft can come in the middle of a change that is taken back.
final hermesGoneDraftsProvider = Provider<void>((ref) {
  Future<void> clear(AppDatabase? storage) async {
    if (storage == null) return;
    try {
      // Rarely anything is left. Only then are the connections loaded for it:
      // done sooner than the app does, that moves its start around.
      final saved = HermesConnectionStore.savedDraftIdentities();
      if (saved == null) return;
      final held = await storage.composerDraftsDao.hermesIdentities();
      if (!ref.mounted || saved.containsAll(held)) return;
      await ref
          .read(hermesConfigProvider.notifier)
          .withSavedDraftIdentities(
            (saved) => storage.trackComposerDraftWrite(
              () => storage.composerDraftsDao.keepHermesOf(saved),
            ),
          );
    } catch (error) {
      DebugLogger.warning(
        'gone-drafts-not-cleared',
        scope: 'hermes/connections',
        data: {'errorType': error.runtimeType.toString()},
      );
    }
  }

  void opened(AppDatabase? _, AppDatabase? storage) =>
      unawaited(clear(storage));
  ref
    ..listen<AppDatabase?>(appDatabaseProvider, opened, fireImmediately: true)
    ..listen<AppDatabase?>(
      directLocalDatabaseProvider,
      opened,
      fireImmediately: true,
    );
});
