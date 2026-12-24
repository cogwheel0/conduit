import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/utils/debug_logger.dart';

/// Builds [db]'s search index. It never throws: a build that fails leaves the
/// flag unset, and a later cycle tries again.
Future<void> buildSearchIndex(AppDatabase db) async {
  try {
    await db.buildFtsIfNeeded();
  } catch (error, stackTrace) {
    // A server switch / logout can dispose this db while the
    // fire-and-forget build is in flight. That race is expected and
    // harmless (the flag stays unset -> the next active db rebuilds);
    // log it at debug, not error, so it isn't mistaken for a real
    // FTS failure.
    if (isClosedDatabaseError(error)) {
      DebugLogger.log('fts-build-skipped-db-closed', scope: 'sync/fts');
    } else {
      DebugLogger.error(
        'fts-build-failed',
        scope: 'sync/fts',
        error: error,
        stackTrace: stackTrace,
      );
    }
  }
}

/// Whether [error] says that the database was closed under its caller.
bool isClosedDatabaseError(Object error) {
  if (error is! StateError) return false;
  final message = error.message;
  return message.startsWith(
        'This database or transaction runner has already been closed',
      ) ||
      message == 'This database has already been closed' ||
      message.startsWith("Can't re-open a database after closing it.");
}
