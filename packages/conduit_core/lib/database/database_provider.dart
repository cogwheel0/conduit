import 'dart:async';
import 'dart:io';

import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';

import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';

import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/utils/debug_logger.dart';

import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/database_manager.dart';
import 'package:conduit_core/features/hermes/services/hermes_copied_history_store.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/features/notes/services/note_audio_upload_service.dart'
    show noteAudioUploadStoreProvider;

part 'database_provider.g.dart';

/// Stable logical id and filename for chats created against direct providers
/// without an Open WebUI backend. This is a separate AppDatabase instance, so
/// switching the active Open WebUI server never closes it.
const String kDirectLocalDatabaseId = 'direct-local';
const String kDirectLocalDatabaseFileName = 'direct_local_v1';

/// Access phases for the server-scoped OpenWebUI database.
///
/// During bootstrap only the optimized auth cache may inspect the database so
/// a saved session can restore offline. Chat/sync providers remain closed until
/// that session is certified. A terminal unauthenticated transition moves to
/// [purging], where neither path may reopen the file while it is being deleted.
enum OpenWebUiDatabaseAccessPhase { bootstrap, purging, closed, open }

extension OpenWebUiDatabaseAccessPhaseX on OpenWebUiDatabaseAccessPhase {
  bool get allowsAppDatabase => this == OpenWebUiDatabaseAccessPhase.open;

  bool get allowsStorageDatabase =>
      this == OpenWebUiDatabaseAccessPhase.bootstrap || allowsAppDatabase;
}

final openWebUiDatabaseAccessProvider =
    NotifierProvider<
      OpenWebUiDatabaseAccessNotifier,
      OpenWebUiDatabaseAccessPhase
    >(OpenWebUiDatabaseAccessNotifier.new);

final openWebUiCertifiedDatabaseServerProvider =
    NotifierProvider<OpenWebUiCertifiedDatabaseServerNotifier, String?>(
      OpenWebUiCertifiedDatabaseServerNotifier.new,
    );

class OpenWebUiCertifiedDatabaseServerNotifier extends Notifier<String?> {
  @override
  String? build() => null;

  void set(String serverId) => state = serverId;

  void clear() => state = null;
}

class OpenWebUiDatabaseAccessNotifier
    extends Notifier<OpenWebUiDatabaseAccessPhase> {
  @override
  OpenWebUiDatabaseAccessPhase build() =>
      OpenWebUiDatabaseAccessPhase.bootstrap;

  void beginPurge() => state = OpenWebUiDatabaseAccessPhase.purging;

  /// Back to the state a cold start is in: only the auth cache may read, so
  /// the next account's saved session can restore while chat and sync stay
  /// closed until it is certified.
  void reenterBootstrap() => state = OpenWebUiDatabaseAccessPhase.bootstrap;

  void close() => state = OpenWebUiDatabaseAccessPhase.closed;

  void open() => state = OpenWebUiDatabaseAccessPhase.open;
}

final _directLocalDatabaseFile = RegExp(
  '^($kDirectLocalDatabaseFileName)\\.sqlite(-journal|-wal|-shm)?\$',
);

/// Independent lifecycle owner for the permanent local-direct database.
final directLocalDatabaseManagerProvider = Provider<DatabaseManager>((ref) {
  final manager = DatabaseManager(
    opener: () => ref.read(databaseOpenerProvider),
    databaseFileName: (_) => kDirectLocalDatabaseFileName,
    databaseFilePattern: _directLocalDatabaseFile,
    pendingWipeKey: PreferenceKeys.pendingDeviceDatabaseWipe,
  )..resumePendingWipe();
  // On dispose nobody can wait for the close: a failed one is logged, not
  // left to escape.
  ref.onDispose(
    () => unawaited(
      manager.closeActive().catchError((Object error, StackTrace stackTrace) {
        DebugLogger.error(
          'close-active-failed',
          scope: 'database/direct-local',
          error: error,
          stackTrace: stackTrace,
        );
      }),
    ),
  );
  return manager;
});

typedef DirectLocalDatabasePurge = Future<void> Function();

