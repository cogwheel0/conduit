import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart'
    show libreChatDatabaseManagerProvider;
import 'package:conduit_core/persistence/persistence_providers.dart';
import 'package:conduit_core/sync/hive_cache_migrator.dart';
import 'package:riverpod/riverpod.dart';

/// Asks for the names of the files that a stored upload or draft of any account
/// on this device needs, for `sweepStagedFiles`. The uploads of a very old
/// version wait in its own store until the sync moves them: read first, as they
/// are stored in the database before they go from there.
final storedFileNamesProvider = Provider<Future<Set<String>> Function()>((ref) {
  return () async {
    final waiting = HiveCacheMigrator.waitingUploadNames(
      await ref.read(hiveBoxesOpenerProvider)(),
    );
    // It is opened without a wait wherever it is needed, so not read beside.
    ref.read(directLocalDatabaseProvider);
    return {
      ...waiting,
      for (final manager in [
        databaseManagerProvider,
        libreChatDatabaseManagerProvider,
        directLocalDatabaseManagerProvider,
      ])
        ...await ref.read(manager).storedFileNames(),
    };
  };
});
