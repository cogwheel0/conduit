import 'dart:async';

import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/chat/composer/draft_boxes.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_connection_store.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:riverpod/riverpod.dart';

/// Whose the drafts of the Hermes connection in use are
/// ([HermesConnectionStore.draftOwner]).
final hermesDraftOwnerProvider = Provider<String?>((ref) {
  final id = ref.watch(hermesActiveConnectionIdProvider);
  for (final profile in ref.watch(hermesConnectionsProvider)) {
    if (profile.id == id) return HermesConnectionStore.draftOwner(profile);
  }
  return null;
});

/// Clears what is unsent for owners that no saved Hermes connection has any
/// more, as [gone] tells ([HermesConnectionSave.draftOwnerGone]): what the
/// message boxes hold, at once, what is stored on the device and in the open
/// account, and the copies of files that only those had. To be called in the
/// connections' queue: a change under way can still be taken back.
Future<void> clearGoneHermesDrafts(
  Ref ref,
  bool Function(String owner) gone,
) async {
  final boxes = ref.read(draftBoxesProvider)..clearHermes(gone);
  // Each on its own: what fails keeps nothing of the others.
  await Future.wait([
    _clear(() => ref.read(directLocalDatabaseProvider), gone),
    _clear(() => ref.read(appDatabaseProvider), gone),
  ]);
  if (boxes.watcher case final watcher?) unawaited(watcher.sweep());
}

Future<void> _clear(
  AppDatabase? Function() open,
  bool Function(String owner) gone,
) async {
  try {
    final storage = open();
    await storage?.trackComposerDraftWrite(
      () => storage.composerDraftsDao.clearHermes(gone),
    );
  } catch (error) {
    DebugLogger.warning(
      'gone-drafts-not-cleared',
      scope: 'hermes/connections',
      data: {'errorType': error.runtimeType.toString()},
    );
  }
}

/// Does that for each storage as it opens: a connection can be changed while an
/// account's isn't open, the app can stop in between, and deleting can fail.
///
/// The host's start holds it.
final hermesGoneDraftsProvider = Provider<void>((ref) {
  Future<void> look(AppDatabase? storage) async {
    if (storage == null) return;
    try {
      // Rarely anything is left. Only then are the connections loaded for it:
      // done sooner than the app does, that moves its start around. Loaded
      // already, they know the owners that a change has retired, too.
      final saved = HermesConnectionStore.savedDraftOwners();
      bool gone(String owner) => ref.read(hermesConfigProvider.exists)
          ? ref.read(hermesConfigProvider.notifier).draftOwnerGone(owner)
          : saved != null && !saved.contains(owner);
      final held = await storage.composerDraftsDao.hermesOwners();
      if (!ref.mounted || !held.any(gone)) return;
      final config = ref.read(hermesConfigProvider.notifier);
      await config.inTurn(
        () => clearGoneHermesDrafts(ref, config.draftOwnerGone),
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
      unawaited(look(storage));
  ref
    ..listen<AppDatabase?>(appDatabaseProvider, opened, fireImmediately: true)
    ..listen<AppDatabase?>(
      directLocalDatabaseProvider,
      opened,
      fireImmediately: true,
    );
});