/// Destructive boundary used only by the explicit full-data sign-out flow.
final directLocalDatabasePurgeProvider = Provider<DirectLocalDatabasePurge>((
  ref,
) {
  final manager = ref.watch(directLocalDatabaseManagerProvider);
  return () async {
    await manager.deleteFor(kDirectLocalDatabaseId);
    await manager.finishPendingWipe();
  };
});

/// Deletes the device's own chats that a full sign-out left as the app ended.
/// A host waits for it as it starts, before anything reads them: they open
/// at once or not at all ([directLocalDatabaseProvider]).
Future<void> finishDeviceDatabaseWipe(ProviderContainer container) async {
  if (!PreferencesStore.containsKey(PreferenceKeys.pendingDeviceDatabaseWipe)) {
    return;
  }
  try {
    await container.read(directLocalDatabaseManagerProvider).finishPendingWipe();
  } catch (error, stackTrace) {
    // They stay closed, and the next start tries again.
    DebugLogger.error(
      'pending-wipe-failed',
      scope: 'database/direct-local',
      error: error,
      stackTrace: stackTrace,
    );
  }
}

/// The first act of a full sign-out's clear. It holds every database closed
/// until its file is gone, also over an end of the app, and puts the recordings
/// that wait for a note out of reach: here and never later, when a new sign-in
/// may have made its own.
final beginDeviceWipeProvider = Provider<Future<void> Function()>((ref) {
  return () async {
    for (final manager in [
      ref.read(databaseManagerProvider),
      ref.read(libreChatDatabaseManagerProvider),
      ref.read(directLocalDatabaseManagerProvider),
    ]) {
      try {
        await manager.recordPendingWipe(null);
      } catch (error, stackTrace) {
        // Held for this run all the same.
        DebugLogger.error(
          'pending-wipe-record-failed',
          scope: 'db/manager',
          error: error,
          stackTrace: stackTrace,
        );
      }
    }
    final recordings = ref.read(noteAudioUploadStoreProvider);
    for (var attempt = 1; recordings != null && attempt <= 3; attempt++) {
      try {
        await recordings.removeAll();
        break;
      } catch (error, stackTrace) {
        DebugLogger.error(
          'sign-out-note-recordings-not-removed',
          scope: 'notes/audio',
          error: error,
          stackTrace: stackTrace,
          data: {'attempt': attempt},
        );
      }
    }
  };
});

/// Always-available storage for chats that must not depend on Open WebUI.
final directLocalDatabaseProvider = Provider<AppDatabase>((ref) {
  // Flutter unit/widget tests do not register path_provider. Keep the provider
  // override-friendly while giving existing provider tests an isolated store
  // without requiring every ProviderContainer to repeat the same override.
  if (Platform.environment['FLUTTER_TEST'] == 'true') {
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    final database = AppDatabase(NativeDatabase.memory());
    ref.onDispose(() => unawaited(database.close()));
    return database;
  }
  final manager = ref.watch(directLocalDatabaseManagerProvider);
  return manager.openForServerId(kDirectLocalDatabaseId);
});

/// Asks whether chats are kept on this device alone: those with Direct
/// connections and Apple's models, and the earlier messages of copied Hermes
/// chats ([HermesCopiedHistoryStore]).
final deviceChatsExistProvider = Provider<Future<bool> Function()>((ref) {
  return () async {
    final database = ref.read(directLocalDatabaseProvider);
    return (await database.chatsDao.getChatPage(
          limit: 1,
          offset: 0,
        )).isNotEmpty ||
        (await database.appCacheDao.keysWithPrefix(
          HermesCopiedHistoryStore.keyPrefix,
        )).isNotEmpty;
  };
});

/// Owns per-server database lifecycle; never recreated (keepAlive).
@Riverpod(keepAlive: true)
DatabaseManager databaseManager(Ref ref) {
  final manager = DatabaseManager(
    opener: () => ref.read(databaseOpenerProvider),
  );
  // Every account database opens through this manager, so starting here
  // finishes an earlier sign-out's deletion before any of them can open.
  if (PreferencesStore.containsKey(PreferenceKeys.pendingAccountDatabaseWipe)) {
    manager.resumePendingWipe();
    unawaited(_finishPendingAccountDatabaseWipe(manager));
  }
  return manager;
}

