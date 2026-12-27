import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/persistence/persistence_providers.dart';
import 'package:conduit_core/sync/hive_cache_migrator.dart';
import 'package:riverpod/riverpod.dart';

/// Asks for the names of the files that a stored upload of any account on this
/// device needs, for `sweepStagedFiles`. Those of a very old version wait in its
/// own store until the sync moves them: read first, as they are stored in the
/// database before they go from there.
final storedFileNamesProvider = Provider<Future<Set<String>> Function()>((ref) {
  return () async => {
    ...HiveCacheMigrator.waitingUploadNames(
      await ref.read(hiveBoxesOpenerProvider)(),
    ),
    ...await ref.read(databaseManagerProvider).queuedUploadNames(),
  };
});