Future<void> _finishPendingAccountDatabaseWipe(DatabaseManager manager) async {
  try {
    await manager.finishPendingWipe();
    DebugLogger.info('pending-wipe-finished', scope: 'db/manager');
  } catch (error, stackTrace) {
    // The flag stays, so the next start tries again.
    DebugLogger.error(
      'pending-wipe-failed',
      scope: 'db/manager',
      error: error,
      stackTrace: stackTrace,
    );
  }
}

typedef OpenWebUiDatabasePurge = Future<void> Function(String serverId);

/// Testable deletion boundary used by account-session isolation: an account's
/// database and the recordings that wait for its notes, each whatever becomes of
/// the other.
final openWebUiDatabasePurgeProvider = Provider<OpenWebUiDatabasePurge>((ref) {
  final manager = ref.watch(databaseManagerProvider);
  final recordings = ref.watch(noteAudioUploadStoreProvider);
  return (serverId) async {
    try {
      await recordings?.removeAll(serverId: serverId);
    } finally {
      await manager.deleteFor(serverId);
    }
  };
});

typedef OpenWebUiDatabaseSweep = Future<void> Function();

/// Testable boundary deleting every Open WebUI account's database, used by
/// the full-data sign-out: those its clear began to hold
/// ([beginDeviceWipeProvider]), and none made after they were gone.
final openWebUiDatabaseSweepProvider = Provider<OpenWebUiDatabaseSweep>((ref) {
  final manager = ref.watch(databaseManagerProvider);
  return manager.finishPendingWipe;
});

/// The active server's database, or null when no active server / reviewer
/// mode (mirrors `apiServiceProvider`'s gate).
///
/// Rebuilds on active-server change; the manager swaps the open database and
/// every downstream Drift stream re-derives automatically. This provider does
/// NOT close the database in onDispose — the manager owns lifecycle.
@Riverpod(keepAlive: true)
AppDatabase? appDatabase(Ref ref) {
  if (!ref.watch(openWebUiDatabaseAccessProvider).allowsAppDatabase) {
    return null;
  }
  final reviewerMode = ref.watch(reviewerModeProvider);
  if (reviewerMode) {
    return null;
  }
  final activeServer = ref.watch(activeServerProvider);
  final certifiedServerId = ref.watch(openWebUiCertifiedDatabaseServerProvider);
  final manager = ref.watch(databaseManagerProvider);
  return activeServer.maybeWhen(
    data: (server) {
      if (server == null || server.id != certifiedServerId) return null;
      return switch (manager.openForIfReady(server)) {
        DatabaseOpenReady(:final database) => database,
        DatabaseOpenDeferred(:final retryAfter) => _retryAppDatabaseOpen(
          ref,
          retryAfter,
        ),
      };
    },
    orElse: () => null,
  );
}

AppDatabase? _retryAppDatabaseOpen(Ref ref, Future<void> retryAfter) {
  // Keep the provider synchronous for its many Drift consumers, but represent
  // an overlapping close as temporary unavailability. Once the old executor
  // has completely released its SQLite file, rebuild against whichever server
  // is current at that point. Both success and failure are retryable here: the
  // manager owns close-failure recovery and the primary deletion caller owns
  // reporting deletion failures.
  unawaited(
    retryAfter.then<void>(
      (_) {
        if (ref.mounted) ref.invalidateSelf();
      },
      onError: (Object _, StackTrace _) {
        if (ref.mounted) ref.invalidateSelf();
      },
    ),
  );
  return null;
}

/// Provenance-aware resolver over the account database of whichever account
/// owns the Chats tab (Open WebUI's or LibreChat's, if any) and the
/// independent direct-local database.
///
/// While a LibreChat account owns the tab, Open WebUI is parked and its
/// database is never consulted, even if one is still open in the moment a
/// switch completes.
final chatDatabaseRepositoryProvider = Provider<ChatDatabaseRepository>((ref) {
  final libreChatPrimary =
      ref.watch(primaryAccountKindProvider) == PrimaryAccountKind.libreChat;
  return ChatDatabaseRepository(
    openWebUiDatabase: libreChatPrimary ? null : ref.watch(appDatabaseProvider),
    directLocalDatabase: ref.watch(directLocalDatabaseProvider),
    libreChatDatabase: libreChatPrimary
        ? ref.watch(libreChatDatabaseProvider)
        : null,
  );
});
