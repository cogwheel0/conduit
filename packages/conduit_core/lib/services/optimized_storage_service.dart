import 'dart:async';
import 'dart:convert';

import 'package:collection/collection.dart' show ListEquality, MapEquality;
import 'package:hive_ce/hive.dart';
import 'package:synchronized/synchronized.dart';
import 'package:conduit_core/conduit_core.dart';

import 'package:conduit_core/auth/auth_types.dart';
import 'package:conduit_core/auth/openwebui_account_owner_marker.dart';
import 'package:conduit_core/models/backend_config.dart';
import 'package:conduit_core/models/browser_sign_in_config.dart';
import 'package:conduit_core/models/browser_sign_in_session.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/openwebui_registry.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/models/tool.dart';
import 'package:conduit_core/models/socket_transport_availability.dart';

import 'package:conduit_core/database/app_database.dart';

import '../persistence/hive_boxes.dart';
import '../persistence/persistence_keys.dart';
import '../persistence/preferences_store.dart';

import 'package:conduit_core/utils/debug_logger.dart';

import '../utils/json_normalization.dart';
import 'cache_manager.dart';
import 'secure_credential_storage.dart';

import 'package:conduit_core/services/worker_manager.dart';

typedef OptimizedStorageDatabaseResolver =
    FutureOr<OptimizedStorageDatabaseHandle?> Function();

typedef ServerConfigCandidateSnapshot = ({
  List<ServerConfig> configs,
  String? activeServerId,
  int transactionId,
});

/// Opaque pre-network ownership claim for an already-saved server.
///
/// The storage revision detects even A→B→A changes that leave equal values by
/// commit time. [requireActive] distinguishes foreground authentication (the
/// validated API client must remain the selected server) from a saved-login
/// flow that intentionally activates its credential owner at commit time.
typedef ServerSessionOwnershipSnapshot = ({
  int revision,
  ServerConfig serverConfig,
  bool requireActive,
});

/// The registry as a transaction found it, whether reads of it were fenced
/// then, and the route each server was reached through. A rollback puts back
/// exactly this: rebuilding it from the projected configs would lose what
/// they do not carry, such as an account's proven user and the ids of its
/// server and routes.
/// Session headers a proxy sign-in captured for an account on one route.
typedef _RouteSession = ({
  String accountId,
  String routeId,
  Map<String, String> headers,
});

typedef _RegistrySnapshot = ({
  OpenWebUiRegistry registry,
  bool readsSuppressed,
  Map<String, String> selection,
});

typedef _StagedServerConfigCandidate = ({
  int transactionId,
  ServerConfig candidate,
  List<ServerConfig> baselineConfigs,
  String? baselineActiveServerId,
  // The serverConfigRevision a caller asked to hold, as staged; null when
  // none was asked.
  int? heldRevision,
});

final class _StagedAuthAttemptSuperseded implements Exception {
  const _StagedAuthAttemptSuperseded();
}

/// A saved sign-in, live for another account, that could not be filed
/// under that account.
final class _ForeignSignInNotFiled implements Exception {
  const _ForeignSignInNotFiled(this.error);

  final Object error;

  @override
  String toString() => 'Saved sign-in not filed under its account: $error';
}

/// What the vault slots a commit wrote or deleted held before it did, by
/// account id; null for a slot that was empty. A rollback puts back exactly
/// this, so an account that merely shared the commit's vault keeps its
/// session. Browser sign-in sessions are per account too, and roll back with
/// the vault.
final class _VaultUndo {
  final Map<String, String?> tokens = <String, String?>{};
  final Map<String, String?> credentials = <String, String?>{};
  final Map<String, String?> browserSessions = <String, String?>{};
}

/// What a session commit does with the browser sign-in session of the
/// account it commits: the identity provider's refresh token, kept while the
/// account's saved sign-in is a browser sign-in.
///
/// [OptimizedStorageService.commitExistingServerSession] defaults to [keep]
/// for a commit that keeps the saved sign-in as it was, and to [delete] for
/// any other.
sealed class BrowserSessionCommit {
  const BrowserSessionCommit();

  /// Ends it: the saved sign-in the commit leaves is not a browser sign-in.
  static const BrowserSessionCommit delete = BrowserSessionDelete();

  /// Leaves it as it is: the commit renews a browser sign-in, whose rotated
  /// refresh token was saved before it, or keeps the saved sign-in as it was.
  static const BrowserSessionCommit keep = BrowserSessionKeep();

  /// Replaces it with [session], from the browser sign-in being committed.
  const factory BrowserSessionCommit.replace(BrowserSignInSession session) =
      BrowserSessionReplace;
}

final class BrowserSessionDelete extends BrowserSessionCommit {
  const BrowserSessionDelete();
}

final class BrowserSessionKeep extends BrowserSessionCommit {
  const BrowserSessionKeep();
}

final class BrowserSessionReplace extends BrowserSessionCommit {
  const BrowserSessionReplace(this.session);

  final BrowserSignInSession session;
}

/// A browser sign-in session as stored for [accountId].
typedef StoredBrowserSignInSession = ({
  String accountId,
  BrowserSignInSession session,
});

/// What [OptimizedStorageService.signOutSession] did: whether the session
/// it cleared was the one in use (the live slots), its token (for the server
/// to end), and the first step that failed, if any did.
typedef SignOutSessionResult = ({bool inUse, String? token, Object? error});

/// Signals that a staged session could not be returned to a known durable
/// server/token pair after its forward commit had started.
///
/// Callers must treat durable ownership as indeterminate and clear in-memory
/// credentials rather than republishing either the previous or candidate
/// token. The underlying errors are retained for diagnostics but deliberately
/// omitted from [toString] so platform storage details are not exposed to UI.
final class ServerConfigSessionRollbackException implements Exception {
  const ServerConfigSessionRollbackException({
    required this.commitError,
    required this.rollbackError,
  });

  final Object commitError;
  final Object rollbackError;

  @override
  String toString() => 'Server config session rollback did not complete';
}

/// One operation-scoped database reference for structured cache access.
///
/// Production supplies a manager lifetime lease so a server switch cannot
/// close the executor between resolution and the asynchronous Drift query.
/// Tests and unmanaged callers may continue to use the legacy `database`
/// constructor argument, which creates a handle without a release callback.
final class OptimizedStorageDatabaseHandle {
  OptimizedStorageDatabaseHandle({required this.database, this.onRelease});

  final AppDatabase database;
  final Future<void> Function()? onRelease;
  bool _released = false;

  Future<void> release() {
    if (_released) return Future<void>.value();
    _released = true;
    return onRelease?.call() ?? Future<void>.value();
  }
}

/// The registry and the active account as storage holds them under a
/// write's locks ([OptimizedStorageService.editServerEndpoints]).
typedef StoredAtWrite =
    void Function(OpenWebUiRegistry registry, String? activeAccountId);

/// Thrown by a save of a server's routes that would give one of them the
/// connection of a route of [serverId], another saved server: the same URL,
/// headers, certificate policy and client identity
/// ([OpenWebUiEndpoint.sameConnection]). Two saved servers never reach Open
/// WebUI the same way, or an account added on one of them would be filed
/// under whichever matched first. Nothing is saved.
final class ServerConnectionTaken implements Exception {
  const ServerConnectionTaken(this.serverId);

  /// The saved server whose connection it is.
  final String serverId;

  @override
  String toString() => 'ServerConnectionTaken($serverId)';
}

/// Optimized storage service backed by Hive for non-sensitive data and
/// SecureKeyValueStore for credentials.
class OptimizedStorageService {
  OptimizedStorageService({
    required SecureKeyValueStore secureStorage,
    required HiveBoxes boxes,
    required WorkerManager workerManager,
    AppDatabase? Function()? database,
    OptimizedStorageDatabaseResolver? databaseAccess,
    CacheManager? cacheManager,
    Duration authTokenCacheTtl = const Duration(hours: 12),
    Duration serverIdCacheTtl = const Duration(days: 7),
    Duration serverConfigsCacheTtl = const Duration(days: 7),
    Duration credentialsFlagCacheTtl = const Duration(hours: 12),
  }) : _cachesBox = boxes.caches,
       _attachmentQueueBox = boxes.attachmentQueue,
       _metadataBox = boxes.metadata,
       assert(database == null || databaseAccess == null),
       _databaseAccess =
           databaseAccess ??
           (database == null
               ? null
               : () {
                   final resolved = database();
                   return resolved == null
                       ? null
                       : OptimizedStorageDatabaseHandle(database: resolved);
                 }),
       _secureCredentialStorage = SecureCredentialStorage(
         instance: secureStorage,
       ),
       _cacheManager = cacheManager ?? CacheManager(maxEntries: 64),
       _authTokenTtl = authTokenCacheTtl,
       _serverIdTtl = serverIdCacheTtl,
       _serverConfigsTtl = serverConfigsCacheTtl,
       _credentialsFlagTtl = credentialsFlagCacheTtl,
       _workerManager = workerManager;

  /// Resolves the active server's Drift database (PR-2: structured caches live
  /// in the per-server DB, not the Hive caches box). Null in reviewer mode / no
  /// active server / tests without a DB — callers fall back to defaults.
  final OptimizedStorageDatabaseResolver? _databaseAccess;

  Future<T?> _withDatabase<T>(
    Future<T> Function(AppDatabase database) operation, {
    String? expectedServerId,
  }) async {
    if (expectedServerId != null &&
        _rawStoredActiveServerId(bypassReadSuppression: true) !=
            expectedServerId) {
      return null;
    }
    final handle = await _databaseAccess?.call();
    if (handle == null) return null;
    try {
      return await operation(handle.database);
    } finally {
      await handle.release();
    }
  }

  Future<String?> _readCacheValue(String key) =>
      _withDatabase<String?>((database) => database.appCacheDao.getValue(key));

  Future<void> _writeCacheValue(String key, String value) async {
    await _withDatabase<void>(
      (database) => database.appCacheDao.setValue(
        key,
        value,
        updatedAt: DateTime.now().millisecondsSinceEpoch,
      ),
    );
  }

  Future<void> _deleteCacheValue(String key) async {
    await _withDatabase<void>(
      (database) => database.appCacheDao.deleteKey(key),
    );
  }

  final Box<dynamic> _cachesBox;
  final Box<dynamic> _attachmentQueueBox;
  final Box<dynamic> _metadataBox;
  final SecureCredentialStorage _secureCredentialStorage;
  final WorkerManager _workerManager;
  final CacheManager _cacheManager;

  /// Serializes read-modify-write sequences over the auth token, saved
  /// credentials, and active server id so a stale background task's
  /// compare-and-write can't interleave with (and clobber) a newer login /
  /// server selection. All WRITES to those three keys take this lock; the
  /// compound `*IfMatches` / `restore*` helpers do their read AND write under a
  /// single hold via the private `_*Unlocked` bodies (the lock is NOT
  /// reentrant, so locked methods must call the unlocked bodies internally).
  final Lock _authStateLock = Lock();
  final Lock _serverConfigsLock = Lock();

  /// Set once no read can migrate the one-server config list any more: a
  /// registry was found or written, or there was no list to move. Until then
  /// a config read may run the migration, which rewrites the saved sign-in,
  /// so it holds [_authStateLock] as well.
  bool _registryMigrationSettled = false;
  int _serverOwnershipRevision = 0;

  /// Moves when a sign-out has revoked captured proxy cookies; see
  /// [sessionRevocationRevision]. Not [_serverOwnershipRevision], which an
  /// address being saved or chosen moves too.
  int _sessionRevocationRevision = 0;
  int _nextServerConfigCandidateTransactionId = 0;
  _StagedServerConfigCandidate? _stagedServerConfigCandidate;

  final StreamController<List<StoredBrowserSignInSession>>
  _droppedBrowserSessionsController =
      StreamController<List<StoredBrowserSignInSession>>.broadcast();

  /// The browser sign-in sessions storage drops on its own: a commit that
  /// replaces or ends an account's saved sign-in, a saved sign-in deleted
  /// after it stopped working, an account a merge takes over. Their refresh
  /// tokens are gone from the device, so the identity provider can be asked
  /// to revoke them. Each change is told once it is committed, never while
  /// it could still be rolled back.
  ///
  /// Also told: sessions of accounts whose server moved, as a save of the
  /// server configs drops them, and the live session a rollback that cannot
  /// finish ends.
  ///
  /// Not told: a sign-out, the sweep, and [setServerBrowserSignIn], which
  /// return the sessions they end to their callers instead.
  Stream<List<StoredBrowserSignInSession>> get droppedBrowserSessions =>
      _droppedBrowserSessionsController.stream;

  void _notifyBrowserSessionsDropped(
    List<StoredBrowserSignInSession> sessions,
  ) {
    if (sessions.isEmpty) return;
    _droppedBrowserSessionsController.add(List.unmodifiable(sessions));
  }

  /// The browser sign-in sessions a committed change dropped, from what
  /// [undo] recorded of them first. One whose refresh token is still saved,
  /// as [kept], was replaced in place and is not dropped.
  List<StoredBrowserSignInSession> _droppedBrowserSessions(
    _VaultUndo undo, {
    Set<String> kept = const <String>{},
  }) => [
    for (final MapEntry(key: accountId, value: prior)
        in undo.browserSessions.entries)
      if (BrowserSignInSession.tryDecode(prior) case final session?
          when !kept.contains(session.refreshToken))
        (accountId: accountId, session: session),
  ];

  /// Deletes [accountId]'s browser sign-in session, returning it when it
  /// could be read: read only to be revoked, so a failed read is no reason
  /// to keep it.
  Future<StoredBrowserSignInSession?> _takeBrowserSessionUnlocked(
    String accountId,
  ) async {
    BrowserSignInSession? session;
    try {
      session = BrowserSignInSession.tryDecode(
        await _secureCredentialStorage.getBrowserSignInSession(accountId),
      );
    } catch (_) {}
    await _secureCredentialStorage.deleteBrowserSignInSession(accountId);
    return session == null ? null : (accountId: accountId, session: session);
  }

  /// [_takeBrowserSessionUnlocked], for a change that has already deleted
  /// the saved sign-in the session renews. One it cannot read or delete
  /// renews nothing without that sign-in, so it never fails the change: the
  /// sweep ([sweepOrphanBrowserSignInSessions]) takes it later, and returns
  /// it for revocation.
  Future<StoredBrowserSignInSession?> _takeOrphanedBrowserSessionUnlocked(
    String accountId,
  ) async {
    const scope = 'storage/optimized/browser-sign-in';
    try {
      final session = BrowserSignInSession.tryDecode(
        await _retrySecureStorageRead(
          () => _secureCredentialStorage.getBrowserSignInSession(accountId),
          scope: scope,
        ),
      );
      await _retrySecureStorageWrite(
        () => _secureCredentialStorage.deleteBrowserSignInSession(accountId),
        scope: scope,
      );
      return session == null ? null : (accountId: accountId, session: session);
    } catch (error) {
      DebugLogger.warning(
        'browser-session-end-failed',
        scope: scope,
        data: {'errorType': error.runtimeType.toString()},
      );
      return null;
    }
  }

  // These fail-closed read fences are intentionally independent of
  // [CacheManager]. A failed Keychain/preferences delete must not become
  // readable again because a cache entry expired, was evicted, or a caller
  // invoked [clearCache]. Each fence is lifted only after a checked write of
  // the corresponding category succeeds.
  bool _authTokenReadSuppressed = false;
  bool _savedCredentialsReadSuppressed = false;

  bool _serverConfigsReadSuppressed = false;
  bool _activeServerIdReadSuppressed = false;

  /// The account a failed park could not put back live: its session is only
  /// in its vault, and its live slots are empty. Until the session is taken
  /// up or dropped, or the account is moved away from, a stash of the account
  /// keeps what the vault holds rather than filing the empty slots over it.
  String? _sessionLeftInVaultFor;

  // What the last full wipe meant to leave stored, until a registry write
  // lands; see [_registryForWriteUnlocked]. Not a cache entry: it must not
  // expire while the old registry may still be stored.
  OpenWebUiRegistry? _registryLeftByWipe;

  static const String _authTokenKey = 'auth_token_v3';
  static const String _activeServerIdKey = PreferenceKeys.activeServerId;
  static const String _serverConfigsCacheKey = 'server_configs_v1';
  static const String _registryCacheKey = 'openwebui_registry_v1';

  /// Which route each saved server is being reached through, by server id.
  /// A server missing here uses its first route. Kept in memory and as a
  /// preference hint, so a cold start goes straight to the route that last
  /// answered instead of waiting on probes.
  Map<String, String>? _selectedEndpoints;
  static const String _themeModeKey = PreferenceKeys.themeMode;
  static const String _themePaletteKey = PreferenceKeys.themePalette;
  static const String _localeCodeKey = PreferenceKeys.localeCode;
  static const String _localConversationsKey = HiveStoreKeys.localConversations;
  static const String _localUserKey = HiveStoreKeys.localUser;
  static const String _localUserAvatarKey = HiveStoreKeys.localUserAvatar;
  static const String _localBackendConfigKey = HiveStoreKeys.localBackendConfig;
  static const String _localTransportOptionsKey =
      HiveStoreKeys.localTransportOptions;
  static const String _localToolsKey = HiveStoreKeys.localTools;
  static const String _localDefaultModelKey = HiveStoreKeys.localDefaultModel;
  static const String _localModelsKey = HiveStoreKeys.localModels;
  static const String _localFoldersKey = HiveStoreKeys.localFolders;
  static const String _reviewerModeKey = PreferenceKeys.reviewerMode;

  /// The Drift app-cache keys (everything moved off the Hive `caches` box in
  /// PR-2 except transport options, which live in shared_preferences).
  static const List<String> _allCacheKeys = [
    _localUserKey,
    _localUserAvatarKey,
    _localBackendConfigKey,
    _localToolsKey,
    _localDefaultModelKey,
    _localModelsKey,
  ];
  // Longer TTLs to reduce secure storage churn for OpenWebUI sessions.
  final Duration _authTokenTtl;
  final Duration _serverIdTtl;
  final Duration _serverConfigsTtl;
  final Duration _credentialsFlagTtl;

  Future<T> _retrySecureStorageRead<T>(
    Future<T> Function() read, {
    required String scope,
  }) async {
    try {
      return await read();
    } catch (error) {
      // iOS Keychain access can fail briefly while protected data is becoming
      // available. Retry once, but never turn either failure into a cacheable
      // "missing" value.
      DebugLogger.warning(
        'secure-read-retrying',
        scope: scope,
        data: {'errorType': error.runtimeType.toString()},
      );
    }
    return read();
  }

  /// Runs [write], and once more when it fails, as [_retrySecureStorageRead]
  /// does for a read. A second failure throws.
  Future<void> _retrySecureStorageWrite(
    Future<void> Function() write, {
    required String scope,
  }) async {
    try {
      return await write();
    } catch (error) {
      DebugLogger.warning(
        'secure-write-retrying',
        scope: scope,
        data: {'errorType': error.runtimeType.toString()},
      );
    }
    return write();
  }

  // ---------------------------------------------------------------------------
  // Auth token APIs (secure storage + in-memory cache)
  // ---------------------------------------------------------------------------
  Future<void> saveAuthToken(String token) =>
      _authStateLock.synchronized(() => _saveAuthTokenUnlocked(token));

  /// Saves [token] only while its caller still owns the auth/session fence.
  ///
  /// The predicate is checked after acquiring [_authStateLock], which is also
  /// held by proxy session commit/rollback. A rollback-uncertainty callback can
  /// therefore poison the fence before a waiting normal login writes an
  /// old-origin token. A fence change during the platform write removes this
  /// operation's token before releasing the lock.
  Future<bool> saveAuthTokenIfCurrent(
    String token, {
    required bool Function() canCommit,
  }) {
    return _authStateLock.synchronized(() async {
      if (!canCommit()) return false;
      await _saveAuthTokenUnlocked(token);
      if (canCommit()) return true;
      await _deleteAuthTokenUnlocked();
      return false;
    });
  }

  Future<void> _saveAuthTokenUnlocked(String token) async {
    try {
      await _secureCredentialStorage.saveAuthToken(token);
      _authTokenReadSuppressed = false;
      _cacheManager.write(_authTokenKey, token, ttl: _authTokenTtl);
      DebugLogger.log(
        'Auth token saved and cached',
        scope: 'storage/optimized',
      );
    } catch (error) {
      DebugLogger.log(
        'Failed to save auth token: $error',
        scope: 'storage/optimized',
      );
      rethrow;
    }
  }

  Future<String?> getAuthToken() =>
      _authStateLock.synchronized(_getAuthTokenUnlocked);

  /// Reads the token without converting a Keychain failure into token absence.
  ///
  /// A confirmed missing token is cached immediately and does not trigger a
  /// retry. Transient platform failures are retried once, then propagated so
  /// bootstrap cannot publish a false signed-out state.
  Future<String?> getAuthTokenStrict() {
    return _authStateLock.synchronized(
      () => _retrySecureStorageRead(
        _getAuthTokenStrictUnlocked,
        scope: 'storage/optimized/auth-token',
      ),
    );
  }

  Future<String?> _getAuthTokenUnlocked() async {
    if (_authTokenReadSuppressed) return null;
    final (hit: hasCachedToken, value: cachedToken) = _cacheManager
        .lookup<String>(_authTokenKey);
    if (hasCachedToken) {
      DebugLogger.log('Using cached auth token', scope: 'storage/optimized');
      return cachedToken;
    }

    try {
      final token = await _retrySecureStorageRead(
        _secureCredentialStorage.getAuthTokenStrict,
        scope: 'storage/optimized/auth-token',
      );
      // A successful null read is authoritative and worth negative-caching on
      // the iOS hot path. Exceptions never reach this write.
      _cacheManager.write(_authTokenKey, token, ttl: _authTokenTtl);
      return token;
    } catch (error) {
      DebugLogger.log(
        'Failed to retrieve auth token: $error',
        scope: 'storage/optimized',
      );
      return null;
    }
  }

  Future<String?> _getAuthTokenStrictUnlocked({
    bool bypassReadSuppression = false,
  }) async {
    if (_authTokenReadSuppressed && !bypassReadSuppression) return null;
    if (!bypassReadSuppression) {
      final (hit: hasCachedToken, value: cachedToken) = _cacheManager
          .lookup<String>(_authTokenKey);
      if (hasCachedToken) return cachedToken;
    }

    final token = await _secureCredentialStorage.getAuthTokenStrict();
    if (!bypassReadSuppression) {
      _cacheManager.write(_authTokenKey, token, ttl: _authTokenTtl);
    }
    return token;
  }

  Future<void> deleteAuthToken() =>
      _authStateLock.synchronized(_deleteAuthTokenUnlocked);

  // ---------------------------------------------------------------------
  // Per-server token vault
  // ---------------------------------------------------------------------

  /// Whether Open WebUI is parked: no account active and none to fall back
  /// to, while every account and its session is kept (see
  /// [parkActiveServer]).
  bool get isOpenWebUiParked =>
      PreferencesStore.getBool(PreferenceKeys.openWebUiParked) == true;

  /// Parks Open WebUI so another account backend can own the Chats tab:
  /// [fromServerId]'s live session (the active account's) goes into its
  /// vault, and no account is left active -- not even the only one saved,
  /// which storage otherwise treats as active by fallback. Nothing is
  /// forgotten: a later [switchActiveServer] to any account takes up its
  /// vaulted session as usual, and clears the park.
  ///
  /// [fromServerId] is the active account the caller read, as for
  /// [switchActiveServer]; it may be null when none is active.
  Future<void> parkActiveServer({required String? fromServerId}) {
    return _authStateLock.synchronized(() async {
      final activeId = await _serverConfigsLock.synchronized(
        _effectiveActiveServerIdUnlocked,
      );
      if (activeId != fromServerId) {
        throw StateError('The active account changed before parking.');
      }
      final previousRawActiveId = _rawStoredActiveServerId(
        bypassReadSuppression: true,
      );
      final previousStage = _stagedServerConfigCandidate;
      if (activeId != null) {
        // Copy before clearing, as a switch does: the worst a crash can do is
        // leave the session in two places.
        await _stashLiveSessionUnlocked(activeId);
      }
      try {
        if (activeId != null) {
          await _deleteSavedCredentialsUnlocked();
          // Cleared here, not left to the id clear below: once parked, an
          // account active only by fallback reads as inactive both before
          // and after that clear, which would keep its token live.
          await _deleteAuthTokenUnlocked();
        }
        // Parked before the id clears, so the clear is judged with no
        // fallback account; a crash in between leaves the stored id, which
        // still wins over the park.
        await PreferencesStore.putChecked(PreferenceKeys.openWebUiParked, true);
        await _setActiveServerIdUnlocked(null);
        // Parked: its vault holds its session, whatever the live slots did.
        if (_sessionLeftInVaultFor == activeId) _sessionLeftInVaultFor = null;
      } catch (_) {
        // Put the session back live and the account active. Left only in the
        // vault, a retry would stash the empty live slots over it. What
        // stopped the park is the error reported; a step here that fails is
        // logged, and the others still run.
        if (activeId != null) {
          await _rollBackParkUnlocked(
            activeId,
            previousRawActiveId: previousRawActiveId,
            previousStage: previousStage,
          );
        }
        rethrow;
      }
    });
  }

  /// Undoes a park of [activeId] that failed part-way.
  Future<void> _rollBackParkUnlocked(
    String activeId, {
    required String? previousRawActiveId,
    required _StagedServerConfigCandidate? previousStage,
  }) async {
    Future<void> attempt(String event, Future<void> Function() step) async {
      try {
        await step();
      } catch (error, stackTrace) {
        DebugLogger.error(
          event,
          scope: 'storage/optimized',
          error: error,
          stackTrace: stackTrace,
        );
      }
    }

    // The id clear may have landed before the configs failed to save. Left
    // cleared, another account flagged active could take over with this
    // one's session, and settings kept for this account would stop being
    // found. Naming it again ends the park as well.
    await attempt('park-rollback-id-failed', () async {
      if (_rawStoredActiveServerId(bypassReadSuppression: true) ==
          previousRawActiveId) {
        return;
      }
      await _writeActiveServerIdWithoutConfigSync(previousRawActiveId);
      _stagedServerConfigCandidate = previousStage;
    });
    try {
      await PreferencesStore.putChecked(PreferenceKeys.openWebUiParked, null);
    } catch (_) {
      // The flag write is what failed; the stored id still wins.
    }
    try {
      // When neither the id nor the park could be put back, the account no
      // longer reads as active, and the next selection of it would end a
      // session put back live: it finds no active account to keep it for.
      // Left in its vault, that selection takes it up instead.
      final readsActive = await _serverConfigsLock.synchronized(
        _effectiveActiveServerIdUnlocked,
      );
      if (readsActive != activeId) {
        _sessionLeftInVaultFor = activeId;
        return;
      }
      await _adoptVaultedSessionUnlocked(activeId);
    } catch (error, stackTrace) {
      // The session is still in the vault, with the live slots empty. The
      // next stash of this account keeps it there rather than filing the
      // empty slots over it.
      _sessionLeftInVaultFor = activeId;
      DebugLogger.error(
        'park-rollback-adopt-failed',
        scope: 'storage/optimized',
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  /// Moves the session for [fromServerId] aside and takes up [toServerId]'s.
  ///
  /// One acquisition of [_authStateLock] for the whole exchange, not three.
  /// The steps are individually harmless and collectively not: a login that
  /// interleaved between the stash and the adopt would write a token for the
  /// old server that the adopt then overwrites, and the user would end up on
  /// the new server holding the old server's bearer.
  ///
  /// Returns whether [toServerId] has a session afterwards: a token, or a
  /// saved sign-in the caller can use silently. False means the caller must
  /// present a sign-in form, which is an honest outcome rather than a failure.
  Future<bool> switchActiveServer({
    String? fromServerId,
    required String toServerId,
  }) {
    return _authStateLock.synchronized(() async {
      // The caller read the active account before taking the lock. If another
      // account operation moved it since, the live session belongs to that
      // account, and filing it under [fromServerId] would hand one account's
      // bearer to another. A failed read refuses the switch too.
      //
      // The account the live session belongs to is the one storage treats as
      // active, which may be flagged active or the only one saved rather than
      // named by the active id. Checked against the stricter id, a caller
      // could pass none, skip the stash and lose that account's session.
      final (activeId, isSaved, configs) = await _serverConfigsLock
          .synchronized(() async {
            final configs = await _getServerConfigsStrictRetryingUnlocked();
            return (
              _effectiveActiveServerId(
                configs: configs,
                rawActiveServerId: _readActiveServerIdState().rawServerId,
              ),
              configs.any((config) => config.id == toServerId),
              configs,
            );
          });
      final callerIsCurrent =
          activeId == fromServerId ||
          // A first connection: the one saved server already counts as active
          // by storage's own fallback, which is the no-op case below.
          (fromServerId == null && activeId == toServerId);
      if (!callerIsCurrent) {
        throw StateError('The active account changed before the switch.');
      }
      // A switch queued behind a sign-out can name the account it removed.
      // Making that active would leave an active id that names nothing.
      if (!isSaved) {
        throw StateError('The account to switch to is not saved.');
      }
      final from = activeId;

      // Switching to the server already active must not disturb anything.
      // Without this the vault lookup below finds nothing -- correctly, since
      // this server's session is in the live slot, not the vault -- and the
      // "no session" branch deletes the very token that was live. Signing the
      // user out for re-selecting the server they are on is a quiet enough
      // failure that only a test asking for it would find it.
      if (from == toServerId) {
        // It may be active only by storage's fallback; name it, so the
        // stricter active id agrees. Its session is already the live one.
        if (_rawStoredActiveServerId() != toServerId) {
          await _setActiveServerIdUnlocked(toServerId);
        }
        final live = await _retrySecureStorageRead(
          () => _getAuthTokenStrictUnlocked(bypassReadSuppression: true),
          scope: 'storage/optimized/token-switch-noop',
        );
        if (live != null && live.isNotEmpty) return true;
        final credentials = _savedCredentialsReadSuppressed
            ? null
            : await _retrySecureStorageRead(
                _secureCredentialStorage.getSavedCredentialsPayloadStrict,
                scope: 'storage/optimized/credentials-switch-noop',
              );
        if (credentials != null && credentials.isNotEmpty) {
          if ((_savedCredentialsServerId(credentials) ?? toServerId) ==
              toServerId) {
            return true;
          }
          // A saved sign-in from before accounts existed can name another
          // account. It is not this one's session; filed under its own, it
          // is not lost when this one's is taken up below.
          await _fileForeignSavedCredentialsUnlocked(toServerId, configs);
        }
        // Nothing live, but the account may have been left active with its
        // session still in the vault, by a switch that failed part-way. Take
        // it up rather than leave it for the next switch away to drop.
        return _adoptVaultedSessionUnlocked(toServerId);
      }

      // Read what the next account has filed away before anything changes.
      // A vault that cannot be read then refuses the switch with both
      // accounts as they were, rather than leaving the next one active and
      // signed out with its session still filed away, for the next switch
      // away from it to drop.
      var vaulted = await _readVaultedSessionUnlocked(toServerId);
      if (from != null) {
        // Copy before clearing, so the worst case is a session in two places
        // rather than one lost to a crash mid-switch. The adopt below removes
        // the vault copy, reconciling it.
        final filed = await _stashLiveSessionUnlocked(from);
        // A saved sign-in from before accounts existed can name the next
        // account; the stash has just filed it there.
        if (filed != null && filed.owner == toServerId) {
          vaulted = (token: vaulted.token, credentials: filed.credentials);
        }
        // The live sign-in belongs to the account being left. Drop it before
        // the active id moves, so a crash here cannot leave it live under
        // the new account.
        await _deleteSavedCredentialsUnlocked();
      }

      await _setActiveServerIdUnlocked(toServerId);
      // Moved away: [from]'s vault holds its session now, as a stash keeps it.
      if (from != null && _sessionLeftInVaultFor == from) {
        _sessionLeftInVaultFor = null;
      }
      return _adoptVaultedSessionUnlocked(toServerId, vaulted: vaulted);
    });
  }

  /// Copies the live token and saved sign-in into the vault of the account
  /// they belong to, replacing whatever that vault held.
  ///
  /// A copy: the live slots are left for the caller to clear. Absent or
  /// fenced values are not copied (an entry would read as "signed in"), and
  /// any older vault copy is dropped instead, so the vault never holds a
  /// session the live slots had already given up. Returns the saved sign-in
  /// it filed, with the account it was filed under.
  Future<({String owner, String credentials})?> _stashLiveSessionUnlocked(
    String accountId,
  ) async {
    // Empty live slots after a park that could not be undone are not a
    // session given up: the vault holds the account's session, and keeps it.
    final keepVaulted = _sessionLeftInVaultFor == accountId;
    final token = _authTokenReadSuppressed
        ? null
        : await _retrySecureStorageRead(
            () => _getAuthTokenStrictUnlocked(bypassReadSuppression: true),
            scope: 'storage/optimized/token-stash',
          );
    if (token != null && token.isNotEmpty) {
      await _secureCredentialStorage.saveServerToken(accountId, token);
    } else if (!keepVaulted) {
      await _secureCredentialStorage.deleteServerToken(accountId);
    }

    final credentials = _savedCredentialsReadSuppressed
        ? null
        : await _retrySecureStorageRead(
            _secureCredentialStorage.getSavedCredentialsPayloadStrict,
            scope: 'storage/optimized/credentials-stash',
          );
    // A saved sign-in names its own account. Before accounts existed one
    // could outlive a server change; file it under that account, not this one.
    final credentialsOwner =
        _savedCredentialsServerId(credentials) ?? accountId;
    if (credentials != null && credentials.isNotEmpty) {
      await _secureCredentialStorage.saveServerCredentialsPayload(
        credentialsOwner,
        credentials,
      );
    }
    if (!keepVaulted &&
        (credentialsOwner != accountId ||
            credentials == null ||
            credentials.isEmpty)) {
      await _secureCredentialStorage.deleteServerCredentials(accountId);
    }
    // The mark stays until the account is moved away from: a switch or park
    // that fails after this stash leaves the account active with its live
    // slots still empty, and a retry must keep its vault again.
    return credentials == null || credentials.isEmpty
        ? null
        : (owner: credentialsOwner, credentials: credentials);
  }

  /// [accountId]'s vaulted token and saved sign-in.
  Future<({String? token, String? credentials})> _readVaultedSessionUnlocked(
    String accountId,
  ) async => (
    token: await _retrySecureStorageRead(
      () => _secureCredentialStorage.getServerToken(accountId),
      scope: 'storage/optimized/token-adopt',
    ),
    credentials: await _retrySecureStorageRead(
      () => _secureCredentialStorage.getServerCredentialsPayload(accountId),
      scope: 'storage/optimized/credentials-adopt',
    ),
  );

  /// Moves [accountId]'s vaulted token and saved sign-in into the live slots,
  /// emptying them when it has none. Returns whether either was there.
  /// [vaulted] is what the vault held, when the caller read it already.
  Future<bool> _adoptVaultedSessionUnlocked(
    String accountId, {
    ({String? token, String? credentials})? vaulted,
  }) async {
    final (:token, :credentials) =
        vaulted ?? await _readVaultedSessionUnlocked(accountId);
    final hasToken = token != null && token.isNotEmpty;
    final hasCredentials = credentials != null && credentials.isNotEmpty;

    // The saved sign-in first. With the token taken up and the sign-in not,
    // the account would be signed in with its sign-in fenced, and the next
    // switch away would drop the copy still in its vault. Without the token,
    // choosing the account again takes up both.
    if (hasCredentials) {
      await _secureCredentialStorage.restoreSavedCredentialsPayload(
        credentials,
      );
      _savedCredentialsReadSuppressed = false;
      _cacheManager.write('has_credentials', true, ttl: _credentialsFlagTtl);
    } else {
      await _deleteSavedCredentialsUnlocked();
    }
    if (hasToken) {
      await _saveAuthTokenUnlocked(token);
    } else {
      await _deleteAuthTokenUnlocked();
    }

    // A session lives in exactly one place. A stale vault copy is how a
    // revoked session comes back.
    if (hasToken) await _secureCredentialStorage.deleteServerToken(accountId);
    if (hasCredentials) {
      await _secureCredentialStorage.deleteServerCredentials(accountId);
    }
    if (_sessionLeftInVaultFor == accountId) _sessionLeftInVaultFor = null;
    return hasToken || hasCredentials;
  }

  /// Drops [accountId]'s vaulted session, if any, and its browser sign-in
  /// session: every caller ends the account's session, and the refresh token
  /// must not outlive the saved sign-in it renews.
  Future<void> _deleteVaultedSessionUnlocked(String accountId) async {
    await _deleteVaultUnlocked(accountId);
    await _secureCredentialStorage.deleteBrowserSignInSession(accountId);
  }

  /// Drops [accountId]'s vaulted session alone, for a caller that has
  /// taken its browser sign-in session already.
  Future<void> _deleteVaultUnlocked(String accountId) async {
    // Dropped on purpose (a sign-out, say): not a session to keep.
    if (_sessionLeftInVaultFor == accountId) _sessionLeftInVaultFor = null;
    await _secureCredentialStorage.deleteServerToken(accountId);
    await _secureCredentialStorage.deleteServerCredentials(accountId);
  }

  /// Before a commit replaces the live slots for [targetAccountId], files
  /// what they hold for any other account in that account's vault, so signing
  /// in to one account never signs another out. Each vault slot it writes is
  /// recorded in [undo] first, for a rollback to restore.
  Future<void> _stashForeignSessionUnlocked({
    required String targetAccountId,
    required String? previousActiveId,
    required _VaultUndo undo,
  }) async {
    if (previousActiveId != null &&
        previousActiveId != targetAccountId &&
        !_authTokenReadSuppressed) {
      final token = await _retrySecureStorageRead(
        () => _getAuthTokenStrictUnlocked(bypassReadSuppression: true),
        scope: 'storage/optimized/token-stash',
      );
      if (token != null && token.isNotEmpty) {
        await _rememberVaultedTokenUnlocked(undo, previousActiveId);
        await _secureCredentialStorage.saveServerToken(previousActiveId, token);
      }
    }
    if (!_savedCredentialsReadSuppressed) {
      final payload = await _retrySecureStorageRead(
        _secureCredentialStorage.getSavedCredentialsPayloadStrict,
        scope: 'storage/optimized/credentials-stash',
      );
      final owner = _savedCredentialsServerId(payload) ?? previousActiveId;
      if (payload != null &&
          payload.isNotEmpty &&
          owner != null &&
          owner != targetAccountId) {
        await _rememberVaultedCredentialsUnlocked(undo, owner);
        await _secureCredentialStorage.saveServerCredentialsPayload(
          owner,
          payload,
        );
      }
    }
  }

  /// Before the live slots are emptied for [accountId], files a saved
  /// sign-in they hold for another saved account under that account, as a
  /// switch would. Before accounts existed one could outlive a server change,
  /// and the account it names is still signed in. Returns what it filed,
  /// with the account it was filed under.
  ///
  /// The vault slot it writes is recorded in [undo] first, when given.
  Future<({String owner, String credentials})?>
  _fileForeignSavedCredentialsUnlocked(
    String accountId,
    Iterable<ServerConfig> configs, {
    _VaultUndo? undo,
  }) async {
    if (_savedCredentialsReadSuppressed) return null;
    final payload = await _retrySecureStorageRead(
      _secureCredentialStorage.getSavedCredentialsPayloadStrict,
      scope: 'storage/optimized/credentials-stash',
    );
    final owner = _savedCredentialsServerId(payload);
    if (payload == null ||
        payload.isEmpty ||
        owner == null ||
        owner == accountId ||
        !configs.any((config) => config.id == owner)) {
      return null;
    }
    if (undo != null) await _rememberVaultedCredentialsUnlocked(undo, owner);
    try {
      await _secureCredentialStorage.saveServerCredentialsPayload(
        owner,
        payload,
      );
    } catch (error, stackTrace) {
      Error.throwWithStackTrace(_ForeignSignInNotFiled(error), stackTrace);
    }
    return (owner: owner, credentials: payload);
  }

  /// Drops [accountId]'s vaulted session, recording it in [undo] first.
  Future<void> _deleteVaultedSessionUndoablyUnlocked(
    String accountId,
    _VaultUndo undo,
  ) async {
    await _rememberVaultedTokenUnlocked(undo, accountId);
    await _rememberVaultedCredentialsUnlocked(undo, accountId);
    await _rememberBrowserSessionUnlocked(undo, accountId);
    await _deleteVaultedSessionUnlocked(accountId);
  }

  /// Drops [accountId]'s browser sign-in session alone, recording it in
  /// [undo] first.
  Future<void> _deleteBrowserSessionUndoablyUnlocked(
    String accountId,
    _VaultUndo undo,
  ) async {
    await _rememberBrowserSessionUnlocked(undo, accountId);
    await _secureCredentialStorage.deleteBrowserSignInSession(accountId);
  }

  /// Records what [accountId]'s browser sign-in session is before the first
  /// change. A failed read throws, as for the vault.
  Future<void> _rememberBrowserSessionUnlocked(
    _VaultUndo undo,
    String accountId,
  ) async {
    if (undo.browserSessions.containsKey(accountId)) return;
    undo.browserSessions[accountId] = await _retrySecureStorageRead(
      () => _secureCredentialStorage.getBrowserSignInSession(accountId),
      scope: 'storage/optimized/vault-undo',
    );
  }

  /// Records what [accountId]'s vaulted token is before the first change.
  /// A failed read throws: a slot that could not be read must not be
  /// restored as empty.
  Future<void> _rememberVaultedTokenUnlocked(
    _VaultUndo undo,
    String accountId,
  ) async {
    if (undo.tokens.containsKey(accountId)) return;
    undo.tokens[accountId] = await _retrySecureStorageRead(
      () => _secureCredentialStorage.getServerToken(accountId),
      scope: 'storage/optimized/vault-undo',
    );
  }

  Future<void> _rememberVaultedCredentialsUnlocked(
    _VaultUndo undo,
    String accountId,
  ) async {
    if (undo.credentials.containsKey(accountId)) return;
    undo.credentials[accountId] = await _retrySecureStorageRead(
      () => _secureCredentialStorage.getServerCredentialsPayload(accountId),
      scope: 'storage/optimized/vault-undo',
    );
  }

  /// Undoes a failed commit's vault writes and deletions. The live slots are
  /// restored by the rollback itself; a stash copy left behind would put one
  /// session in two places, and a deletion left standing would sign an
  /// account out for an attempt that never happened.
  Future<void> _restoreVaultUnlocked(_VaultUndo undo) async {
    Future<void> restore(Future<void> Function() write) async {
      try {
        await _retrySecureStorageWrite(
          write,
          scope: 'storage/optimized/vault-restore',
        );
      } catch (error, stackTrace) {
        // The live session was restored; only an account kept aside may now
        // read as signed out, as the account list then shows it. That is
        // not worth signing the user out of the live one, which the
        // rollback-uncertain path would.
        DebugLogger.error(
          'vault-restore-failed',
          scope: 'storage/optimized',
          error: error,
          stackTrace: stackTrace,
        );
      }
    }

    for (final MapEntry(key: accountId, value: prior) in undo.tokens.entries) {
      await restore(
        () => prior == null || prior.isEmpty
            ? _secureCredentialStorage.deleteServerToken(accountId)
            : _secureCredentialStorage.saveServerToken(accountId, prior),
      );
    }
    for (final MapEntry(key: accountId, value: prior)
        in undo.credentials.entries) {
      await restore(
        () => prior == null || prior.isEmpty
            ? _secureCredentialStorage.deleteServerCredentials(accountId)
            : _secureCredentialStorage.saveServerCredentialsPayload(
                accountId,
                prior,
              ),
      );
    }
    for (final MapEntry(key: accountId, value: prior)
        in undo.browserSessions.entries) {
      await restore(
        () => prior == null || prior.isEmpty
            ? _secureCredentialStorage.deleteBrowserSignInSession(accountId)
            : _secureCredentialStorage.saveBrowserSignInSession(
                accountId,
                prior,
              ),
      );
    }
  }

  /// Empties the vault, tokens and saved sign-ins alike, and every browser
  /// sign-in session. Sign-out calls this; see
  /// [SecureCredentialStorage.deleteAllServerTokens].
  Future<void> clearTokenVault() => _authStateLock.synchronized(() async {
    await _secureCredentialStorage.deleteAllServerTokens();
    await _secureCredentialStorage.deleteAllServerCredentials();
    await _secureCredentialStorage.deleteAllBrowserSignInSessions();
  });

  /// Server ids holding a vaulted session, for the UI's "signed in" markers.
  Future<Set<String>> vaultedServerIds() =>
      _secureCredentialStorage.vaultedServerIds();

  /// Compare-and-delete: deletes the stored auth token ONLY if it still equals
  /// [expected]. Read + conditional delete run under [_authStateLock], so a
  /// superseded login can roll back its own token write without clobbering a
  /// newer login's token. Returns true if it deleted.
  Future<bool> deleteAuthTokenIfMatches(String expected) {
    return _authStateLock.synchronized(() async {
      final current = await _retrySecureStorageRead(
        () => _getAuthTokenStrictUnlocked(bypassReadSuppression: true),
        scope: 'storage/optimized/token-compare-delete',
      );
      if (current != expected) return false;
      await _deleteAuthTokenUnlocked();
      return true;
    });
  }

  Future<void> _deleteAuthTokenUnlocked() async {
    // Fail closed in this process before crossing the platform boundary. A
    // Keychain delete error is still propagated, but no later notifier rebuild
    // may re-read and republish the retained bearer during recovery.
    _authTokenReadSuppressed = true;
    _cacheManager.write<String>(_authTokenKey, null, ttl: _authTokenTtl);
    try {
      await _secureCredentialStorage.deleteAuthToken();
      DebugLogger.log(
        'Auth token deleted and cache cleared',
        scope: 'storage/optimized',
      );
    } catch (error) {
      DebugLogger.error(
        'Failed to delete auth token',
        scope: 'storage/optimized',
        error: error,
      );
      rethrow;
    }
  }

  // ---------------------------------------------------------------------------
  // Credential APIs (secure storage only)
  // ---------------------------------------------------------------------------
  Future<void> saveCredentials({
    required String serverId,
    required String username,
    required String password,
    String authType = 'credentials',
  }) {
    return _authStateLock.synchronized(
      () => _saveCredentialsUnlocked(
        serverId: serverId,
        username: username,
        password: password,
        authType: authType,
      ),
    );
  }

  Future<void> _saveCredentialsUnlocked({
    required String serverId,
    required String username,
    required String password,
    String authType = 'credentials',
  }) async {
    try {
      await _secureCredentialStorage.saveCredentials(
        serverId: serverId,
        username: username,
        password: password,
        authType: authType,
      );

      _savedCredentialsReadSuppressed = false;
      _cacheManager.write('has_credentials', true, ttl: _credentialsFlagTtl);

      DebugLogger.log(
        'Credentials saved via optimized storage',
        scope: 'storage/optimized',
      );
    } catch (error) {
      DebugLogger.log(
        'Failed to save credentials: $error',
        scope: 'storage/optimized',
      );
      rethrow;
    }
  }

  Future<Map<String, String>?> getSavedCredentials() =>
      _authStateLock.synchronized(_getSavedCredentialsUnlocked);

  /// Reads the credential snapshot without converting an exhausted secure
  /// storage failure into absence. A confirmed null is cached; failures retry
  /// once and then propagate so bootstrap cannot silently disable auto-login.
  Future<Map<String, String>?> getSavedCredentialsStrict() {
    return _authStateLock.synchronized(() async {
      await _settleRegistryMigrationUnlocked();
      return _retrySecureStorageRead(
        _getSavedCredentialsStrictUnlocked,
        scope: 'storage/optimized/credentials',
      );
    });
  }

  /// Runs the registry migration, when it is still due, before a saved
  /// sign-in is read. The migration moves a sign-in whose account collapsed
  /// into another; read before it, the sign-in names an account the
  /// migration then drops, and the silent sign-in started from it finds no
  /// server. Call with [_authStateLock] held and [_serverConfigsLock] not.
  Future<void> _settleRegistryMigrationUnlocked() async {
    if (_registryMigrationSettled) return;
    await _serverConfigsLock.synchronized(
      () => _retrySecureStorageRead(
        _registryForWriteUnlocked,
        scope: 'storage/optimized/server-configs',
      ),
    );
  }

  Future<Map<String, String>?> _getSavedCredentialsUnlocked() async {
    if (_savedCredentialsReadSuppressed) return null;
    try {
      await _settleRegistryMigrationUnlocked();
      final credentials = await _retrySecureStorageRead(
        _getSavedCredentialsStrictUnlocked,
        scope: 'storage/optimized/credentials',
      );
      return credentials;
    } catch (error) {
      DebugLogger.log(
        'Failed to retrieve credentials: $error',
        scope: 'storage/optimized',
      );
      return null;
    }
  }

  Future<Map<String, String>?> _getSavedCredentialsStrictUnlocked({
    bool bypassReadSuppression = false,
  }) async {
    if (_savedCredentialsReadSuppressed && !bypassReadSuppression) return null;
    if (!bypassReadSuppression) {
      final (hit: hasCachedPresence, value: cachedPresence) = _cacheManager
          .lookup<bool>('has_credentials');
      if (hasCachedPresence && cachedPresence == false) return null;
    }
    final credentials = await _secureCredentialStorage.getSavedCredentials();
    if (!bypassReadSuppression) {
      _cacheManager.write(
        'has_credentials',
        credentials != null,
        ttl: _credentialsFlagTtl,
      );
    }
    return credentials;
  }

  /// Deletes the saved sign-in, and the active account's browser sign-in
  /// session, which only ever renews it. The saved sign-in is not read
  /// first, so a locked Keychain can't keep it; one left by another account
  /// before accounts existed leaves that account's session to the sweep.
  Future<void> deleteSavedCredentials() async {
    final dropped = await _authStateLock.synchronized(() async {
      final owner = _rawStoredActiveServerId(bypassReadSuppression: true);
      await _deleteSavedCredentialsUnlocked();
      return owner == null
          ? null
          : await _takeOrphanedBrowserSessionUnlocked(owner);
    });
    _notifyBrowserSessionsDropped([?dropped]);
  }

  Future<void> _deleteSavedCredentialsUnlocked() async {
    // Mirror token deletion's same-process fail-closed fence. The durable
    // caller-level suppression marker handles restart recovery if this write
    // cannot be removed from Keychain.
    _savedCredentialsReadSuppressed = true;
    _cacheManager.write('has_credentials', false, ttl: _credentialsFlagTtl);
    try {
      await _secureCredentialStorage.deleteSavedCredentials();
      DebugLogger.log(
        'Credentials deleted via optimized storage',
        scope: 'storage/optimized',
      );
    } catch (error) {
      DebugLogger.error(
        'Failed to delete credentials',
        scope: 'storage/optimized',
        error: error,
      );
      rethrow;
    }
  }

  /// Compare-and-delete: deletes the saved credentials ONLY if they still match
  /// [expected] (serverId/username/password). Read + conditional delete run
  /// under [_authStateLock], so a newer login that saved different credentials
  /// isn't clobbered. Returns true if it deleted.
  ///
  /// The browser sign-in session of the account they name goes with them: it
  /// only ever renews a saved browser sign-in.
  Future<bool> deleteSavedCredentialsIfMatches(
    Map<String, String> expected,
  ) async {
    StoredBrowserSignInSession? dropped;
    final deleted = await _authStateLock.synchronized(() async {
      final current = await _retrySecureStorageRead(
        () => _getSavedCredentialsStrictUnlocked(bypassReadSuppression: true),
        scope: 'storage/optimized/credentials-compare-delete',
      );
      final matches =
          current != null &&
          current['serverId'] == expected['serverId'] &&
          current['username'] == expected['username'] &&
          current['password'] == expected['password'];
      if (!matches) return false;
      await _deleteSavedCredentialsUnlocked();
      final owner = current['serverId'];
      if (owner != null && owner.isNotEmpty) {
        dropped = await _takeOrphanedBrowserSessionUnlocked(owner);
      }
      return true;
    });
    _notifyBrowserSessionsDropped([?dropped]);
    return deleted;
  }

  /// Clears an exact saved credential only while its server id is still absent.
  ///
  /// The missing-server check, credential comparison/delete, and dangling
  /// active-id cleanup share auth→config locks, so a concurrent config add
  /// cannot turn a stale provider observation into deletion of valid data.
  Future<bool> deleteSavedCredentialsIfMatchesAndServerMissing(
    Map<String, String> expected,
  ) async {
    StoredBrowserSignInSession? dropped;
    try {
      return await _authStateLock.synchronized(
        () => _serverConfigsLock.synchronized(() async {
          final serverId = expected['serverId'];
          if (serverId == null) return false;
          final configs = await _getServerConfigsStrictUnlocked();
          if (configs.any((config) => config.id == serverId)) return false;

          final payload = await _secureCredentialStorage
              .getSavedCredentialsPayloadStrict();
          if (!_savedCredentialsPayloadMatches(payload, expected)) {
            return false;
          }

          await _deleteSavedCredentialsUnlocked();
          dropped = await _takeOrphanedBrowserSessionUnlocked(serverId);
          if (_rawStoredActiveServerId(bypassReadSuppression: true) ==
              serverId) {
            await _writeActiveServerIdWithoutConfigSync(null);
          }
          return true;
        }),
      );
    } finally {
      // Gone for good once taken, whatever the write after it does.
      _notifyBrowserSessionsDropped([?dropped]);
    }
  }

  Future<bool> hasCredentials() async {
    if (_savedCredentialsReadSuppressed) return false;
    final (hit: hasCachedValue, value: hasCredentials) = _cacheManager
        .lookup<bool>('has_credentials');
    if (hasCachedValue) {
      return hasCredentials == true;
    }
    final credentials = await getSavedCredentials();
    return credentials != null;
  }

  // ---------------------------------------------------------------------------
  // Preference helpers (Hive-backed)
  // ---------------------------------------------------------------------------
  Future<void> saveServerConfigs(List<ServerConfig> configs) async {
    // Dropped for good once dropped, whatever becomes of the save.
    final droppedBrowserSessions = <StoredBrowserSignInSession>[];
    try {
      await _authStateLock.synchronized(
        () => _serverConfigsLock.synchronized(
          () => _saveServerConfigsLocked(configs, droppedBrowserSessions),
        ),
      );
    } finally {
      _notifyBrowserSessionsDropped(droppedBrowserSessions);
    }
  }

  /// Saves the connection [id] as [edit] makes it from the connection as
  /// stored when the write runs, as [saveServerConfigs] saves: a change
  /// another window saved meanwhile, to it or to another connection, is
  /// kept. Returns what was saved; null, saving nothing, once [id] is no
  /// longer saved.
  Future<ServerConfig?> editServerConfig(
    String id,
    ServerConfig Function(ServerConfig stored) edit,
  ) async {
    final droppedBrowserSessions = <StoredBrowserSignInSession>[];
    try {
      return await _authStateLock.synchronized(
        () => _serverConfigsLock.synchronized(() async {
          final configs = await _getServerConfigsStrictUnlocked();
          final index = configs.indexWhere((config) => config.id == id);
          if (index < 0) return null;
          final edited = edit(configs[index]);
          await _saveServerConfigsLocked(
            [...configs]..[index] = edited,
            droppedBrowserSessions,
          );
          return edited;
        }),
      );
    } finally {
      _notifyBrowserSessionsDropped(droppedBrowserSessions);
    }
  }

  /// [saveServerConfigs]'s write. Call with [_authStateLock] and
  /// [_serverConfigsLock] held. The browser sign-in sessions it drops are
  /// added to [droppedBrowserSessions].
  Future<void> _saveServerConfigsLocked(
    List<ServerConfig> configs,
    List<StoredBrowserSignInSession> droppedBrowserSessions,
  ) async {
    final currentConfigs = await _getServerConfigsStrictUnlocked();
    final sanitizedConfigs = configs
        .map(
          (config) => config.apiKey == null
              ? config
              : config.copyWith(apiKey: null),
        )
        .toList(growable: false);
    // Judge ownership by what the save will store, not by what was passed:
    // accounts on one server share its endpoint, so an edit made through
    // one account moves every other account on that server too.
    // Through the routes in use, as the current configs were projected.
    final selection = _endpointSelection();
    final stored = await _registryForWriteUnlocked();
    final merged = stored.mergeServerConfigs(
      sanitizedConfigs,
      selectedEndpoints: selection,
    );
    _refuseTakenConnection(stored, merged);
    final nextConfigs = merged.projectAll(selectedEndpoints: selection);
    final rawActiveServerId = _rawStoredActiveServerId();
    final currentActiveId = _effectiveActiveServerId(
      configs: currentConfigs,
      rawActiveServerId: rawActiveServerId,
    );
    final nextActiveId = _effectiveActiveServerId(
      configs: nextConfigs,
      rawActiveServerId: rawActiveServerId,
    );
    final currentActive = currentConfigs
        .where((config) => config.id == currentActiveId)
        .firstOrNull;
    final nextActive = nextConfigs
        .where((config) => config.id == nextActiveId)
        .firstOrNull;
    // Session ownership follows the server identity (id, origin URL, mTLS
    // client identity), not per-request metadata. Editing custom headers
    // or the self-signed policy of the same server keeps the same account
    // session, and stripping a legacy persisted apiKey is a one-time
    // migration rather than an ownership change.
    final activeOwnershipChanged =
        currentActiveId != nextActiveId ||
        (currentActive != null &&
            nextActive != null &&
            !_hasSameServerSessionOwnershipIdentity(
              currentActive,
              nextActive,
            ));

    final credentialsPayload = await _secureCredentialStorage
        .getSavedCredentialsPayloadStrict();
    final credentialServerId = _savedCredentialsServerId(
      credentialsPayload,
    );
    var credentialOwnershipChanged = false;
    if (credentialsPayload != null) {
      final currentCredentialConfig = currentConfigs
          .where((config) => config.id == credentialServerId)
          .firstOrNull;
      final nextCredentialConfig = nextConfigs
          .where((config) => config.id == credentialServerId)
          .firstOrNull;
      credentialOwnershipChanged =
          credentialServerId == null ||
          currentCredentialConfig == null ||
          nextCredentialConfig == null ||
          !_hasSameServerSessionOwnershipIdentity(
            currentCredentialConfig,
            nextCredentialConfig,
          );
    }

    // Security-owner changes are tokenless before the config payload can
    // point at the new origin. Metadata-only edits retain the session.
    if (activeOwnershipChanged) await _deleteAuthTokenUnlocked();
    if (credentialOwnershipChanged) {
      await _deleteSavedCredentialsUnlocked();
    }
    // The same holds for sessions kept aside, the active account's
    // included: a switch that failed part-way can leave its session in
    // the vault, where selecting it again takes that session up.
    await _dropVaultedSessionsOfMovedAccountsUnlocked(
      current: currentConfigs,
      next: nextConfigs,
      dropped: droppedBrowserSessions,
    );
    await _saveServerConfigsUnlocked(sanitizedConfigs);
    if (rawActiveServerId != nextActiveId) {
      await _writeActiveServerIdWithoutConfigSync(nextActiveId);
    }
    // A normal config edit supersedes any uncommitted auth candidate. The
    // candidate itself is only in memory, so there is nothing durable to
    // roll back and its later transaction-id claim must fail.
    _stagedServerConfigCandidate = null;
  }

  /// Drops the session kept aside for each account in [current] whose
  /// server moves in [next] -- through its own edit or another account's on
  /// the same server -- or that [next] no longer has: it must not take its
  /// old bearer to the new origin. [next] is what the save will store, not
  /// what was passed to it, since accounts on one server share its endpoint.
  /// [skip] keeps its vault; [undo] records what went, for a rollback.
  ///
  /// Without [undo] the drop is final: each browser sign-in session it
  /// drops is added to [dropped], for the caller to tell of
  /// ([droppedBrowserSessions]) however the rest of its change goes.
  Future<void> _dropVaultedSessionsOfMovedAccountsUnlocked({
    required List<ServerConfig> current,
    required List<ServerConfig> next,
    String? skip,
    _VaultUndo? undo,
    List<StoredBrowserSignInSession>? dropped,
  }) async {
    for (final account in current) {
      if (account.id == skip) continue;
      final moved = next
          .where((config) => config.id == account.id)
          .firstOrNull;
      if (moved != null &&
          _hasSameServerSessionOwnershipIdentity(account, moved)) {
        continue;
      }
      if (undo == null) {
        final session = await _takeBrowserSessionUnlocked(account.id);
        if (session != null) dropped?.add(session);
        await _deleteVaultUnlocked(account.id);
      } else {
        await _deleteVaultedSessionUndoablyUnlocked(account.id, undo);
      }
    }
  }

  String? _savedCredentialsServerId(String? payload) {
    if (payload == null || payload.isEmpty) return null;
    try {
      final decoded = jsonDecode(payload);
      if (decoded is Map<String, dynamic>) {
        final value = decoded['serverId']?.toString();
        return value == null || value.isEmpty ? null : value;
      }
    } catch (_) {
      return null;
    }
    return null;
  }

  /// What a sign-out that keeps server details keeps of [registry]: every
  /// server with all its routes in order, their URLs, labels and certificate
  /// policy, and its browser sign-in settings, and every account, no longer
  /// proven to be anyone and without captured cookies. Custom headers and
  /// client identities are secrets and go. Built from the registry, not from
  /// its projections, which carry only the route each account is using.
  OpenWebUiRegistry _retainNonSecretServerDetails(OpenWebUiRegistry registry) {
    return OpenWebUiRegistry(
      servers: [
        for (final server in registry.servers)
          OpenWebUiServer(
            id: server.id,
            name: server.name,
            endpoints: [
              for (final endpoint in server.endpoints)
                OpenWebUiEndpoint(
                  id: endpoint.id,
                  url: endpoint.url,
                  label: endpoint.label,
                  allowSelfSignedCertificates:
                      endpoint.allowSelfSignedCertificates,
                ),
            ],
            // A public client's id and issuer are not secrets; the refresh
            // tokens issued to it are, and go with the wipe.
            browserSignIn: server.browserSignIn,
          ),
      ],
      accounts: [
        for (final account in registry.accounts)
          OpenWebUiAccount(
            id: account.id,
            serverId: account.serverId,
            isActive: account.isActive,
            lastConnected: account.lastConnected,
          ),
      ],
    );
  }

  void _notifyRollbackUncertainSafely(void Function()? callback) {
    if (callback == null) return;
    try {
      callback();
    } catch (error) {
      // The transaction/rollback exception is authoritative. A UI poison
      // callback is advisory and must never replace that diagnostic.
      DebugLogger.warning(
        'rollback-uncertainty-callback-failed',
        scope: 'storage/optimized',
        data: {'errorType': error.runtimeType.toString()},
      );
    }
  }

  /// Makes [config] the active account for a fresh sign-in without ever
  /// pairing the prior account's bearer token with the new origin.
  ///
  /// Other saved accounts stay: the account being left keeps its session in
  /// its vault, so adding an account never signs another out. Only accounts
  /// with nothing behind them -- an earlier sign-in that was abandoned before
  /// it proved a user or saved a session -- are dropped, along with any
  /// session [config]'s own id still had vaulted, since it is being signed
  /// in to afresh.
  ///
  /// Token deletion is the first durable write after the stash. Any crash or
  /// later storage failure therefore leaves either the old ownership or the
  /// new ownership without a live bearer token. Explicit candidate custom
  /// headers remain available for this sign-in attempt; logout later revokes
  /// captured proxy Cookie headers while preserving user-configured
  /// connection headers.
  ///
  /// [joins] is asked about the saved servers as they are stored when the
  /// selection is written, right before it writes: false declines it, as a
  /// failed [canCommit] does. An account added on a saved server passes
  /// whether that server still has the address [config] was made from, so
  /// it never becomes a server of its own.
  ///
  /// [onWriting] is told when the first write begins. False without it
  /// means nothing was written or published: the previous account's session
  /// is as it was.
  Future<bool> selectUnauthenticatedServerConfig(
    ServerConfig config, {
    required FutureOr<void> Function() publish,
    bool Function()? canCommit,
    bool Function(OpenWebUiRegistry stored)? joins,
    void Function()? onRollbackUncertain,
    void Function()? onWriting,
  }) async {
    var dropped = const <StoredBrowserSignInSession>[];
    final selected = await _authStateLock.synchronized(
      () => _serverConfigsLock.synchronized(() async {
        bool ownsAttempt() => canCommit?.call() ?? true;
        if (!ownsAttempt()) return false;

        final previousConfigs = List<ServerConfig>.unmodifiable(
          await _getServerConfigsStrictUnlocked(),
        );
        final previousRegistry = await _snapshotRegistryUnlocked();
        if (!ownsAttempt()) return false;
        final previousActiveServerId = _rawStoredActiveServerId();
        final previousToken = await _getAuthTokenStrictUnlocked();
        if (!ownsAttempt()) return false;
        final previousCredentialsReadSuppressed =
            _savedCredentialsReadSuppressed;
        final previousCredentialsPayload = previousCredentialsReadSuppressed
            ? null
            : await _secureCredentialStorage.getSavedCredentialsPayloadStrict();
        if (!ownsAttempt()) return false;

        final selected = config.copyWith(apiKey: null, isActive: true);
        // Selecting the account ends a park; a rollback puts it back, or the
        // one saved account would be active again by fallback.
        final wasParked = isOpenWebUiParked;
        final previousActiveId = _effectiveActiveServerId(
          configs: previousConfigs,
          rawActiveServerId: previousActiveServerId,
        );
        final registry = await _registryForWriteUnlocked();
        final vaulted = await _secureCredentialStorage.vaultedServerIds();
        if (!ownsAttempt()) return false;
        if (!(joins?.call(registry) ?? true)) return false;
        final previousHasLiveSession =
            (previousToken != null && previousToken.isNotEmpty) ||
            (previousCredentialsPayload != null &&
                previousCredentialsPayload.isNotEmpty);
        // A saved sign-in from before accounts existed can name another
        // account than the active one; that account has it behind it.
        final liveSignInOwner = _savedCredentialsServerId(
          previousCredentialsPayload,
        );
        bool abandoned(ServerConfig candidate) =>
            registry.account(candidate.id)?.userId == null &&
            !vaulted.contains(candidate.id) &&
            candidate.id != liveSignInOwner &&
            (candidate.id != previousActiveId || !previousHasLiveSession);
        final nextConfigs = <ServerConfig>[
          for (final existing in previousConfigs)
            if (existing.id != selected.id && !abandoned(existing))
              existing.copyWith(isActive: false),
          selected,
        ];
        final pruned = [
          for (final existing in previousConfigs)
            if (existing.id != selected.id && abandoned(existing)) existing.id,
        ];
        _refuseTakenConnection(
          registry,
          registry.mergeServerConfigs(
            nextConfigs,
            selectedEndpoints: _endpointSelection(),
          ),
        );

        final previousStage = _stagedServerConfigCandidate;
        var persistenceStarted = false;
        final vaultUndo = _VaultUndo();
        try {
          persistenceStarted = true;
          onWriting?.call();
          // Even when re-selecting the active account: the saved sign-in
          // can be another account's, from before accounts existed. The
          // account's own session is not filed; it is signed in to afresh.
          await _stashForeignSessionUnlocked(
            targetAccountId: selected.id,
            previousActiveId: previousActiveId,
            undo: vaultUndo,
          );
          if (!ownsAttempt()) throw const _StagedAuthAttemptSuperseded();
          if (vaulted.contains(selected.id)) {
            await _deleteVaultedSessionUndoablyUnlocked(
              selected.id,
              vaultUndo,
            );
            if (!ownsAttempt()) throw const _StagedAuthAttemptSuperseded();
          }
          // Selecting an account with its server edited moves every account
          // on that server, the one just filed away included. Judged on the
          // routes in use, which is where the save applies the edit.
          final selection = _endpointSelection();
          await _dropVaultedSessionsOfMovedAccountsUnlocked(
            current: registry.projectAll(selectedEndpoints: selection),
            next: registry
                .mergeServerConfigs(nextConfigs, selectedEndpoints: selection)
                .projectAll(selectedEndpoints: selection),
            skip: selected.id,
            undo: vaultUndo,
          );

          await _deleteAuthTokenUnlocked();
          if (!ownsAttempt()) throw const _StagedAuthAttemptSuperseded();

          await _deleteSavedCredentialsUnlocked();
          // A browser sign-in session renews only the saved sign-in just
          // dropped, and one left by an account pruned here renews nothing.
          for (final accountId in [selected.id, ...pruned]) {
            await _deleteBrowserSessionUndoablyUnlocked(accountId, vaultUndo);
          }
          if (!ownsAttempt()) throw const _StagedAuthAttemptSuperseded();

          // The candidate's headers were explicitly supplied and already used
          // to verify this connection. Keep that exact candidate material long
          // enough to complete sign-in, while never merging baseline headers.
          await _saveServerConfigsUnlocked(nextConfigs);
          if (!ownsAttempt()) throw const _StagedAuthAttemptSuperseded();

          // A rollback puts the route in use back with the registry.
          await _selectRouteOfUnlocked(selected);

          await _writeActiveServerIdWithoutConfigSync(selected.id);
          if (!ownsAttempt()) throw const _StagedAuthAttemptSuperseded();

          _stagedServerConfigCandidate = null;
          try {
            await publish();
            if (!ownsAttempt()) throw const _StagedAuthAttemptSuperseded();
          } catch (_) {
            _stagedServerConfigCandidate = previousStage;
            rethrow;
          }
          dropped = _droppedBrowserSessions(vaultUndo);
          return true;
        } on _StagedAuthAttemptSuperseded catch (commitError) {
          if (persistenceStarted) {
            await _restoreVaultUnlocked(vaultUndo);
            try {
              await _restoreServerSessionUnlocked(
                registry: previousRegistry,
                activeServerId: previousActiveServerId,
                token: previousToken,
                restoreCredentials: true,
                credentialsPayload: previousCredentialsPayload,
                credentialsReadSuppressed: previousCredentialsReadSuppressed,
              );
              await _restoreParkUnlocked(wasParked: wasParked);
              _stagedServerConfigCandidate = previousStage;
            } catch (rollbackError, rollbackStackTrace) {
              await _bestEffortFailClosedServerSessionRestoreUnlocked(
                registry: previousRegistry,
                activeServerId: previousActiveServerId,
              );
              _notifyRollbackUncertainSafely(onRollbackUncertain);
              Error.throwWithStackTrace(
                ServerConfigSessionRollbackException(
                  commitError: commitError,
                  rollbackError: rollbackError,
                ),
                rollbackStackTrace,
              );
            }
          }
          return false;
        } catch (commitError, commitStackTrace) {
          if (persistenceStarted) {
            await _restoreVaultUnlocked(vaultUndo);
            try {
              if (commitError is ServerConfigSessionRollbackException) {
                await _restoreTokenlessSanitizedServerSessionUnlocked(
                  registry: previousRegistry,
                  activeServerId: previousActiveServerId,
                );
                _notifyRollbackUncertainSafely(onRollbackUncertain);
              } else {
                await _restoreServerSessionUnlocked(
                  registry: previousRegistry,
                  activeServerId: previousActiveServerId,
                  token: previousToken,
                  restoreCredentials: true,
                  credentialsPayload: previousCredentialsPayload,
                  credentialsReadSuppressed: previousCredentialsReadSuppressed,
                );
                _stagedServerConfigCandidate = previousStage;
              }
              await _restoreParkUnlocked(wasParked: wasParked);
            } catch (rollbackError, rollbackStackTrace) {
              await _bestEffortFailClosedServerSessionRestoreUnlocked(
                registry: previousRegistry,
                activeServerId: previousActiveServerId,
              );
              _notifyRollbackUncertainSafely(onRollbackUncertain);
              Error.throwWithStackTrace(
                ServerConfigSessionRollbackException(
                  commitError: commitError,
                  rollbackError: rollbackError,
                ),
                rollbackStackTrace,
              );
            }
          }
          Error.throwWithStackTrace(commitError, commitStackTrace);
        }
      }),
    );
    if (selected) _notifyBrowserSessionsDropped(dropped);
    return selected;
  }

  /// Refuses ([ServerConnectionTaken]) a write that would save [next] over
  /// [stored] with a route of one saved server reached as another server's
  /// is ([OpenWebUiRegistry.connectionTakenSince]). [_saveRegistryUnlocked]
  /// asks it of every write; a write that moves a session or credentials
  /// first (a sign-in, a saved account list) asks it before those too, so a
  /// refusal leaves them as they were.
  void _refuseTakenConnection(
    OpenWebUiRegistry stored,
    OpenWebUiRegistry next,
  ) {
    final taken = next.connectionTakenSince(stored);
    if (taken != null) throw ServerConnectionTaken(taken);
  }

  /// Saves [configs] as the complete account list.
  ///
  /// The registry is the stored form; [configs] are folded into it by
  /// [OpenWebUiRegistry.mergeServerConfigs], which keeps every account's
  /// server, its other endpoints and its proven user while applying the
  /// edits the configs carry.
  Future<void> _saveServerConfigsUnlocked(
    List<ServerConfig> configs, {
    bool authorizeReads = true,
  }) async {
    try {
      final base = await _registryForWriteUnlocked();
      await _saveRegistryUnlocked(
        base.mergeServerConfigs(
          configs,
          selectedEndpoints: _endpointSelection(),
        ),
        authorizeReads: authorizeReads,
      );
      DebugLogger.log(
        'Server configs saved (${configs.length} entries)',
        scope: 'storage/optimized',
      );
    } catch (error) {
      DebugLogger.log(
        'Failed to save server configs: $error',
        scope: 'storage/optimized',
      );
      rethrow;
    }
  }

  /// Captures the exact server ownership that an API client will validate.
  ///
  /// Call this immediately before the network authentication request and pass
  /// the returned opaque snapshot to [commitExistingServerSession]. A null
  /// result means the API client's config is already absent, has changed
  /// security/transport identity, or (for foreground login) is no longer the
  /// selected server.
  Future<ServerSessionOwnershipSnapshot?> captureServerSessionOwnership({
    required ServerConfig validatedConfig,
    required bool requireActive,
  }) {
    return _authStateLock.synchronized(
      () => _serverConfigsLock.synchronized(() async {
        final configs = await _getServerConfigsStrictUnlocked();
        final storedConfig = configs
            .where((config) => config.id == validatedConfig.id)
            .firstOrNull;
        if (storedConfig == null ||
            !_hasSameServerAuthTransportIdentity(
              storedConfig,
              validatedConfig,
            )) {
          return null;
        }

        if (requireActive &&
            _effectiveActiveServerId(
                  configs: configs,
                  rawActiveServerId: _rawStoredActiveServerId(),
                ) !=
                storedConfig.id) {
          return null;
        }

        return (
          revision: _serverOwnershipRevision,
          serverConfig: storedConfig,
          requireActive: requireActive,
        );
      }),
    );
  }

  /// Captures the current stored identity for a saved credential's server id.
  ///
  /// Unlike a Riverpod config-list lookup, this read is serialized with config
  /// writers. A null result therefore proves the id was absent at this storage
  /// revision and is safe to use for value-matched stale-credential cleanup.
  Future<ServerSessionOwnershipSnapshot?> captureSavedServerSessionOwnership(
    String serverId,
  ) {
    return _authStateLock.synchronized(
      () => _serverConfigsLock.synchronized(() async {
        final configs = await _getServerConfigsStrictUnlocked();
        final storedConfig = configs
            .where((config) => config.id == serverId)
            .firstOrNull;
        if (storedConfig == null) return null;
        return (
          revision: _serverOwnershipRevision,
          serverConfig: storedConfig,
          requireActive: false,
        );
      }),
    );
  }

  /// Atomically commits a token for an already-saved, pre-network ownership
  /// snapshot and publishes the authenticated state while both storage locks
  /// remain held.
  ///
  /// The previous token is removed before any owner write and the new token is
  /// saved last. A crash at any earlier prefix is therefore tokenless. On any
  /// failure after mutation starts, rollback deletes the candidate token,
  /// restores the exact raw active id/config list/remembered credentials, and
  /// restores the previous token only after every ownership write succeeds.
  ///
  /// [browserSession] says what becomes of the account's browser sign-in
  /// session; see [BrowserSessionCommit] for the default. It is written beside
  /// the saved sign-in and rolled back with it. One to keep or replace needs
  /// a saved browser sign-in: [rememberedCredentials] of that auth type, or,
  /// to keep, the saved sign-in kept as it was. A replacement issued under
  /// other browser sign-in settings than the server has now is dropped
  /// instead: it could not renew the session.
  Future<bool> commitExistingServerSession({
    required ServerSessionOwnershipSnapshot ownership,
    required String token,
    required bool Function() canCommit,
    required FutureOr<void> Function() publish,
    Map<String, String>? rememberedCredentials,
    Map<String, String>? expectedSavedCredentials,
    BrowserSessionCommit? browserSession,
    void Function()? onRollbackUncertain,
  }) async {
    var dropped = const <StoredBrowserSignInSession>[];
    final committed = await _authStateLock.synchronized(
      () => _serverConfigsLock.synchronized(() async {
        if (!canCommit() || _serverOwnershipRevision != ownership.revision) {
          return false;
        }

        final previousConfigs = List<ServerConfig>.unmodifiable(
          await _getServerConfigsStrictUnlocked(),
        );
        final previousRegistry = await _snapshotRegistryUnlocked();
        if (!canCommit() || _serverOwnershipRevision != ownership.revision) {
          return false;
        }

        final targetConfig = previousConfigs
            .where(
              (config) =>
                  config.id == ownership.serverConfig.id &&
                  _hasSameServerAuthTransportIdentity(
                    config,
                    ownership.serverConfig,
                  ),
            )
            .firstOrNull;
        if (targetConfig == null) return false;

        final previousActiveServerId = _rawStoredActiveServerId();
        if (ownership.requireActive &&
            _effectiveActiveServerId(
                  configs: previousConfigs,
                  rawActiveServerId: previousActiveServerId,
                ) !=
                targetConfig.id) {
          return false;
        }

        final previousToken = await _getAuthTokenStrictUnlocked();
        if (!canCommit() || _serverOwnershipRevision != ownership.revision) {
          return false;
        }

        // The live saved sign-in belongs to the committed account afterwards.
        // A non-remembered login deletes it; silent login is the sole path
        // that retains an exact expected payload. One left behind by another
        // account is filed in that account's vault first. Snapshot
        // unconditionally so any later failure can restore the complete prior
        // transaction.
        final previousCredentialsReadSuppressed =
            _savedCredentialsReadSuppressed;
        final previousCredentialsPayload = previousCredentialsReadSuppressed
            ? null
            : await _secureCredentialStorage.getSavedCredentialsPayloadStrict();
        if (expectedSavedCredentials != null &&
            !_savedCredentialsPayloadMatches(
              previousCredentialsPayload,
              expectedSavedCredentials,
            )) {
          return false;
        }
        if (!canCommit() || _serverOwnershipRevision != ownership.revision) {
          return false;
        }
        if (rememberedCredentials != null &&
            (rememberedCredentials['serverId'] != targetConfig.id ||
                rememberedCredentials['username'] == null ||
                rememberedCredentials['password'] == null)) {
          throw ArgumentError(
            'Remembered credentials must belong to the validated server',
          );
        }
        final browserSessionCommit =
            browserSession ??
            (expectedSavedCredentials != null && rememberedCredentials == null
                ? BrowserSessionCommit.keep
                : BrowserSessionCommit.delete);
        final remembersBrowserSignIn =
            rememberedCredentials?['authType'] == AuthTypes.ssoBrowser;
        final keepsSavedSignIn =
            rememberedCredentials == null && expectedSavedCredentials != null;
        final browserSessionAllowed = switch (browserSessionCommit) {
          BrowserSessionDelete() => true,
          BrowserSessionKeep() => remembersBrowserSignIn || keepsSavedSignIn,
          BrowserSessionReplace() => remembersBrowserSignIn,
        };
        if (!browserSessionAllowed) {
          throw ArgumentError(
            'A browser sign-in session needs a saved browser sign-in',
          );
        }
        final browserSessionReplacement = switch (browserSessionCommit) {
          BrowserSessionReplace(:final session) => _browserSessionForAccount(
            previousRegistry.registry,
            targetConfig.id,
            session,
          ),
          _ => null,
        };

        final committedConfigs = previousConfigs
            .map(
              (config) =>
                  config.copyWith(isActive: config.id == targetConfig.id),
            )
            .toList(growable: false);
        final configsNeedWrite = previousConfigs.any(
          (config) => config.isActive != (config.id == targetConfig.id),
        );
        final activeIdNeedsWrite = previousActiveServerId != targetConfig.id;
        final stagedBeforeCommit = _stagedServerConfigCandidate;
        // Choosing the account by id ends a park; a rollback puts it back.
        final wasParked = isOpenWebUiParked;

        var persistenceStarted = false;
        var configsWritten = false;
        var activeIdWritten = false;
        var credentialsWritten = false;
        final vaultUndo = _VaultUndo();
        try {
          persistenceStarted = true;
          await _stashForeignSessionUnlocked(
            targetAccountId: targetConfig.id,
            previousActiveId: _effectiveActiveServerId(
              configs: previousConfigs,
              rawActiveServerId: previousActiveServerId,
            ),
            undo: vaultUndo,
          );
          if (!canCommit()) throw const _StagedAuthAttemptSuperseded();

          await _deleteAuthTokenUnlocked();
          if (!canCommit()) throw const _StagedAuthAttemptSuperseded();

          if (configsNeedWrite) {
            configsWritten = true;
            await _saveServerConfigsUnlocked(committedConfigs);
            if (!canCommit()) throw const _StagedAuthAttemptSuperseded();
          }

          if (activeIdNeedsWrite) {
            activeIdWritten = true;
            await _writeActiveServerIdWithoutConfigSync(targetConfig.id);
            if (!canCommit()) throw const _StagedAuthAttemptSuperseded();
          }

          if (rememberedCredentials != null) {
            credentialsWritten = true;
            await _saveCredentialsUnlocked(
              serverId: targetConfig.id,
              username: rememberedCredentials['username']!,
              password: rememberedCredentials['password']!,
              // A browser sign-in whose session was dropped can't renew:
              // saved as one, it would claim it could.
              authType:
                  browserSessionCommit is BrowserSessionReplace &&
                      browserSessionReplacement == null
                  ? AuthTypes.sso
                  : rememberedCredentials['authType'] ??
                        AuthTypes.credentials,
            );
            if (!canCommit()) throw const _StagedAuthAttemptSuperseded();
          } else if (expectedSavedCredentials == null) {
            credentialsWritten = true;
            await _deleteSavedCredentialsUnlocked();
            if (!canCommit()) throw const _StagedAuthAttemptSuperseded();
          }

          if (browserSessionCommit is! BrowserSessionKeep) {
            await _rememberBrowserSessionUnlocked(vaultUndo, targetConfig.id);
            if (browserSessionReplacement == null) {
              await _secureCredentialStorage.deleteBrowserSignInSession(
                targetConfig.id,
              );
            } else {
              await _secureCredentialStorage.saveBrowserSignInSession(
                targetConfig.id,
                browserSessionReplacement.encode(),
              );
            }
          }

          await _saveAuthTokenUnlocked(token);
          if (!canCommit()) throw const _StagedAuthAttemptSuperseded();

          _stagedServerConfigCandidate = null;
          try {
            await publish();
            if (!canCommit()) throw const _StagedAuthAttemptSuperseded();
          } catch (_) {
            _stagedServerConfigCandidate = stagedBeforeCommit;
            rethrow;
          }
          dropped = [
            ..._droppedBrowserSessions(
              vaultUndo,
              kept: {?browserSessionReplacement?.refreshToken},
            ),
            // Refused as issued under other settings: kept nowhere, so
            // nothing else would revoke its refresh token.
            if (browserSessionCommit case BrowserSessionReplace(
              :final session,
            ) when browserSessionReplacement == null)
              (accountId: targetConfig.id, session: session),
          ];
          return true;
        } on _StagedAuthAttemptSuperseded catch (commitError) {
          if (persistenceStarted) {
            await _restoreVaultUnlocked(vaultUndo);
            try {
              await _restoreServerSessionUnlocked(
                registry: previousRegistry,
                activeServerId: previousActiveServerId,
                token: previousToken,
                restoreConfigs: configsWritten,
                restoreActiveServerId: activeIdWritten,
                restoreCredentials: credentialsWritten,
                credentialsPayload: previousCredentialsPayload,
                credentialsReadSuppressed: previousCredentialsReadSuppressed,
              );
              await _restoreParkUnlocked(wasParked: wasParked);
            } catch (rollbackError, rollbackStackTrace) {
              await _bestEffortFailClosedServerSessionRestoreUnlocked(
                registry: previousRegistry,
                activeServerId: previousActiveServerId,
              );
              _notifyRollbackUncertainSafely(onRollbackUncertain);
              Error.throwWithStackTrace(
                ServerConfigSessionRollbackException(
                  commitError: commitError,
                  rollbackError: rollbackError,
                ),
                rollbackStackTrace,
              );
            }
          }
          return false;
        } catch (commitError, commitStackTrace) {
          if (persistenceStarted) {
            await _restoreVaultUnlocked(vaultUndo);
            try {
              if (commitError is ServerConfigSessionRollbackException) {
                // The non-secret logout fence itself could not be restored.
                // Never resurrect a previous bearer, saved credential, or
                // proxy Cookie under a possibly-cleared fence.
                await _restoreTokenlessSanitizedServerSessionUnlocked(
                  registry: previousRegistry,
                  activeServerId: previousActiveServerId,
                  // Even when the forward commit did not touch configs, the
                  // baseline may contain the Cookie that the uncertain fence
                  // was suppressing. Force a sanitized durable rewrite.
                  restoreConfigs: true,
                  restoreActiveServerId: activeIdWritten,
                );
                _notifyRollbackUncertainSafely(onRollbackUncertain);
              } else {
                await _restoreServerSessionUnlocked(
                  registry: previousRegistry,
                  activeServerId: previousActiveServerId,
                  token: previousToken,
                  restoreConfigs: configsWritten,
                  restoreActiveServerId: activeIdWritten,
                  restoreCredentials: credentialsWritten,
                  credentialsPayload: previousCredentialsPayload,
                  credentialsReadSuppressed: previousCredentialsReadSuppressed,
                );
              }
              await _restoreParkUnlocked(wasParked: wasParked);
            } catch (rollbackError, rollbackStackTrace) {
              await _bestEffortFailClosedServerSessionRestoreUnlocked(
                registry: previousRegistry,
                activeServerId: previousActiveServerId,
              );
              _notifyRollbackUncertainSafely(onRollbackUncertain);
              Error.throwWithStackTrace(
                ServerConfigSessionRollbackException(
                  commitError: commitError,
                  rollbackError: rollbackError,
                ),
                rollbackStackTrace,
              );
            }
          }
          Error.throwWithStackTrace(commitError, commitStackTrace);
        }
      }),
    );
    if (committed) _notifyBrowserSessionsDropped(dropped);
    return committed;
  }

  /// Full transport identity used to pin a token commit to the exact stored
  /// config it was validated against (URL, headers, TLS policy, mTLS
  /// identity).
  ///
  /// The legacy `apiKey` field is deliberately excluded: it is stripped from
  /// every persisted config, so a config migrated from an older install would
  /// otherwise never match its own sanitized successor.
  bool _hasSameServerAuthTransportIdentity(
    ServerConfig stored,
    ServerConfig validated,
  ) {
    return stored.id == validated.id &&
        _normalizedServerIdentityUrl(stored.url) ==
            _normalizedServerIdentityUrl(validated.url) &&
        _sameStringMap(stored.customHeaders, validated.customHeaders) &&
        stored.allowSelfSignedCertificates ==
            validated.allowSelfSignedCertificates &&
        stored.mtlsCertificateChainPem == validated.mtlsCertificateChainPem &&
        stored.mtlsPrivateKeyPem == validated.mtlsPrivateKeyPem &&
        stored.mtlsPrivateKeyPassword == validated.mtlsPrivateKeyPassword;
  }

  /// Narrow identity used by [saveServerConfigs] to decide whether an edited
  /// config still owns the current session and saved credentials.
  ///
  /// A session belongs to a server account, identified by the config id, the
  /// normalized origin URL, and the mTLS client identity presented to that
  /// origin. Custom-header and self-signed-policy edits change per-request
  /// metadata for the same server and must not sign the user out, matching
  /// pre-hardening behavior. URL and mTLS identity changes still fence.
  bool _hasSameServerSessionOwnershipIdentity(
    ServerConfig stored,
    ServerConfig next,
  ) {
    return stored.id == next.id &&
        _normalizedServerIdentityUrl(stored.url) ==
            _normalizedServerIdentityUrl(next.url) &&
        stored.mtlsCertificateChainPem == next.mtlsCertificateChainPem &&
        stored.mtlsPrivateKeyPem == next.mtlsPrivateKeyPem &&
        stored.mtlsPrivateKeyPassword == next.mtlsPrivateKeyPassword;
  }

  String _normalizedServerIdentityUrl(String value) =>
      openWebUiServerIdentityUrl(value);

  bool _sameStringMap(Map<String, String> left, Map<String, String> right) {
    if (left.length != right.length) return false;
    for (final entry in left.entries) {
      if (!right.containsKey(entry.key) || right[entry.key] != entry.value) {
        return false;
      }
    }
    return true;
  }

  bool _savedCredentialsPayloadMatches(
    String? payload,
    Map<String, String> expected,
  ) {
    if (payload == null || payload.isEmpty) return false;
    final Object? decoded;
    try {
      decoded = jsonDecode(payload);
    } catch (_) {
      return false;
    }
    if (decoded is! Map<String, dynamic>) return false;
    for (final key in const ['serverId', 'username', 'password']) {
      if (decoded[key]?.toString() != expected[key]) return false;
    }
    if ((decoded['authType']?.toString() ?? 'credentials') !=
        (expected['authType'] ?? 'credentials')) {
      return false;
    }
    final expectedSavedAt = expected['savedAt'];
    if (expectedSavedAt != null &&
        expectedSavedAt.isNotEmpty &&
        decoded['savedAt']?.toString() != expectedSavedAt) {
      return false;
    }
    return true;
  }

  /// Atomically snapshots the current config/active owner and stages an
  /// authentication candidate in memory.
  ///
  /// Unlike [getServerConfigs], this operation does not convert a secure-store
  /// read failure into an empty list. Crucially, it does not overwrite the
  /// durable config payload: an app termination before commit therefore leaves
  /// the previous servers and session intact.
  ///
  /// [unchangedSince], a [serverConfigRevision] the caller read, refuses the
  /// stage ([ServerConfigsChangedException]) once anything was saved after
  /// it: the candidate was made from what was saved then. Checked inside the
  /// locks, before anything is staged.
  Future<ServerConfigCandidateSnapshot> stageServerConfigCandidate(
    ServerConfig candidate, {
    int? unchangedSince,
  }) {
    return _authStateLock.synchronized(
      () => _serverConfigsLock.synchronized(() async {
        if (unchangedSince != null &&
            unchangedSince != _serverOwnershipRevision) {
          throw const ServerConfigsChangedException();
        }
        final currentConfigs = List<ServerConfig>.unmodifiable(
          await _getServerConfigsStrictUnlocked(),
        );
        final previousStage = _stagedServerConfigCandidate;
        final rawActiveServerId = _rawStoredActiveServerId();
        final baselineConfigs =
            previousStage?.baselineConfigs ?? currentConfigs;
        final baselineActiveServerId = previousStage != null
            ? previousStage.baselineActiveServerId
            : _effectiveActiveServerId(
                configs: baselineConfigs,
                rawActiveServerId: rawActiveServerId,
              );
        final transactionId = ++_nextServerConfigCandidateTransactionId;
        final stage = (
          transactionId: transactionId,
          candidate: candidate,
          baselineConfigs: baselineConfigs,
          baselineActiveServerId: baselineActiveServerId,
          heldRevision: unchangedSince == null
              ? null
              : _serverOwnershipRevision,
        );
        _stagedServerConfigCandidate = stage;
        return (
          configs: baselineConfigs,
          activeServerId: baselineActiveServerId,
          transactionId: transactionId,
        );
      }),
    );
  }

  /// Whether [config] is a provisional auth candidate that is not part of the
  /// durable baseline and therefore must not yet be exposed as active.
  ///
  /// Matching by id alone is unsafe: a candidate may intentionally replace a
  /// saved server while retaining its id. In that case the durable baseline row
  /// remains publishable until the candidate session commits.
  bool isUncommittedServerConfigCandidate(ServerConfig config) {
    final staged = _stagedServerConfigCandidate;
    if (staged == null || staged.candidate != config) return false;
    return !staged.baselineConfigs.contains(config);
  }

  /// Commits a staged proxy/trusted-header session and publishes it while the
  /// auth/config locks are still held.
  ///
  /// The durable ordering is intentionally crash-safe:
  ///
  /// 1. Remove the previous token.
  /// 2. Preserve prior configs and append the candidate as the active row.
  /// 3. Switch the active id.
  /// 4. Save the validated candidate token.
  ///
  /// A termination during steps 1-3 leaves no token, so startup is
  /// unauthenticated without ever pairing the candidate with the previous
  /// token. A termination after step 4 leaves a complete candidate session.
  /// The candidate JWT itself is never duplicated into ServerConfig.apiKey.
  Future<bool> commitServerConfigCandidateSession({
    required ServerConfig candidate,
    required int transactionId,
    required String token,
    required bool Function() canCommit,
    required FutureOr<void> Function() publish,
    void Function()? onRollbackUncertain,
  }) async {
    var dropped = const <StoredBrowserSignInSession>[];
    final committed = await _authStateLock.synchronized(
      () => _serverConfigsLock.synchronized(() async {
        final staged = _stagedServerConfigCandidate;
        if (!_ownsStagedServerConfigCandidate(
              staged,
              candidate: candidate,
              transactionId: transactionId,
            ) ||
            // Anything saved since a held stage was made declines it.
            (staged!.heldRevision != null &&
                staged.heldRevision != _serverOwnershipRevision) ||
            !canCommit()) {
          return false;
        }

        final committedCandidate = candidate.copyWith(
          apiKey: null,
          isActive: true,
        );
        final committedConfigs = <ServerConfig>[
          for (final config in staged.baselineConfigs)
            if (config.id != candidate.id) config.copyWith(isActive: false),
          committedCandidate,
        ];
        final stored = await _registryForWriteUnlocked();
        _refuseTakenConnection(
          stored,
          stored.mergeServerConfigs(
            committedConfigs,
            selectedEndpoints: _endpointSelection(),
          ),
        );

        late final _RegistrySnapshot previousRegistry;
        String? previousToken;
        String? previousCredentialsPayload;
        var previousCredentialsReadSuppressed = false;
        var persistenceStarted = false;
        final vaultUndo = _VaultUndo();
        try {
          // This strict snapshot occurs inside the auth lock and before the
          // first write. A transient Keychain failure must abort the commit,
          // never masquerade as a missing prior session during rollback.
          previousRegistry = await _snapshotRegistryUnlocked();
          previousToken = await _getAuthTokenStrictUnlocked();
          if (!canCommit()) throw const _StagedAuthAttemptSuperseded();
          previousCredentialsReadSuppressed = _savedCredentialsReadSuppressed;
          previousCredentialsPayload = previousCredentialsReadSuppressed
              ? null
              : await _secureCredentialStorage
                    .getSavedCredentialsPayloadStrict();
          if (!canCommit()) throw const _StagedAuthAttemptSuperseded();

          persistenceStarted = true;
          // The previous account stays signed in: its session moves to its
          // vault before the live slots are handed to the candidate.
          await _stashForeignSessionUnlocked(
            targetAccountId: candidate.id,
            previousActiveId: staged.baselineActiveServerId,
            undo: vaultUndo,
          );
          if (!canCommit()) throw const _StagedAuthAttemptSuperseded();
          // A candidate can keep a saved account's id with its server moved,
          // which moves every account on that server; on the routes in use.
          final selection = _endpointSelection();
          await _dropVaultedSessionsOfMovedAccountsUnlocked(
            current: previousRegistry.registry.projectAll(
              selectedEndpoints: selection,
            ),
            next: previousRegistry.registry
                .mergeServerConfigs(
                  committedConfigs,
                  selectedEndpoints: selection,
                )
                .projectAll(selectedEndpoints: selection),
            undo: vaultUndo,
          );

          // Never allow a crash window where the previous server's token is
          // paired with the newly-active candidate.
          await _deleteAuthTokenUnlocked();
          if (!canCommit()) throw const _StagedAuthAttemptSuperseded();

          // Proxy/trusted-header sessions cannot safely inherit a remembered
          // credential belonging to the previous account or server, nor a
          // browser sign-in session that renewed one.
          await _deleteSavedCredentialsUnlocked();
          await _deleteBrowserSessionUndoablyUnlocked(candidate.id, vaultUndo);
          if (!canCommit()) throw const _StagedAuthAttemptSuperseded();

          await _saveServerConfigsUnlocked(committedConfigs);
          if (!canCommit()) throw const _StagedAuthAttemptSuperseded();

          // The proxy proved this session on the candidate's address.
          await _selectRouteOfUnlocked(committedCandidate);

          await _writeActiveServerIdWithoutConfigSync(candidate.id);
          if (!canCommit()) throw const _StagedAuthAttemptSuperseded();

          await _saveAuthTokenUnlocked(token);
          if (!canCommit()) throw const _StagedAuthAttemptSuperseded();

          // Publication (including any checked non-secret session-fence write)
          // completes before either lock is released. A queued normal config
          // save therefore either won before this transaction (and invalidated
          // its marker) or runs after the authenticated state/config pair has
          // been published.
          _stagedServerConfigCandidate = null;
          try {
            await publish();
            if (!canCommit()) throw const _StagedAuthAttemptSuperseded();
          } catch (_) {
            // Let the outer rollback path retain ownership if synchronous
            // Riverpod publication unexpectedly fails.
            _stagedServerConfigCandidate = staged;
            rethrow;
          }
          dropped = _droppedBrowserSessions(vaultUndo);
          return true;
        } on _StagedAuthAttemptSuperseded catch (commitError) {
          if (persistenceStarted) {
            await _restoreVaultUnlocked(vaultUndo);
            try {
              await _restoreStagedServerConfigSessionUnlocked(
                staged: staged,
                previousRegistry: previousRegistry,
                previousToken: previousToken,
                previousCredentialsPayload: previousCredentialsPayload,
                previousCredentialsReadSuppressed:
                    previousCredentialsReadSuppressed,
              );
            } catch (rollbackError, rollbackStackTrace) {
              await _bestEffortFailClosedServerSessionRestoreUnlocked(
                registry: previousRegistry,
                activeServerId: staged.baselineActiveServerId,
              );
              _notifyRollbackUncertainSafely(onRollbackUncertain);
              Error.throwWithStackTrace(
                ServerConfigSessionRollbackException(
                  commitError: commitError,
                  rollbackError: rollbackError,
                ),
                rollbackStackTrace,
              );
            }
          }
          return false;
        } catch (commitError, commitStackTrace) {
          if (persistenceStarted) {
            await _restoreVaultUnlocked(vaultUndo);
            try {
              if (commitError is ServerConfigSessionRollbackException) {
                await _restoreTokenlessSanitizedServerSessionUnlocked(
                  registry: previousRegistry,
                  activeServerId: staged.baselineActiveServerId,
                );
                _notifyRollbackUncertainSafely(onRollbackUncertain);
              } else {
                await _restoreStagedServerConfigSessionUnlocked(
                  staged: staged,
                  previousRegistry: previousRegistry,
                  previousToken: previousToken,
                  previousCredentialsPayload: previousCredentialsPayload,
                  previousCredentialsReadSuppressed:
                      previousCredentialsReadSuppressed,
                );
              }
            } catch (rollbackError, rollbackStackTrace) {
              await _bestEffortFailClosedServerSessionRestoreUnlocked(
                registry: previousRegistry,
                activeServerId: staged.baselineActiveServerId,
              );
              _notifyRollbackUncertainSafely(onRollbackUncertain);
              Error.throwWithStackTrace(
                ServerConfigSessionRollbackException(
                  commitError: commitError,
                  rollbackError: rollbackError,
                ),
                rollbackStackTrace,
              );
            }
          }
          Error.throwWithStackTrace(commitError, commitStackTrace);
        } finally {
          // A rollback failure must not leave an in-memory publication fence
          // stranded. Durable uncertainty is communicated by the typed error.
          if (_stagedServerConfigCandidate?.transactionId == transactionId) {
            _stagedServerConfigCandidate = null;
          }
        }
      }),
    );
    if (committed) _notifyBrowserSessionsDropped(dropped);
    return committed;
  }

  /// Discards an in-memory candidate if the caller still owns its transaction.
  Future<bool> discardServerConfigCandidate({
    required ServerConfig candidate,
    required int transactionId,
  }) {
    return _authStateLock.synchronized(
      () => _serverConfigsLock.synchronized(() {
        final staged = _stagedServerConfigCandidate;
        if (!_ownsStagedServerConfigCandidate(
          staged,
          candidate: candidate,
          transactionId: transactionId,
        )) {
          return false;
        }
        _stagedServerConfigCandidate = null;
        return true;
      }),
    );
  }

  bool _ownsStagedServerConfigCandidate(
    _StagedServerConfigCandidate? staged, {
    required ServerConfig candidate,
    required int transactionId,
  }) {
    return staged != null &&
        staged.transactionId == transactionId &&
        staged.candidate == candidate;
  }

  Future<void> _restoreStagedServerConfigSessionUnlocked({
    required _StagedServerConfigCandidate staged,
    required _RegistrySnapshot previousRegistry,
    required String? previousToken,
    required String? previousCredentialsPayload,
    required bool previousCredentialsReadSuppressed,
  }) {
    return _restoreServerSessionUnlocked(
      registry: previousRegistry,
      activeServerId: staged.baselineActiveServerId,
      token: previousToken,
      restoreCredentials: true,
      credentialsPayload: previousCredentialsPayload,
      credentialsReadSuppressed: previousCredentialsReadSuppressed,
    );
  }

  Future<void> _restoreServerSessionUnlocked({
    required _RegistrySnapshot registry,
    required String? activeServerId,
    required String? token,
    bool restoreConfigs = true,
    bool restoreActiveServerId = true,
    bool restoreCredentials = false,
    String? credentialsPayload,
    bool credentialsReadSuppressed = false,
    bool tokenAlreadyDeleted = false,
  }) async {
    // Roll back in a crash-safe order. Until the prior config/id pair is fully
    // restored there must be no bearer token that could be sent to whichever
    // origin startup can resolve from a partially-restored snapshot.
    if (!tokenAlreadyDeleted) await _deleteAuthTokenUnlocked();

    Object? ownershipRestoreError;
    StackTrace? ownershipRestoreStackTrace;
    if (restoreActiveServerId) {
      try {
        await _writeActiveServerIdWithoutConfigSync(activeServerId);
      } catch (error, stackTrace) {
        ownershipRestoreError = error;
        ownershipRestoreStackTrace = stackTrace;
      }
    }
    if (restoreConfigs) {
      try {
        await _restoreRegistryUnlocked(registry);
      } catch (error, stackTrace) {
        ownershipRestoreError ??= error;
        ownershipRestoreStackTrace ??= stackTrace;
      }
    }
    if (restoreCredentials) {
      try {
        if (credentialsReadSuppressed) {
          // The transaction began behind a same-process read fence. Never
          // resurrect a Keychain payload that the baseline deliberately made
          // unreadable; delete any candidate written by the failed commit and
          // retain the fence.
          await _deleteSavedCredentialsUnlocked();
        } else {
          await _secureCredentialStorage.restoreSavedCredentialsPayload(
            credentialsPayload,
          );
          _savedCredentialsReadSuppressed = false;
          _cacheManager.write(
            'has_credentials',
            credentialsPayload != null && credentialsPayload.isNotEmpty,
            ttl: _credentialsFlagTtl,
          );
        }
      } catch (error, stackTrace) {
        ownershipRestoreError ??= error;
        ownershipRestoreStackTrace ??= stackTrace;
      }
    }

    // Restoring a bearer token is safe only after both ownership keys are
    // known to be back at their baseline values. Otherwise remain explicitly
    // unauthenticated and let the caller surface recovery UI.
    if (ownershipRestoreError == null && token != null && token.isNotEmpty) {
      await _saveAuthTokenUnlocked(token);
    }
    if (ownershipRestoreError != null) {
      Error.throwWithStackTrace(
        ownershipRestoreError,
        ownershipRestoreStackTrace!,
      );
    }
  }

  /// Fail-closed rollback used only when the durable incomplete-logout fence
  /// cannot be restored. Deleting auth secrets is the first prefix; the
  /// registry is then restored without the proxy cookies its accounts
  /// captured (it never stores a legacy bearer).
  Future<void> _restoreTokenlessSanitizedServerSessionUnlocked({
    required _RegistrySnapshot registry,
    required String? activeServerId,
    bool restoreConfigs = true,
    bool restoreActiveServerId = true,
  }) async {
    Object? firstError;
    StackTrace? firstStackTrace;

    Future<void> attempt(Future<void> Function() operation) async {
      try {
        await operation();
      } catch (error, stackTrace) {
        firstError ??= error;
        firstStackTrace ??= stackTrace;
      }
    }

    // Each fail-closed mutation is independent. A broken Keychain delete must
    // not prevent the password delete or the durable proxy-cookie/legacy
    // bearer scrub.
    await attempt(_deleteAuthTokenUnlocked);
    String? liveSignInOwner;
    try {
      liveSignInOwner = _savedCredentialsServerId(
        await _secureCredentialStorage.getSavedCredentialsPayloadStrict(),
      );
    } catch (_) {}
    await attempt(_deleteSavedCredentialsUnlocked);
    // The browser sign-in session that renewed the saved sign-in renews
    // nothing now. Nothing puts it back, so it is told as dropped.
    final browserSessionOwner = liveSignInOwner ?? activeServerId;
    StoredBrowserSignInSession? droppedBrowserSession;
    if (browserSessionOwner != null) {
      await attempt(() async {
        droppedBrowserSession = await _takeBrowserSessionUnlocked(
          browserSessionOwner,
        );
      });
    }
    final sanitized = (
      registry: registry.registry.withoutCapturedHeaders(),
      readsSuppressed: registry.readsSuppressed,
      selection: registry.selection,
    );
    await attempt(
      () => _restoreServerSessionUnlocked(
        registry: sanitized,
        activeServerId: activeServerId,
        token: null,
        restoreConfigs: restoreConfigs,
        restoreActiveServerId: restoreActiveServerId,
        tokenAlreadyDeleted: true,
      ),
    );
    // If that restore failed, whatever the commit wrote is still there.
    if (restoreConfigs) await attempt(_scrubServerConfigAuthArtifactsUnlocked);
    _sessionRevocationRevision++;
    _notifyBrowserSessionsDropped([?droppedBrowserSession]);
    if (firstError != null) {
      Error.throwWithStackTrace(firstError!, firstStackTrace!);
    }
  }

  /// A baseline rollback can itself fail after the candidate bearer has been
  /// removed. Make one independent best-effort pass to leave a durable,
  /// tokenless owner without remembered credentials or proxy cookies before
  /// surfacing the original typed rollback failure to the caller.
  ///
  /// The original rollback error remains the diagnostic source. Failure of
  /// this safety pass is logged by type only and must not hide that error or
  /// prevent the in-memory uncertainty fence from being published.
  Future<void> _bestEffortFailClosedServerSessionRestoreUnlocked({
    required _RegistrySnapshot registry,
    required String? activeServerId,
  }) async {
    try {
      await _restoreTokenlessSanitizedServerSessionUnlocked(
        registry: registry,
        activeServerId: activeServerId,
      );
    } catch (error, stackTrace) {
      DebugLogger.error(
        'session-rollback-fail-closed-restore-incomplete',
        scope: 'storage/optimized',
        stackTrace: stackTrace,
        data: {'errorType': error.runtimeType.toString()},
      );
    }
  }

  /// The account storage treats as active as reads see it, the way
  /// [_setActiveServerIdUnlocked] decides whose live session a change ends.
  /// A failed read propagates.
  Future<String?> _effectiveActiveServerIdUnlocked() async =>
      _effectiveActiveServerId(
        configs: await _getServerConfigsStrictRetryingUnlocked(),
        rawActiveServerId: _readActiveServerIdState().rawServerId,
      );

  String? _effectiveActiveServerId({
    required List<ServerConfig> configs,
    required String? rawActiveServerId,
  }) {
    if (rawActiveServerId != null &&
        configs.any((config) => config.id == rawActiveServerId)) {
      return rawActiveServerId;
    }
    // Parked, no account is active until one is chosen by id.
    if (isOpenWebUiParked) return null;

    for (final config in configs) {
      if (config.isActive) return config.id;
    }
    return configs.length == 1 ? configs.single.id : null;
  }

  // ---------------------------------------------------------------------------
  // Accounts
  // ---------------------------------------------------------------------------

  Map<String, String> _endpointSelection() {
    final cached = _selectedEndpoints;
    if (cached != null) return cached;
    final selection = <String, String>{};
    final raw = PreferencesStore.getString(PreferenceKeys.openWebUiEndpointHint);
    if (raw != null && raw.isNotEmpty) {
      try {
        final decoded = jsonDecode(raw);
        if (decoded is Map) {
          for (final entry in decoded.entries) {
            if (entry.value is String) {
              selection[entry.key.toString()] = entry.value as String;
            }
          }
        }
      } catch (_) {}
    }
    return _selectedEndpoints = selection;
  }

  /// The route each saved server is currently reached through.
  Map<String, String> get endpointSelection =>
      Map.unmodifiable(_endpointSelection());

  /// Reaches [serverId] through [endpointId] from now on.
  ///
  /// Not an edit: the accounts, their sessions and their data stay exactly
  /// as they are, only the URL, headers and TLS settings their configs carry
  /// change. The ownership revision still moves, so a sign-in validated
  /// against the previous route cannot commit against this one, and a staged
  /// sign-in candidate, whose baseline was read on the previous route, is
  /// dropped for the same reason.
  ///
  /// With [expectedCurrentId], only while the server is still reached
  /// through that route: a check of the routes that began on it must not
  /// replace one a sign-in selected since. With [canCommit], only while it
  /// still allows the change, asked as it is made.
  Future<bool> selectEndpoint(
    String serverId,
    String endpointId, {
    String? expectedCurrentId,
    bool Function()? canCommit,
  }) {
    // Its read can run the migration too.
    return _synchronizedServerConfigsRead(() async {
      final registry = await _registryForWriteUnlocked();
      final server = registry.server(serverId);
      if (server == null || server.endpoint(endpointId) == null) return false;
      final selection = _endpointSelection();
      final current = server.selectedEndpoint(selection[serverId]).id;
      if (current == endpointId ||
          (expectedCurrentId != null && current != expectedCurrentId) ||
          (canCommit != null && !canCommit())) {
        return false;
      }
      selection[serverId] = endpointId;
      _serverOwnershipRevision++;
      _stagedServerConfigCandidate = null;
      _cacheManager.invalidate(_activeServerIdKey);
      _cacheRegistry(registry);
      await _writeEndpointHint();
      return true;
    });
  }

  /// Reaches the server of [config], an account just saved for a sign-in,
  /// through the route [config] was saved to.
  ///
  /// The sign-in was checked on the address it names, and its proxy cookie
  /// is kept for that route. A server already saved with that address among
  /// its others can be using another one, and through it the sign-in would
  /// reach neither the client it was checked with nor its cookie. Taking it
  /// to the route in use instead would send what the user typed for one
  /// address to another without asking.
  Future<void> _selectRouteOfUnlocked(ServerConfig config) async {
    final registry = await _registryForWriteUnlocked();
    final account = registry.account(config.id);
    final server = account == null ? null : registry.server(account.serverId);
    if (server == null) return;
    final selection = _endpointSelection();
    // Not by URL alone: routes can share one, and differ in headers or
    // client certificate.
    final route = server.routeForConnection(
      config,
      selectedEndpointId: selection[server.id],
    );
    if (route.id == server.selectedEndpoint(selection[server.id]).id) return;
    selection[server.id] = route.id;
    _serverOwnershipRevision++;
    _cacheManager.invalidate(_activeServerIdKey);
    _cacheRegistry(registry);
    await _writeEndpointHint();
  }

  /// Remembers the routes in use for the next launch. Only a hint: losing it
  /// costs a cold start one round of probes.
  Future<void> _writeEndpointHint() async {
    try {
      await PreferencesStore.put(
        PreferenceKeys.openWebUiEndpointHint,
        jsonEncode(_endpointSelection()),
      );
    } catch (error) {
      DebugLogger.warning(
        'endpoint-hint-write-failed',
        scope: 'storage/optimized/registry',
        data: {'errorType': error.runtimeType.toString()},
      );
    }
  }

  /// Renames [serverId] in the registry as it is stored when the write
  /// runs: its routes, and the cookies its accounts keep on them, stay as
  /// they are. False when the server is no longer saved.
  Future<bool> renameServer(String serverId, String name) {
    return _authStateLock.synchronized(
      () => _serverConfigsLock.synchronized(() async {
        final stored = (await _registryForWriteUnlocked()).server(serverId);
        if (stored == null) return false;
        if (stored.name != name) {
          await _saveServerUnlocked(
            OpenWebUiServer(
              id: stored.id,
              name: name,
              endpoints: stored.endpoints,
            ),
          );
        }
        return true;
      }),
    );
  }

  /// Saves [server]'s name and routes: added, removed, reordered or edited.
  /// Its browser sign-in settings stay as stored; see [setServerBrowserSignIn].
  ///
  /// Accounts keep their sessions. Adding a route is the user saying this
  /// URL reaches the same server; the caller checks that before saving. A
  /// removed route takes its captured proxy cookies with it, and so does a
  /// route edited to another origin or client identity. The route in use
  /// stays in use, wherever it moves in the order, and a removed route that
  /// was in use gives way to the first remaining one.
  Future<void> saveServer(OpenWebUiServer server) {
    if (server.endpoints.isEmpty) {
      throw ArgumentError('A server needs at least one route.');
    }
    return _authStateLock.synchronized(
      () => _serverConfigsLock.synchronized(() => _saveServerUnlocked(server)),
    );
  }

  /// Applies [edit] to [serverId]'s routes as they are stored when the edit
  /// runs, and saves the result as [saveServer] does.
  ///
  /// For edits made from a list on screen: two started before the first
  /// lands would otherwise each save the list as it was, and the second
  /// would bring back what the first removed.
  ///
  /// [atWrite], when given, is told the registry and the active account as
  /// they stand under the write's locks, right before [edit] runs: what a
  /// check [edit] makes judges the write by.
  Future<void> editServerEndpoints(
    String serverId,
    List<OpenWebUiEndpoint> Function(List<OpenWebUiEndpoint> endpoints) edit, {
    StoredAtWrite? atWrite,
  }) {
    return _authStateLock.synchronized(
      () => _serverConfigsLock.synchronized(
        () => _editServerEndpointsUnlocked(serverId, edit, atWrite: atWrite),
      ),
    );
  }

  /// Applies [edit] as [editServerEndpoints] does, and in the same write
  /// keeps the session headers a proxy sign-in captured for [accountId] on
  /// [routeId], a route the edit saves.
  ///
  /// A route behind a proxy is refused without its cookie, so the two are
  /// saved together or not at all. Returns false, saving neither, once a
  /// sign-out has revoked cookies since [sessionRevision] was read (see
  /// [sessionRevocationRevision]), or when [accountId] is not an account of
  /// the server.
  Future<bool> editServerEndpointsWithSession(
    String serverId,
    List<OpenWebUiEndpoint> Function(List<OpenWebUiEndpoint> endpoints) edit, {
    required String accountId,
    required String routeId,
    required Map<String, String> headers,
    required int sessionRevision,
    StoredAtWrite? atWrite,
  }) {
    return _authStateLock.synchronized(
      () => _serverConfigsLock.synchronized(() async {
        if (sessionRevision != _sessionRevocationRevision) {
          DebugLogger.info(
            'endpoint-cookie-dropped-after-sign-out',
            scope: 'storage/optimized/registry',
          );
          return false;
        }
        final account = (await _registryForWriteUnlocked()).account(
          accountId,
        );
        if (account == null || account.serverId != serverId) return false;
        await _editServerEndpointsUnlocked(
          serverId,
          edit,
          atWrite: atWrite,
          session: (
            accountId: accountId,
            routeId: routeId,
            headers: {
              for (final entry in headers.entries)
                if (isCapturedSessionHeader(entry.key)) entry.key: entry.value,
            },
          ),
        );
        return true;
      }),
    );
  }

  Future<void> _editServerEndpointsUnlocked(
    String serverId,
    List<OpenWebUiEndpoint> Function(List<OpenWebUiEndpoint> endpoints) edit, {
    _RouteSession? session,
    StoredAtWrite? atWrite,
  }) async {
    final registry = await _registryForWriteUnlocked();
    final stored = registry.server(serverId);
    if (stored == null) {
      throw StateError('That server is no longer saved.');
    }
    if (atWrite != null) {
      atWrite(registry, await _effectiveActiveServerIdUnlocked());
    }
    // [edit] runs right before the write, nothing awaited between: a check
    // it makes (and throws on) holds for what is written.
    final endpoints = edit(stored.endpoints);
    if (endpoints.isEmpty) {
      throw ArgumentError('A server needs at least one route.');
    }
    // Already as this edit leaves it (a save tried again after its answer
    // was lost): nothing is written, so a write that fails cannot undo it.
    // Not while reads are fenced: only a write that lands lifts the fence.
    if (!_serverConfigsReadSuppressed &&
        const ListEquality<OpenWebUiEndpoint>().equals(
          endpoints,
          stored.endpoints,
        ) &&
        (session == null ||
            const MapEquality<String, String>().equals(
              registry
                  .account(session.accountId)
                  ?.capturedHeaders[session.routeId],
              session.headers,
            ))) {
      return;
    }
    await _saveServerUnlocked(
      stored.withEndpoints(endpoints),
      session: session,
      registry: registry,
    );
  }

  /// Saves [server], keeping [session]'s headers on its route when given.
  ///
  /// Throws [ServerConnectionTaken], saving nothing, when a route it adds,
  /// or changes how it is reached, has another saved server's connection.
  /// Routes it leaves as they are never count, so a rename, reorder or
  /// removal still saves.
  Future<void> _saveServerUnlocked(
    OpenWebUiServer server, {
    _RouteSession? session,
    OpenWebUiRegistry? registry,
  }) async {
    registry ??= await _registryForWriteUnlocked();
    final stored = registry.server(server.id);
    if (stored == null) {
      throw StateError('That server is no longer saved.');
    }
    final routes = {for (final endpoint in server.endpoints) endpoint.id};
    // An edited route keeps its id. Its cookies were issued to the old
    // host, for every account on the server: they must not follow it to
    // a new one.
    final keepsCookies = {
      for (final endpoint in server.endpoints)
        if (stored.endpoint(endpoint.id) case final before?
            when before.sameSessionOwner(endpoint))
          endpoint.id,
    };
    final next = OpenWebUiRegistry(
      servers: [
        for (final existing in registry.servers)
          // Its browser sign-in settings change only through
          // [setServerBrowserSignIn], which ends the sessions issued under
          // the old ones.
          existing.id == server.id
              ? OpenWebUiServer(
                  id: server.id,
                  name: server.name,
                  endpoints: server.endpoints,
                  browserSignIn: stored.browserSignIn,
                )
              : existing,
      ],
      accounts: [
        for (final account in registry.accounts)
          account.serverId == server.id
              ? account.copyWith(
                  capturedHeaders: {
                    for (final entry in account.capturedHeaders.entries)
                      if (keepsCookies.contains(entry.key))
                        entry.key: entry.value,
                    if (session != null &&
                        session.accountId == account.id &&
                        routes.contains(session.routeId))
                      session.routeId: session.headers,
                  },
                )
              : account,
      ],
    );
    final selection = _endpointSelection();
    final previous = selection[server.id];
    // With nothing selected the first route is used, so a reorder would
    // move the client at once, cutting off a reply the route resolver
    // waits for. Pin the route in use instead; the resolver's check
    // after the edit moves it when it should.
    final inUse = stored.selectedEndpoint(previous).id;
    if (routes.contains(inUse)) {
      selection[server.id] = inUse;
    } else {
      selection.remove(server.id);
    }
    try {
      await _saveRegistryUnlocked(next);
    } catch (_) {
      // The stored routes are unchanged; so is the one in use.
      if (previous == null) {
        selection.remove(server.id);
      } else {
        selection[server.id] = previous;
      }
      rethrow;
    }
    _stagedServerConfigCandidate = null;
    await _writeEndpointHint();
  }

  /// Counts the sign-outs that revoked captured proxy cookies.
  ///
  /// A cookie captured to check an address is saved after the check, which
  /// can outlast a sign-out. Read this before capturing it and pass it to
  /// [saveEndpointSessionHeaders], which then refuses a cookie captured
  /// before a sign-out finished. It moves when the sign-out ends, so a read
  /// while one is still running sees it move too.
  int get sessionRevocationRevision => _sessionRevocationRevision;

  /// Moves with every write of the saved servers and accounts (not the
  /// binding of an account's user), as the write is made: a caller that
  /// read it before some work can tell whether anything was saved since.
  int get serverConfigRevision => _serverOwnershipRevision;

  /// Keeps the session headers a proxy sign-in captured for [accountId] on
  /// [route], one of its server's routes as just saved. Returns whether it
  /// kept them.
  ///
  /// It keeps nothing once a sign-out has revoked cookies since
  /// [sessionRevision] was read (see [sessionRevocationRevision]), or once
  /// the route stored under [route]'s id no longer reaches the origin and
  /// client identity the cookie was issued for: another save of the same
  /// address moved it, and the cookie must not follow it there.
  Future<bool> saveEndpointSessionHeaders({
    required String accountId,
    required OpenWebUiEndpoint route,
    required Map<String, String> headers,
    required int sessionRevision,
  }) {
    return _authStateLock.synchronized(
      () => _serverConfigsLock.synchronized(() async {
        if (sessionRevision != _sessionRevocationRevision) {
          DebugLogger.info(
            'endpoint-cookie-dropped-after-sign-out',
            scope: 'storage/optimized/registry',
          );
          return false;
        }
        final registry = await _registryForWriteUnlocked();
        final account = registry.account(accountId);
        final stored = account == null
            ? null
            : registry.server(account.serverId)?.endpoint(route.id);
        if (account == null || stored == null) return false;
        if (!stored.sameSessionOwner(route)) {
          DebugLogger.info(
            'endpoint-cookie-dropped-after-address-moved',
            scope: 'storage/optimized/registry',
          );
          return false;
        }
        final captured = {
          for (final entry in headers.entries)
            if (isCapturedSessionHeader(entry.key)) entry.key: entry.value,
        };
        await _saveRegistryUnlocked(
          registry.withAccount(
            account.copyWith(
              capturedHeaders: {
                ...account.capturedHeaders,
                route.id: captured,
              },
            ),
          ),
        );
        return true;
      }),
    );
  }

  /// Keeps the session headers a proxy sign-in captured in [config] -- the
  /// connection of the account [config] names, with the cookie -- for that
  /// account on the route [config] reaches its server through.
  ///
  /// Only those headers are written, into the registry as it is stored when
  /// the write runs: nothing else of [config], a snapshot taken before the
  /// sign-in was proved, goes back over what was saved since. Returns
  /// whether they were kept: not once [canCommit] fails -- asked with the
  /// storage locks held, after every read and right before the write, so a
  /// sign-out or a cancellation queued ahead of it has finished and is seen
  /// -- nor when the account is gone, is not the active one any more, or
  /// its route no longer carries [config]'s connection (another save moved
  /// it).
  Future<bool> saveCapturedSessionHeaders(
    ServerConfig config, {
    required bool Function() canCommit,
  }) {
    return _authStateLock.synchronized(
      () => _serverConfigsLock.synchronized(() async {
        if (!canCommit()) return false;
        final registry = await _registryForWriteUnlocked();
        final account = registry.account(config.id);
        final server = account == null
            ? null
            : registry.server(account.serverId);
        if (account == null || server == null) return false;
        final route = server.routeForConnection(
          config,
          selectedEndpointId: _endpointSelection()[server.id],
        );
        if (!route.carries(config)) return false;
        final captured = {
          for (final entry in config.customHeaders.entries)
            if (isCapturedSessionHeader(entry.key)) entry.key: entry.value,
        };
        if (captured.isEmpty) return false;
        // Only while the account it was captured for is the one in charge:
        // a switch since, even between two signed-out accounts, keeps it.
        final activeId = _effectiveActiveServerId(
          configs: await _getServerConfigsStrictUnlocked(),
          rawActiveServerId: _rawStoredActiveServerId(),
        );
        if (activeId != config.id) return false;
        // Nothing awaited since the reads: what is checked is what the write
        // goes over.
        if (!canCommit()) return false;
        await _saveRegistryUnlocked(
          registry.withAccount(
            account.copyWith(
              capturedHeaders: {...account.capturedHeaders, route.id: captured},
            ),
          ),
        );
        return true;
      }),
    );
  }

  /// The saved servers and accounts. Strict: a Keychain failure propagates
  /// rather than reading as "nothing saved".
  Future<OpenWebUiRegistry> getOpenWebUiRegistryStrict() =>
      _synchronizedServerConfigsRead(
        () => _retrySecureStorageRead(
          _getRegistryStrictUnlocked,
          scope: 'storage/optimized/registry',
        ),
      );

  /// Records that [accountId] is [userId]'s account, once a sign-in to it
  /// has been proved. Not an ownership change; see [_saveRegistryUnlocked].
  Future<void> bindAccountUser(String accountId, String userId) {
    final normalized = userId.trim();
    if (normalized.isEmpty) return Future<void>.value();
    // Its read can run the migration too.
    return _synchronizedServerConfigsRead(() async {
      final registry = await _registryForWriteUnlocked();
      final account = registry.account(accountId);
      if (account == null || account.userId == normalized) return;
      await _saveRegistryUnlocked(
        registry.withAccount(account.copyWith(userId: normalized)),
        authorizeReads: !_serverConfigsReadSuppressed,
        ownershipChanged: false,
      );
    });
  }

  /// The token vaulted for [accountId], an account that is not active, so it
  /// can be revoked on the server when signing out of that account.
  Future<String?> vaultedTokenFor(String accountId) =>
      _authStateLock.synchronized(
        () => _retrySecureStorageRead(
          () => _secureCredentialStorage.getServerToken(accountId),
          scope: 'storage/optimized/token-vault-read',
        ),
      );

  /// The tokens kept in the vault for [accountIds] (every account when
  /// null), each with the config of the server it was kept for.
  ///
  /// Read together, under the locks a server edit takes: an edit that moves
  /// an account drops its token, which must never go to where the edit
  /// points.
  Future<List<({ServerConfig config, String token})>> vaultedSessions({
    Set<String>? accountIds,
  }) {
    return _authStateLock.synchronized(
      () => _serverConfigsLock.synchronized(() async {
        final registry = await _retrySecureStorageRead(
          _getRegistryStrictUnlocked,
          scope: 'storage/optimized/registry',
        );
        final sessions = <({ServerConfig config, String token})>[];
        for (final account in registry.accounts) {
          if (accountIds != null && !accountIds.contains(account.id)) continue;
          final config = registry.project(account.id);
          if (config == null) continue;
          final token = await _retrySecureStorageRead(
            () => _secureCredentialStorage.getServerToken(account.id),
            scope: 'storage/optimized/token-vault-read',
          );
          if (token != null && token.isNotEmpty) {
            sessions.add((config: config, token: token));
          }
        }
        return sessions;
      }),
    );
  }

  /// Ids of accounts holding a session somewhere: the active one when its
  /// live slots do, and every account with something vaulted.
  Future<Set<String>> accountIdsWithSession() {
    return _authStateLock.synchronized(
      () => _serverConfigsLock.synchronized(() async {
        final configs = await _getServerConfigsStrictUnlocked(
          bypassReadSuppression: true,
        );
        final active = _effectiveActiveServerId(
          configs: configs,
          rawActiveServerId: _rawStoredActiveServerId(
            bypassReadSuppression: true,
          ),
        );
        return _accountIdsWithSessionUnlocked(active);
      }),
    );
  }

  /// [accountIdsWithSession], with [active] the account the live slots
  /// belong to.
  Future<Set<String>> _accountIdsWithSessionUnlocked(String? active) async {
    final ids = await _secureCredentialStorage.vaultedServerIds();
    if (active != null) {
      final token = _authTokenReadSuppressed
          ? null
          : await _getAuthTokenStrictUnlocked(bypassReadSuppression: true);
      final credentials = _savedCredentialsReadSuppressed
          ? null
          : await _secureCredentialStorage.getSavedCredentialsPayloadStrict();
      if (token?.isNotEmpty ?? false) ids.add(active);
      // A saved sign-in names its own account. From before accounts
      // existed, that can be another one than the active.
      if (credentials?.isNotEmpty ?? false) {
        ids.add(_savedCredentialsServerId(credentials) ?? active);
      }
    }
    return ids;
  }

  // ---------------------------------------------------------------------------
  // Browser sign-in
  // ---------------------------------------------------------------------------

  /// [session] when it was issued under the browser sign-in settings that
  /// [accountId]'s server has in [registry]; else null.
  BrowserSignInSession? _browserSessionForAccount(
    OpenWebUiRegistry registry,
    String accountId,
    BrowserSignInSession session,
  ) {
    final account = registry.account(accountId);
    final server = account == null ? null : registry.server(account.serverId);
    if (account != null &&
        session.matches(
          serverId: account.serverId,
          config: server?.browserSignIn,
        )) {
      return session;
    }
    DebugLogger.warning(
      'browser-session-not-for-server',
      scope: 'storage/optimized/browser-sign-in',
    );
    return null;
  }

  /// The browser sign-in settings of the server [config]'s account is on.
  /// An account not saved yet gets those of the server it joins when saved:
  /// one with an address that carries [config]. Null when that server has
  /// none, or no server does. Strict: a failed read throws.
  Future<BrowserSignInConfig?> browserSignInConfigFor(ServerConfig config) =>
      _synchronizedServerConfigsRead(() async {
        final registry = await _retrySecureStorageRead(
          _getRegistryStrictUnlocked,
          scope: 'storage/optimized/registry',
        );
        final account = registry.account(config.id);
        if (account != null) {
          return registry.server(account.serverId)?.browserSignIn;
        }
        for (final server in registry.servers) {
          if (server.endpoints.any((endpoint) => endpoint.carries(config))) {
            return server.browserSignIn;
          }
        }
        return null;
      });

  /// Sets [serverId]'s browser sign-in settings, or removes them when
  /// [config] is null.
  ///
  /// Every account and route of the server shares them. A change of
  /// provider, client or issuer, or a removal, ends the browser sign-in
  /// sessions of every account on the server that the new settings don't
  /// still describe: their refresh tokens were issued under the old settings
  /// and cannot renew under the new. Their saved sign-ins stay until those
  /// expire. The sessions ended are returned for the caller to revoke at the
  /// identity provider. Settings equal to the stored ones change nothing.
  ///
  /// Throws only when the settings could not be saved. A session that could
  /// not be ended once they were is left to the sweep.
  Future<List<StoredBrowserSignInSession>> setServerBrowserSignIn(
    String serverId,
    BrowserSignInConfig? config,
  ) {
    return _authStateLock.synchronized(
      () => _serverConfigsLock.synchronized(() async {
        final registry = await _registryForWriteUnlocked();
        final server = registry.server(serverId);
        if (server == null) {
          throw StateError('That server is no longer saved.');
        }
        if (server.browserSignIn == config) {
          return const <StoredBrowserSignInSession>[];
        }
        await _saveRegistryUnlocked(
          OpenWebUiRegistry(
            servers: [
              for (final existing in registry.servers)
                existing.id == serverId
                    ? OpenWebUiServer(
                        id: existing.id,
                        name: existing.name,
                        endpoints: existing.endpoints,
                        browserSignIn: config,
                      )
                    : existing,
            ],
            accounts: registry.accounts,
          ),
          authorizeReads: !_serverConfigsReadSuppressed,
          // No route, client identity or session moves.
          ownershipChanged: false,
        );

        // Saved: from here on, ending the sessions is best effort. One that
        // stays is no longer renewable under these settings, and the sweep
        // ([sweepOrphanBrowserSignInSessions]) takes it next time.
        final ended = <StoredBrowserSignInSession>[];
        for (final account in registry.accountsOn(serverId)) {
          BrowserSignInSession? session;
          try {
            session = BrowserSignInSession.tryDecode(
              await _retrySecureStorageRead(
                () => _secureCredentialStorage.getBrowserSignInSession(
                  account.id,
                ),
                scope: 'storage/optimized/browser-sign-in',
              ),
            );
          } catch (_) {
            // The new settings may still renew it: left to the sweep, and a
            // renewal checks it against them first. With none, it is read
            // only to revoke it, and deleted all the same.
            if (config != null) continue;
          }
          // The same settings put another way, as the issuer they found
          // typed in, can still renew it.
          if (session != null &&
              session.matches(serverId: account.serverId, config: config)) {
            continue;
          }
          try {
            await _retrySecureStorageWrite(
              () => _secureCredentialStorage.deleteBrowserSignInSession(
                account.id,
              ),
              scope: 'storage/optimized/browser-sign-in',
            );
          } catch (error) {
            DebugLogger.warning(
              'browser-session-end-failed',
              scope: 'storage/optimized/browser-sign-in',
              data: {'errorType': error.runtimeType.toString()},
            );
            continue;
          }
          if (session != null) {
            ended.add((accountId: account.id, session: session));
          }
        }
        return ended;
      }),
    );
  }

  /// [accountId]'s browser sign-in session: null when it has none, or holds
  /// one this build cannot read, which could not renew it either. Strict: a
  /// failed read throws.
  Future<BrowserSignInSession?> browserSignInSessionFor(String accountId) =>
      _authStateLock.synchronized(() => _readBrowserSessionUnlocked(accountId));

  Future<BrowserSignInSession?> _readBrowserSessionUnlocked(
    String accountId,
  ) async => BrowserSignInSession.tryDecode(
    await _retrySecureStorageRead(
      () => _secureCredentialStorage.getBrowserSignInSession(accountId),
      scope: 'storage/optimized/browser-sign-in',
    ),
  );

  /// Replaces [accountId]'s browser sign-in session with [next] only while
  /// it is still [expected]; returns whether it did.
  ///
  /// A renewal saves the refresh token the identity provider rotated before
  /// it uses it, and must not write over a session that a sign-in, sign-out
  /// or other renewal has replaced or ended since it read [expected].
  Future<bool> replaceBrowserSignInSessionIfCurrent(
    String accountId, {
    required BrowserSignInSession expected,
    required BrowserSignInSession next,
  }) {
    return _authStateLock.synchronized(() async {
      if (await _readBrowserSessionUnlocked(accountId) != expected) {
        return false;
      }
      await _retrySecureStorageWrite(
        () => _secureCredentialStorage.saveBrowserSignInSession(
          accountId,
          next.encode(),
        ),
        scope: 'storage/optimized/browser-sign-in',
      );
      return true;
    });
  }

  /// Deletes [accountId]'s browser sign-in session only while it is still
  /// [expected], as [replaceBrowserSignInSessionIfCurrent] replaces it;
  /// returns whether it did.
  Future<bool> deleteBrowserSignInSessionIfCurrent(
    String accountId, {
    required BrowserSignInSession expected,
  }) {
    return _authStateLock.synchronized(() async {
      if (await _readBrowserSessionUnlocked(accountId) != expected) {
        return false;
      }
      await _secureCredentialStorage.deleteBrowserSignInSession(accountId);
      return true;
    });
  }

  /// Every stored browser sign-in session, the active account's and the
  /// others' alike, for a sign-out of every account to revoke: read before
  /// the sign-out deletes them. One this build cannot read is skipped.
  Future<List<StoredBrowserSignInSession>>
  browserSignInSessionsForRevocation() {
    return _authStateLock.synchronized(() async {
      final stored = await _retrySecureStorageRead(
        _secureCredentialStorage.browserSignInSessions,
        scope: 'storage/optimized/browser-sign-in',
      );
      return [
        for (final MapEntry(key: accountId, value: payload) in stored.entries)
          if (BrowserSignInSession.tryDecode(payload) case final session?)
            (accountId: accountId, session: session),
      ];
    });
  }

  /// Deletes the browser sign-in sessions nothing can renew any more: one
  /// whose account is gone, one this build cannot read, one its server's
  /// browser sign-in settings no longer describe, and one whose account's
  /// saved sign-in -- live for the account the live slots belong to, in the
  /// vault for the others -- is not a browser sign-in.
  ///
  /// Every operation that ends a saved sign-in ends its session too; this
  /// catches what one interrupted part-way left behind. Run once per
  /// process, at startup. Returns the readable sessions it deleted, for the
  /// caller to revoke.
  Future<List<StoredBrowserSignInSession>> sweepOrphanBrowserSignInSessions() {
    return _authStateLock.synchronized(
      () => _serverConfigsLock.synchronized(() async {
        final stored = await _retrySecureStorageRead(
          _secureCredentialStorage.browserSignInSessions,
          scope: 'storage/optimized/browser-sign-in',
        );
        if (stored.isEmpty) return const <StoredBrowserSignInSession>[];
        // After a wipe whose delete failed, what it meant to leave.
        final registry =
            _registryLeftByWipe ??
            await _retrySecureStorageRead<OpenWebUiRegistry>(
              () => _getRegistryStrictUnlocked(bypassReadSuppression: true),
              scope: 'storage/optimized/registry',
            );
        final activeId = _effectiveActiveServerId(
          configs: registry.projectAll(selectedEndpoints: _endpointSelection()),
          rawActiveServerId: _rawStoredActiveServerId(
            bypassReadSuppression: true,
          ),
        );
        final live = _savedCredentialsReadSuppressed
            ? null
            : await _retrySecureStorageRead(
                _secureCredentialStorage.getSavedCredentialsPayloadStrict,
                scope: 'storage/optimized/browser-sign-in',
              );
        final liveOwner = live == null || live.isEmpty
            ? null
            : _savedCredentialsServerId(live) ?? activeId;

        // Every read first: one that fails then deletes nothing, so no
        // session leaves the device without being returned for revocation.
        final doomed = <String, BrowserSignInSession?>{};
        for (final MapEntry(key: accountId, value: payload) in stored.entries) {
          final session = BrowserSignInSession.tryDecode(payload);
          final account = registry.account(accountId);
          if (session != null &&
              account != null &&
              session.matches(
                serverId: account.serverId,
                config: registry.server(account.serverId)?.browserSignIn,
              )) {
            final credentials = liveOwner == accountId
                ? live
                : await _retrySecureStorageRead(
                    () => _secureCredentialStorage.getServerCredentialsPayload(
                      accountId,
                    ),
                    scope: 'storage/optimized/browser-sign-in',
                  );
            if (_savedCredentialsAuthType(credentials) ==
                AuthTypes.ssoBrowser) {
              continue;
            }
          }
          doomed[accountId] = session;
        }
        final swept = <StoredBrowserSignInSession>[];
        for (final MapEntry(key: accountId, value: session) in doomed.entries) {
          try {
            await _secureCredentialStorage.deleteBrowserSignInSession(
              accountId,
            );
          } catch (error, stackTrace) {
            // Left for the next sweep; the ones deleted are still returned.
            DebugLogger.error(
              'browser-session-sweep-delete-failed',
              scope: 'storage/optimized/browser-sign-in',
              error: error,
              stackTrace: stackTrace,
            );
            continue;
          }
          if (session != null) {
            swept.add((accountId: accountId, session: session));
          }
        }
        if (swept.isNotEmpty) {
          DebugLogger.info(
            'browser-sessions-swept',
            scope: 'storage/optimized/browser-sign-in',
            data: {'count': swept.length},
          );
        }
        return swept;
      }),
    );
  }

  /// The auth type of a saved sign-in payload; null when there is none.
  String? _savedCredentialsAuthType(String? payload) {
    if (payload == null || payload.isEmpty) return null;
    try {
      final decoded = jsonDecode(payload);
      if (decoded is Map<String, dynamic>) {
        return decoded['authType']?.toString() ?? AuthTypes.credentials;
      }
    } catch (_) {
      return null;
    }
    return null;
  }

  /// Forgets [accountId]: its live or vaulted session and saved sign-in, its
  /// record, and its server once no account is left on it.
  ///
  /// When it is the active account, [thenActivate] becomes active and takes
  /// up its vaulted session; without one the active id is cleared. Returns
  /// whether the newly active account has a session to restore. Purging the
  /// account's local data is the caller's job, after this returns.
  Future<bool> removeAccount(String accountId, {String? thenActivate}) async =>
      await _removeAccount(accountId, thenActivate: thenActivate) ?? false;

  /// Forgets [accountId] as [removeAccount] does, unless it is the active
  /// account: then it changes nothing and returns false.
  ///
  /// Deciding that under the same locks as the removal is what keeps a
  /// switch to it from landing in between, after which its live session
  /// would be deleted with nobody told.
  Future<bool> removeInactiveAccount(String accountId) async =>
      await _removeAccount(accountId, onlyIfInactive: true) != null;

  /// Forgets [accountId] as [removeAccount] does, handing over to
  /// [thenActivate], only while it is the active account and has never
  /// signed in: no user proven for it, and no live, saved or vaulted
  /// session. Otherwise it changes nothing and returns null.
  ///
  /// Deciding that under the same locks as the removal, which a sign-in
  /// commits under too, is what keeps a sign-in from landing in between,
  /// after which its session would be deleted with the account. Returns
  /// whether [thenActivate] has a session to restore.
  Future<bool?> removePendingAccount(
    String accountId, {
    required String thenActivate,
  }) => _removeAccount(
    accountId,
    thenActivate: thenActivate,
    onlyIfPending: true,
  );

  /// Null when [onlyIfInactive] or [onlyIfPending] declined.
  Future<bool?> _removeAccount(
    String accountId, {
    String? thenActivate,
    bool onlyIfInactive = false,
    bool onlyIfPending = false,
  }) {
    return _authStateLock.synchronized(
      () => _serverConfigsLock.synchronized(() async {
        final configs = await _getServerConfigsStrictUnlocked(
          bypassReadSuppression: true,
        );
        final rawActive = _rawStoredActiveServerId(bypassReadSuppression: true);
        final wasActive =
            _effectiveActiveServerId(
              configs: configs,
              rawActiveServerId: rawActive,
            ) ==
            accountId;
        if (wasActive && onlyIfInactive) return null;
        if (onlyIfPending) {
          if (!wasActive) return null;
          // The account to hand over to must be another one, and may have
          // been removed meanwhile.
          if (thenActivate == accountId ||
              !configs.any((config) => config.id == thenActivate)) {
            return null;
          }
          final registry = await _getRegistryStrictUnlocked(
            bypassReadSuppression: true,
          );
          if (registry.account(accountId)?.userId != null) return null;
          final withSession = await _accountIdsWithSessionUnlocked(accountId);
          if (withSession.contains(accountId)) return null;
        }
        // One removed since the caller chose it is none: an active id that
        // named it would name no account.
        final next =
            thenActivate != null &&
                thenActivate != accountId &&
                configs.any((config) => config.id == thenActivate)
            ? thenActivate
            : null;
        // Read before anything changes: once this account is gone, a read
        // that fails could not be retried from it. So is what a failure
        // part-way puts back.
        var nextSession = wasActive && next != null
            ? await _readVaultedSessionUnlocked(next)
            : null;
        final previousRegistry = await _snapshotRegistryUnlocked();
        final previousToken = wasActive && !_authTokenReadSuppressed
            ? await _retrySecureStorageRead(
                () => _getAuthTokenStrictUnlocked(bypassReadSuppression: true),
                scope: 'storage/optimized/removal-undo',
              )
            : null;
        final previousCredentialsReadSuppressed =
            _savedCredentialsReadSuppressed;
        final previousCredentialsPayload = previousCredentialsReadSuppressed
            ? null
            : await _retrySecureStorageRead(
                _secureCredentialStorage.getSavedCredentialsPayloadStrict,
                scope: 'storage/optimized/removal-undo',
              );
        final vaultUndo = _VaultUndo();
        if (next != null && nextSession != null) {
          // Taken up below, and filed to first when the live sign-in is its.
          vaultUndo.tokens[next] = nextSession.token;
          vaultUndo.credentials[next] = nextSession.credentials;
        }

        var liveCredentialsChanged = false;
        var registryWritten = false;
        var activeIdWritten = false;
        try {
          if (wasActive) {
            final filed = await _fileForeignSavedCredentialsUnlocked(
              accountId,
              configs,
              undo: vaultUndo,
            );
            if (nextSession != null && filed?.owner == next) {
              // Filed under the account taking over, which takes it up.
              nextSession = (
                token: nextSession.token,
                credentials: filed!.credentials,
              );
            }
            liveCredentialsChanged = true;
            await _deleteAuthTokenUnlocked();
            await _deleteSavedCredentialsUnlocked();
          } else if (_savedCredentialsServerId(previousCredentialsPayload) ==
              accountId) {
            // From before accounts existed: this account's sign-in, live
            // while another is active. It goes with the account.
            liveCredentialsChanged = true;
            await _deleteSavedCredentialsUnlocked();
          }
          await _deleteVaultedSessionUndoablyUnlocked(accountId, vaultUndo);
          _stagedServerConfigCandidate = null;

          final remaining = [
            for (final config in configs)
              if (config.id != accountId)
                config.copyWith(
                  // Removing an inactive account leaves the active one active.
                  isActive: wasActive ? config.id == next : config.isActive,
                ),
          ];
          if (remaining.length != configs.length || wasActive) {
            registryWritten = true;
            await _saveServerConfigsUnlocked(remaining);
          }
          if (!wasActive) return false;
          activeIdWritten = true;
          await _writeActiveServerIdWithoutConfigSync(next);
          if (next == null) return false;
          return await _adoptVaultedSessionUnlocked(next, vaulted: nextSession);
        } catch (error, stackTrace) {
          // Nothing of the removal stays: the account keeps its record, its
          // sessions and, when it was active, the live slots.
          await _restoreVaultUnlocked(vaultUndo);
          try {
            await _restoreServerSessionUnlocked(
              registry: previousRegistry,
              activeServerId: rawActive,
              token: previousToken,
              restoreConfigs: registryWritten,
              restoreActiveServerId: activeIdWritten,
              restoreCredentials: liveCredentialsChanged,
              credentialsPayload: previousCredentialsPayload,
              credentialsReadSuppressed: previousCredentialsReadSuppressed,
              // An inactive account's removal leaves the live token alone.
              tokenAlreadyDeleted: !wasActive,
            );
          } catch (rollbackError, rollbackStackTrace) {
            await _bestEffortFailClosedServerSessionRestoreUnlocked(
              registry: previousRegistry,
              activeServerId: rawActive,
            );
            Error.throwWithStackTrace(
              ServerConfigSessionRollbackException(
                commitError: error,
                rollbackError: rollbackError,
              ),
              rollbackStackTrace,
            );
          }
          Error.throwWithStackTrace(error, stackTrace);
        }
      }),
    );
  }

  /// Hands the active account's live session to [targetAccountId], an
  /// existing account of the same user on the same server, and removes the
  /// active account.
  ///
  /// Signing in again as someone who already has an account here should land
  /// in that account, with its local data, rather than in a duplicate. The
  /// live token and saved sign-in stay where they are; only the account they
  /// belong to changes, so any older session vaulted for the target is
  /// superseded and dropped.
  ///
  /// Returns whether it merged. It declines -- changing nothing -- unless
  /// [expectedSourceAccountId] is still active and the target is another
  /// account on its server; a failure part-way puts back what it changed.
  /// When that cannot be put back either, the live session is ended and a
  /// [ServerConfigSessionRollbackException] thrown.
  Future<bool> mergeActiveAccountInto(
    String targetAccountId, {
    required String expectedSourceAccountId,
    String? expectedToken,
  }) async {
    var dropped = const <StoredBrowserSignInSession>[];
    final merged = await _authStateLock.synchronized(
      () => _serverConfigsLock.synchronized(() async {
        // The session checked to be the target's user, and no newer one
        // committed since: a merge moves the live session to the target. A
        // token read that fails is not a changed token, so it propagates;
        // one fenced off by a sign-out is none, and the merge declines.
        if (expectedToken != null &&
            await _retrySecureStorageRead(
                  _getAuthTokenStrictUnlocked,
                  scope: 'storage/optimized/token-compare-merge',
                ) !=
                expectedToken) {
          return false;
        }
        final previousRegistry = await _snapshotRegistryUnlocked();
        final registry = previousRegistry.registry;
        final rawActiveId = _rawStoredActiveServerId(
          bypassReadSuppression: true,
        );
        final activeId = _effectiveActiveServerId(
          configs: registry.projectAll(
            selectedEndpoints: _endpointSelection(),
          ),
          rawActiveServerId: rawActiveId,
        );
        if (activeId != expectedSourceAccountId) return false;
        final source = activeId == null ? null : registry.account(activeId);
        final target = registry.account(targetAccountId);
        if (source == null ||
            target == null ||
            source.id == target.id ||
            source.serverId != target.serverId) {
          return false;
        }

        final vaultUndo = _VaultUndo();
        String? rewrittenCredentialsFrom;
        var registryWritten = false;
        try {
          await _deleteVaultedSessionUndoablyUnlocked(target.id, vaultUndo);
          // The source goes, and what was kept aside under its id with it,
          // as when an account is removed: left, nothing would reach it.
          await _deleteVaultedSessionUndoablyUnlocked(source.id, vaultUndo);
          // Except the browser sign-in session that renews the live session:
          // it moves to the target with it, in place of the target's own.
          final sourceBrowserSession = vaultUndo.browserSessions[source.id];
          if (sourceBrowserSession != null && sourceBrowserSession.isNotEmpty) {
            await _secureCredentialStorage.saveBrowserSignInSession(
              target.id,
              sourceBrowserSession,
            );
          }
          final moved = BrowserSignInSession.tryDecode(sourceBrowserSession);
          final payload = _savedCredentialsReadSuppressed
              ? null
              : await _secureCredentialStorage
                    .getSavedCredentialsPayloadStrict();
          if (payload != null &&
              payload.isNotEmpty &&
              _savedCredentialsServerId(payload) == source.id) {
            final decoded = jsonDecode(payload) as Map<String, dynamic>;
            decoded['serverId'] = target.id;
            rewrittenCredentialsFrom = payload;
            await _secureCredentialStorage.restoreSavedCredentialsPayload(
              jsonEncode(decoded),
            );
          }

          final merged = target.copyWith(
            isActive: true,
            userId: target.userId ?? source.userId,
            capturedHeaders: {
              ...target.capturedHeaders,
              ...source.capturedHeaders,
            },
          );
          await _saveRegistryUnlocked(
            OpenWebUiRegistry(
              servers: registry.servers,
              accounts: [
                for (final account in registry.accounts)
                  if (account.id == target.id)
                    merged
                  else if (account.id != source.id)
                    account.copyWith(isActive: false),
              ],
            ),
          );
          registryWritten = true;
          await _writeActiveServerIdWithoutConfigSync(target.id);
          // The target's own browser sign-in session made way for the one
          // that moved to it.
          dropped = _droppedBrowserSessions(
            vaultUndo,
            kept: {?moved?.refreshToken},
          );
        } catch (error, stackTrace) {
          // Whose the live session is cannot be told any more. End it rather
          // than leave it with an account it may not belong to.
          Future<Never> endLiveSession(
            Object rollbackError,
            StackTrace rollbackStackTrace,
          ) async {
            for (final delete in [
              _deleteAuthTokenUnlocked,
              _deleteSavedCredentialsUnlocked,
            ]) {
              try {
                await delete();
              } catch (_) {}
            }
            await _restoreVaultUnlocked(vaultUndo);
            // The source's browser sign-in session renewed the live session
            // just ended; restored, it would renew nothing. Nothing puts it
            // back, so it is told as dropped.
            try {
              _notifyBrowserSessionsDropped([
                ?await _takeBrowserSessionUnlocked(source.id),
              ]);
            } catch (_) {}
            Error.throwWithStackTrace(
              ServerConfigSessionRollbackException(
                commitError: error,
                rollbackError: rollbackError,
              ),
              rollbackStackTrace,
            );
          }

          // The source stays the active account with its session; the target
          // keeps the one it had. The accounts and the active id go back
          // first: the live session belongs to whichever account they name.
          if (registryWritten) {
            try {
              await _restoreRegistryUnlocked(previousRegistry);
              // A failed write can still have changed the id read back.
              if (_rawStoredActiveServerId(bypassReadSuppression: true) !=
                  rawActiveId) {
                await _writeActiveServerIdWithoutConfigSync(rawActiveId);
              }
            } catch (rollbackError, rollbackStackTrace) {
              await endLiveSession(rollbackError, rollbackStackTrace);
            }
          }
          final original = rewrittenCredentialsFrom;
          if (original != null) {
            // Left naming the target, the saved sign-in would be filed under
            // it the next time the source's session moves.
            try {
              await _retrySecureStorageWrite(
                () => _secureCredentialStorage.restoreSavedCredentialsPayload(
                  original,
                ),
                scope: 'storage/optimized/merge-rollback',
              );
            } catch (rollbackError, rollbackStackTrace) {
              await endLiveSession(rollbackError, rollbackStackTrace);
            }
          }
          await _restoreVaultUnlocked(vaultUndo);
          Error.throwWithStackTrace(error, stackTrace);
        }
        _stagedServerConfigCandidate = null;
        return true;
      }),
    );
    if (merged) _notifyBrowserSessionsDropped(dropped);
    return merged;
  }

  /// Runs a config read under [_serverConfigsLock], and under
  /// [_authStateLock] first while it could still run the migration: the
  /// migration moves the saved sign-in, and a sign-in saved or deleted
  /// between its read and that write would be overwritten or come back.
  Future<T> _synchronizedServerConfigsRead<T>(Future<T> Function() read) {
    if (_registryMigrationSettled) {
      return _serverConfigsLock.synchronized(read);
    }
    return _authStateLock.synchronized(
      () => _serverConfigsLock.synchronized(read),
    );
  }

  Future<List<ServerConfig>> getServerConfigs() {
    return _synchronizedServerConfigsRead(() async {
      try {
        return await _getServerConfigsStrictRetryingUnlocked();
      } catch (error) {
        DebugLogger.log(
          'Failed to retrieve server configs: $error',
          scope: 'storage/optimized',
        );
        return const [];
      }
    });
  }

  /// Reads server configs without converting a Keychain failure into an empty
  /// list. Provider-facing callers use this so Riverpod publishes AsyncError
  /// and can recover on invalidation instead of retaining a false empty cache.
  Future<List<ServerConfig>> getServerConfigsStrict() =>
      _synchronizedServerConfigsRead(_getServerConfigsStrictRetryingUnlocked);

  Future<List<ServerConfig>> _getServerConfigsStrictRetryingUnlocked() {
    return _retrySecureStorageRead(
      _getServerConfigsStrictUnlocked,
      scope: 'storage/optimized/server-configs',
    );
  }

  Future<List<ServerConfig>> _getServerConfigsStrictUnlocked({
    bool bypassReadSuppression = false,
  }) async {
    if (_serverConfigsReadSuppressed && !bypassReadSuppression) {
      return const <ServerConfig>[];
    }
    if (!bypassReadSuppression) {
      final (hit: hasCachedConfigs, value: cachedConfigs) = _cacheManager
          .lookup<List<ServerConfig>>(_serverConfigsCacheKey);
      if (hasCachedConfigs && cachedConfigs != null) {
        return cachedConfigs;
      }
    }

    final registry = await _getRegistryStrictUnlocked(
      bypassReadSuppression: bypassReadSuppression,
    );
    return registry.projectAll(selectedEndpoints: _endpointSelection());
  }

  Future<OpenWebUiRegistry> _getRegistryStrictUnlocked({
    bool bypassReadSuppression = false,
  }) async {
    if (_serverConfigsReadSuppressed && !bypassReadSuppression) {
      return OpenWebUiRegistry.empty;
    }
    if (!bypassReadSuppression) {
      final (hit: hasCachedRegistry, value: cachedRegistry) = _cacheManager
          .lookup<OpenWebUiRegistry>(_registryCacheKey);
      if (hasCachedRegistry && cachedRegistry != null) return cachedRegistry;
    }
    final registry = await _readRegistryFromStorageUnlocked();
    if (!bypassReadSuppression) _cacheRegistry(registry);
    return registry;
  }

  /// The registry a config write folds into: the last one written by this
  /// process, or the stored one. Read fences do not apply; a write must build
  /// on what is durable, not on what reads are currently allowed to see.
  ///
  /// After a full wipe it is the registry the wipe meant to leave -- empty,
  /// or the server details it kept -- even when the platform delete failed
  /// and the old one is still stored. Until a registry write lands, a write
  /// builds on that, however long it takes, so it cannot bring back the
  /// accounts, routes or cookies the wipe was removing.
  Future<OpenWebUiRegistry> _registryForWriteUnlocked() async {
    final leftByWipe = _registryLeftByWipe;
    if (leftByWipe != null) return leftByWipe;
    final (hit: hasCachedRegistry, value: cachedRegistry) = _cacheManager
        .lookup<OpenWebUiRegistry>(_registryCacheKey);
    if (hasCachedRegistry && cachedRegistry != null) return cachedRegistry;
    return _readRegistryFromStorageUnlocked();
  }

  Future<_RegistrySnapshot> _snapshotRegistryUnlocked() async => (
    registry: await _registryForWriteUnlocked(),
    readsSuppressed: _serverConfigsReadSuppressed,
    selection: Map<String, String>.unmodifiable(_endpointSelection()),
  );

  /// Writes [snapshot] back as it was taken. Reads fenced then stay fenced,
  /// whatever the transaction being undone did to the fence, and each server
  /// goes back to the route it was reached through.
  Future<void> _restoreRegistryUnlocked(_RegistrySnapshot snapshot) async {
    final selectionChanged = !const MapEquality<String, String>().equals(
      _endpointSelection(),
      snapshot.selection,
    );
    // Before the write, which projects the configs it caches through it.
    if (selectionChanged) _selectedEndpoints = Map.of(snapshot.selection);
    try {
      await _saveRegistryUnlocked(
        snapshot.registry,
        authorizeReads: false,
        checkRoutes: false,
      );
    } finally {
      if (selectionChanged) await _writeEndpointHint();
    }
    _serverConfigsReadSuppressed = snapshot.readsSuppressed;
  }

  ///
  /// Every write here refuses ([ServerConnectionTaken]) to give a route the
  /// connection of another saved server's ([_refuseTakenConnection]), except
  /// those that put back what was stored or only take secrets away (a
  /// rollback, a sign-out, a wipe: [checkRoutes] false), which must never be
  /// refused.
  Future<void> _saveRegistryUnlocked(
    OpenWebUiRegistry registry, {
    bool authorizeReads = true,
    bool ownershipChanged = true,
    bool checkRoutes = true,
  }) async {
    if (checkRoutes) {
      _refuseTakenConnection(await _registryForWriteUnlocked(), registry);
    }
    await _secureCredentialStorage.saveOpenWebUiRegistry(registry.encode());
    _registryLeftByWipe = null;
    _registryMigrationSettled = true;
    if (authorizeReads) _serverConfigsReadSuppressed = false;
    // Recording facts about an account (which user it proved to be) changes
    // no transport or session owner, and must not fail a sign-in that
    // snapshotted ownership a moment earlier.
    if (ownershipChanged) _serverOwnershipRevision++;
    _cacheManager.invalidate(_activeServerIdKey);
    _cacheRegistry(registry);
  }

  Future<OpenWebUiRegistry> _readRegistryFromStorageUnlocked() async {
    final stored = await _secureCredentialStorage.getOpenWebUiRegistry();
    if (stored != null) {
      _registryMigrationSettled = true;
      if (stored.isEmpty) {
        throw const FormatException('Open WebUI registry payload was empty');
      }
      return OpenWebUiRegistry.decode(stored);
    }

    final legacy = await _secureCredentialStorage.getServerConfigs();
    if (legacy == null) {
      // Nothing writes the old list any more, so none can appear later.
      _registryMigrationSettled = true;
      return OpenWebUiRegistry.empty;
    }
    if (legacy.isEmpty) {
      throw const FormatException('Server configs payload was empty');
    }
    final decoded = jsonDecode(legacy) as List<dynamic>;
    final configs = decoded
        .map((item) => ServerConfig.fromJson(item))
        .toList(growable: false);
    final registry = await _migrateLegacyServerConfigsUnlocked(configs);
    _registryMigrationSettled = true;
    return registry;
  }

  /// Replaces the one-server config list with the registry, once.
  ///
  /// Every read happens before the first write, and any failure propagates
  /// before anything is written: a Keychain that is still locked at launch
  /// must not turn into "no servers". The registry is written and read back
  /// before the legacy list is deleted, so a crash at any point leaves one of
  /// the two intact, and the registry wins whenever it exists. One-way: an
  /// older build afterwards finds no saved server and asks to sign in.
  ///
  /// It can rewrite the saved sign-in, so it runs with both locks held; see
  /// [_synchronizedServerConfigsRead].
  Future<OpenWebUiRegistry> _migrateLegacyServerConfigsUnlocked(
    List<ServerConfig> configs,
  ) async {
    final activeId = _effectiveActiveServerId(
      configs: configs,
      rawActiveServerId: _rawStoredActiveServerId(bypassReadSuppression: true),
    );
    final credentials = await _secureCredentialStorage
        .getSavedCredentialsPayloadStrict();
    final credentialOwner = _savedCredentialsServerId(credentials);
    final vaulted = await _secureCredentialStorage.vaultedServerIds();
    const markers = PreferencesOpenWebUiAccountOwnerMarkerStore();
    final collapsedInto = <String, String>{};
    final registry = OpenWebUiRegistry.fromLegacyServerConfigs(
      configs,
      priority: <String>[?activeId, ?credentialOwner, ...vaulted],
      userIdFor: (accountId) => markers.read(accountId)?.userId,
      onCollapsed: (droppedId, keptId) => collapsedInto[droppedId] = keptId,
    );

    // The saved sign-in may name an account that collapsed into another of
    // the same user; it follows that account, or a silent sign-in would find
    // its owner gone and drop it. Before the registry write, so a crash
    // reruns the migration with the sign-in already owned by a kept account.
    final credentialHeir = collapsedInto[credentialOwner];
    if (credentials != null && credentialHeir != null) {
      final decoded = jsonDecode(credentials) as Map<String, dynamic>;
      await _secureCredentialStorage.restoreSavedCredentialsPayload(
        jsonEncode(<String, dynamic>{...decoded, 'serverId': credentialHeir}),
      );
    }

    final encoded = registry.encode();
    await _secureCredentialStorage.saveOpenWebUiRegistry(encoded);
    final written = await _secureCredentialStorage.getOpenWebUiRegistry();
    if (written != encoded) {
      try {
        await _secureCredentialStorage.deleteOpenWebUiRegistry();
      } catch (_) {}
      throw StateError('Open WebUI registry could not be verified');
    }
    try {
      await _secureCredentialStorage.deleteLegacyServerConfigs();
    } catch (error) {
      // The registry is authoritative from here on; the stale list is never
      // read again while it exists.
      DebugLogger.warning(
        'legacy-server-configs-delete-failed',
        scope: 'storage/optimized/registry',
        data: {'errorType': error.runtimeType.toString()},
      );
    }
    DebugLogger.info(
      'registry-migrated',
      scope: 'storage/optimized/registry',
      data: {
        'legacyConfigs': configs.length,
        'accounts': registry.accounts.length,
        'servers': registry.servers.length,
      },
    );
    return registry;
  }

  Future<List<ServerConfig>>
  _getServerConfigsStrictUnlockedBypassingSuppression() =>
      _getServerConfigsStrictUnlocked(bypassReadSuppression: true);

  Future<void> setActiveServerId(String? serverId) =>
      _authStateLock.synchronized(() => _setActiveServerIdUnlocked(serverId));

  /// Keeps [accountId] as the active account id when it is active only as
  /// storage counts it -- flagged active, or the only account saved -- with
  /// no id kept for it. Settings scoped to an account read the kept id, so
  /// until then they would be the device's, while the account's own copy of
  /// them went stale. Changes nothing else, and nothing when another
  /// account is active.
  Future<void> recordEffectiveActiveAccount(String accountId) =>
      _authStateLock.synchronized(
        () => _serverConfigsLock.synchronized(() async {
          final raw = _rawStoredActiveServerId(bypassReadSuppression: true);
          if (raw == accountId) return;
          final effective = _effectiveActiveServerId(
            configs: await _getServerConfigsStrictUnlocked(),
            rawActiveServerId: raw,
          );
          if (effective != accountId) return;
          await _writeActiveServerIdWithoutConfigSync(accountId);
        }),
      );

  Future<void> _setActiveServerIdUnlocked(String? serverId) async {
    await _serverConfigsLock.synchronized(() async {
      final configs = await _getServerConfigsStrictUnlocked();
      final previousActiveId = _effectiveActiveServerId(
        configs: configs,
        rawActiveServerId: _rawStoredActiveServerId(),
      );
      final updatedConfigs = configs
          .map((config) => config.copyWith(isActive: config.id == serverId))
          .toList(growable: false);
      final nextActiveId = _effectiveActiveServerId(
        configs: updatedConfigs,
        rawActiveServerId: serverId,
      );
      if (previousActiveId != nextActiveId) {
        await _deleteAuthTokenUnlocked();
      }
      await _writeActiveServerIdWithoutConfigSync(serverId);
      // A normal server selection supersedes an uncommitted auth candidate.
      _stagedServerConfigCandidate = null;
      if (configs.any((config) => config.isActive != (config.id == serverId))) {
        await _saveServerConfigsUnlocked(updatedConfigs);
      }
    });
  }

  /// Puts back a park that a rolled-back selection ended.
  Future<void> _restoreParkUnlocked({required bool wasParked}) async {
    if (!wasParked || isOpenWebUiParked) return;
    await PreferencesStore.putChecked(PreferenceKeys.openWebUiParked, true);
  }

  Future<void> _writeActiveServerIdWithoutConfigSync(
    String? serverId, {
    bool bypassAppDataClearBarrier = false,
  }) async {
    await PreferencesStore.putChecked(
      _activeServerIdKey,
      serverId,
      bypassAppDataClearBarrier: bypassAppDataClearBarrier,
    );
    // The id is stored: what is read follows it before the write below can
    // fail and leave the cache naming the account it replaced.
    _activeServerIdReadSuppressed = false;
    _serverOwnershipRevision++;
    _cacheActiveServerId(serverId);
    // Choosing an account by id ends a park: Open WebUI owns the Chats tab
    // again. Left set, the flag is stale but harmless while this id is
    // stored, which wins over it; the failure is still reported, so a caller
    // can roll the id back.
    if (serverId != null && isOpenWebUiParked) {
      await PreferencesStore.putChecked(
        PreferenceKeys.openWebUiParked,
        null,
        bypassAppDataClearBarrier: bypassAppDataClearBarrier,
      );
    }
  }

  Future<String?> getActiveServerId() {
    return _authStateLock.synchronized(
      () => _serverConfigsLock.synchronized(() async {
        final activeServerIdState = _readActiveServerIdState();
        try {
          return await _resolveValidatedActiveServerIdUnlocked(
            rawServerId: activeServerIdState.rawServerId,
            cacheWhenUnchanged: !activeServerIdState.hasCachedId,
          );
        } catch (error) {
          // Preserve the raw preference and leave the active-id cache untouched.
          // A transient Keychain failure is not evidence that the selection is
          // invalid; the next lookup must be allowed to recover it.
          DebugLogger.log(
            'Failed to validate active server id: $error',
            scope: 'storage/optimized',
          );
          return null;
        }
      }),
    );
  }

  /// The account the live session belongs to: the one [getActiveServerId]
  /// names, or failing that the one flagged active, or the only one saved.
  /// Account changes compare against this, as storage itself does; the
  /// stricter id can be null while an account is active. Null when nothing
  /// is active; throws when it cannot be read.
  Future<String?> getEffectiveActiveServerId() {
    // Not caught: a failed read must not pass for no account at all, which
    // callers would act on.
    return _authStateLock.synchronized(
      () => _serverConfigsLock.synchronized(_effectiveActiveServerIdUnlocked),
    );
  }

  /// Compare-and-clear: clears the active server id ONLY if the RAW stored
  /// preference still equals [expectedId]. Compares the raw value (not
  /// [getActiveServerId], which validates against saved configs and returns null
  /// once the server is deleted — the very case this is used for), under
  /// [_authStateLock] so a concurrently-selected active server isn't clobbered.
  /// Returns true if it cleared.
  Future<bool> clearActiveServerIdIfMatches(String expectedId) {
    return _authStateLock.synchronized(() async {
      if (_rawStoredActiveServerId(bypassReadSuppression: true) != expectedId) {
        return false;
      }
      await _setActiveServerIdUnlocked(null);
      return true;
    });
  }

  /// The active-server id as stored in Hive, bypassing the in-memory cache and
  /// the saved-config validation in [getActiveServerId] (which returns null once
  /// the referenced server is deleted). Compare-and-clear/restore use this so a
  /// dangling preference for a removed server is still detected and cleared.
  String? _rawStoredActiveServerId({bool bypassReadSuppression = false}) {
    if (_activeServerIdReadSuppressed && !bypassReadSuppression) return null;
    return PreferencesStore.getString(_activeServerIdKey);
  }

  String? getThemeMode() {
    return PreferencesStore.getString(_themeModeKey);
  }

  Future<void> setThemeMode(String mode) async {
    await PreferencesStore.put(_themeModeKey, mode);
  }

  String? getThemePaletteId() {
    return PreferencesStore.getString(_themePaletteKey);
  }

  Future<void> setThemePaletteId(String paletteId) async {
    await PreferencesStore.put(_themePaletteKey, paletteId);
  }

  String? getLocaleCode() {
    return PreferencesStore.getString(_localeCodeKey);
  }

  Future<void> setLocaleCode(String? code) async {
    if (code == null || code.isEmpty) {
      await PreferencesStore.remove(_localeCodeKey);
    } else {
      await PreferencesStore.put(_localeCodeKey, code);
    }
  }

  Future<bool> getReviewerMode() async {
    return PreferencesStore.getBool(_reviewerModeKey) ?? false;
  }

  Future<void> setReviewerMode(bool enabled) async {
    await PreferencesStore.put(_reviewerModeKey, enabled);
  }

  Future<T> _readSafely<T>({
    required String errorMessage,
    required Future<T> Function() read,
    required T fallback,
  }) async {
    try {
      return await read();
    } catch (error, stackTrace) {
      _logStorageError(errorMessage, error, stackTrace);
      return fallback;
    }
  }

  Future<T?> _readNullableSafely<T>({
    required String errorMessage,
    required Future<T?> Function() read,
  }) async {
    try {
      return await read();
    } catch (error, stackTrace) {
      _logStorageError(errorMessage, error, stackTrace);
      return null;
    }
  }

  Future<void> _writeSafely({
    required String errorMessage,
    required Future<void> Function() write,
  }) async {
    try {
      await write();
    } catch (error, stackTrace) {
      _logStorageError(errorMessage, error, stackTrace);
    }
  }

  void _logStorageError(String message, Object error, StackTrace stackTrace) {
    DebugLogger.error(
      message,
      scope: 'storage/optimized',
      error: error,
      stackTrace: stackTrace,
    );
  }

  /// CDT-RFC-001 §9.3: deletes the legacy Hive conversation/folder caches.
  /// The Drift database is the only conversation/folder read substrate in
  /// Phase 1; the SyncEngine calls this exactly once after the first
  /// fully-successful full pull (guarded by the `hive_cache_purged`
  /// sync_meta flag). Idempotent.
  Future<void> deleteLegacyConversationCaches() {
    return _writeSafely(
      errorMessage: 'Failed to delete legacy conversation caches',
      write: () async {
        await Future.wait([
          _cachesBox.delete(_localConversationsKey),
          _cachesBox.delete(_localFoldersKey),
        ]);
      },
    );
  }

  Future<User?> getLocalUser() {
    return _readNullableSafely(
      errorMessage: 'Failed to retrieve local user',
      read: () async {
        final stored = await _readCacheValue(_localUserKey);
        if (stored == null) return null;
        return _decodeJsonObject(stored, User.fromJson);
      },
    );
  }

  /// Reads the cached user and its separately-stored avatar from one database
  /// ownership snapshot. A server switch between those reads must never pair
  /// A's user with B's avatar.
  Future<User?> getLocalUserWithAvatar() {
    return _readNullableSafely(
      errorMessage: 'Failed to retrieve local user with avatar',
      read: () async {
        final cached = await _withDatabase<({String? user, String? avatar})>(
          (database) => database.transaction(() async {
            final user = await database.appCacheDao.getValue(_localUserKey);
            final avatar = await database.appCacheDao.getValue(
              _localUserAvatarKey,
            );
            return (user: user, avatar: avatar);
          }),
        );
        final storedUser = cached?.user;
        if (storedUser == null) return null;
        final user = _decodeJsonObject(storedUser, User.fromJson);
        if (user == null) return null;
        final avatar = cached?.avatar;
        if (avatar == null || avatar.isEmpty || user.profileImage == avatar) {
          return user;
        }
        return user.copyWith(profileImage: avatar);
      },
    );
  }

  Future<void> saveLocalUser(User? user) {
    return _authStateLock.synchronized(() => _saveLocalUserUnlocked(user));
  }

  Future<void> _saveLocalUserUnlocked(User? user) {
    return _writeSafely(
      errorMessage: 'Failed to save local user',
      write: () async {
        if (user == null) {
          await _withDatabase<void>(
            (database) => database.appCacheDao.deleteKeys(<String>[
              _localUserKey,
              _localUserAvatarKey,
            ]),
          );
          return;
        }
        await _writeCacheValue(_localUserKey, jsonEncode(user.toJson()));
      },
    );
  }

  /// Persists the user and avatar under one database lease and transaction.
  Future<void> saveLocalUserWithAvatar(User user, {String? avatarUrl}) {
    return _authStateLock.synchronized(
      () => _saveLocalUserWithAvatarUnlocked(user, avatarUrl: avatarUrl),
    );
  }

  Future<void> _saveLocalUserWithAvatarUnlocked(
    User user, {
    String? avatarUrl,
  }) {
    return _writeSafely(
      errorMessage: 'Failed to save local user with avatar',
      write: () async {
        final updatedAt = DateTime.now().millisecondsSinceEpoch;
        await _withDatabase<void>(
          (database) => database.transaction(() async {
            await database.appCacheDao.setValue(
              _localUserKey,
              jsonEncode(user.toJson()),
              updatedAt: updatedAt,
            );
            if (avatarUrl == null || avatarUrl.isEmpty) {
              await database.appCacheDao.deleteKey(_localUserAvatarKey);
            } else {
              await database.appCacheDao.setValue(
                _localUserAvatarKey,
                avatarUrl,
                updatedAt: updatedAt,
              );
            }
          }),
        );
      },
    );
  }

  Future<String?> getLocalUserAvatar() {
    return _readNullableSafely(
      errorMessage: 'Failed to retrieve local user avatar',
      read: () async {
        final stored = await _readCacheValue(_localUserAvatarKey);
        if (stored != null && stored.isNotEmpty) {
          return stored;
        }
        return null;
      },
    );
  }

  Future<void> saveLocalUserAvatar(String? avatarUrl) {
    return _authStateLock.synchronized(
      () => _saveLocalUserAvatarUnlocked(avatarUrl),
    );
  }

  Future<void> _saveLocalUserAvatarUnlocked(String? avatarUrl) {
    return _writeSafely(
      errorMessage: 'Failed to save local user avatar',
      write: () async {
        if (avatarUrl == null || avatarUrl.isEmpty) {
          await _deleteCacheValue(_localUserAvatarKey);
          return;
        }
        await _writeCacheValue(_localUserAvatarKey, avatarUrl);
      },
    );
  }

  Future<BackendConfig?> getLocalBackendConfig() {
    return _readNullableSafely(
      errorMessage: 'Failed to retrieve local backend config',
      read: () async {
        final stored = await _readCacheValue(_localBackendConfigKey);
        if (stored == null) return null;
        return _decodeJsonObject(stored, BackendConfig.fromJson);
      },
    );
  }

  Future<void> saveLocalBackendConfig(BackendConfig? config) {
    return _writeSafely(
      errorMessage: 'Failed to save local backend config',
      write: () async {
        if (config == null) {
          await _deleteCacheValue(_localBackendConfigKey);
          return;
        }
        await _writeCacheValue(
          _localBackendConfigKey,
          jsonEncode(normalizeJsonLikeValue(config.toJson())),
        );
      },
    );
  }

  // Transport options live in shared_preferences (not the Hive caches box) under
  // a per-server key, because they need a SYNCHRONOUS read at socket init and
  // must not churn the socket on cold start. The serverId is base64-encoded so
  // arbitrary characters can't break the key.
  static String _transportOptionsKey(String serverId) =>
      '${PreferenceKeys.transportOptionsPrefix}:'
      '${base64Url.encode(utf8.encode(serverId))}';

  SocketTransportAvailability? _readTransportOptionsForActiveServer() {
    final serverId = _rawStoredActiveServerId();
    if (serverId == null || serverId.isEmpty) return null;
    final raw = PreferencesStore.getString(_transportOptionsKey(serverId));
    if (raw == null || raw.isEmpty) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return null;
      return _transportFromJson(Map<String, dynamic>.from(decoded));
    } catch (_) {
      return null;
    }
  }

  Future<SocketTransportAvailability?> getLocalTransportOptions() {
    return Future.value(_readTransportOptionsForActiveServer());
  }

  Future<void> saveLocalTransportOptions(SocketTransportAvailability? options) {
    return _writeSafely(
      errorMessage: 'Failed to save local transport options',
      write: () async {
        final serverId = _rawStoredActiveServerId();
        if (serverId == null || serverId.isEmpty) return;
        final key = _transportOptionsKey(serverId);
        if (options == null) {
          await PreferencesStore.remove(key);
          return;
        }
        await PreferencesStore.put(
          key,
          jsonEncode({
            'allowPolling': options.allowPolling,
            'allowWebsocketOnly': options.allowWebsocketOnly,
          }),
        );
      },
    );
  }

  SocketTransportAvailability? getLocalTransportOptionsSync() {
    return _readTransportOptionsForActiveServer();
  }

  /// Decodes a stored JSON-list cache value off the UI isolate (lists can be
  /// large, e.g. models). Empty when [stored] is null.
  Future<List<Map<String, dynamic>>> _decodeCacheJsonList(
    String? stored, {
    required String debugLabel,
  }) async {
    if (stored == null || stored.isEmpty) {
      return const <Map<String, dynamic>>[];
    }
    return _workerManager
        .schedule<Map<String, dynamic>, List<Map<String, dynamic>>>(
          _decodeStoredJsonListWorker,
          {'stored': stored},
          debugLabel: debugLabel,
        );
  }

  Future<void> _writeCacheJsonList<T>(
    String key,
    Iterable<T> items, {
    required Map<String, dynamic> Function(T item) toJson,
  }) async {
    final normalized = items
        .map((item) => normalizeJsonLikeMap(toJson(item)))
        .toList(growable: false);
    await _writeCacheValue(key, jsonEncode(normalized));
  }

  Future<List<Model>> getLocalModels() {
    return _readSafely(
      errorMessage: 'Failed to retrieve local models',
      fallback: List<Model>.empty(growable: false),
      read: () async {
        final parsed = await _decodeCacheJsonList(
          await _readCacheValue(_localModelsKey),
          debugLabel: 'decode_local_models',
        );
        return parsed.map(Model.fromJson).toList(growable: false);
      },
    );
  }

  Future<void> saveLocalModels(List<Model> models) {
    return _writeSafely(
      errorMessage: 'Failed to save local models',
      write: () => _writeCacheJsonList(
        _localModelsKey,
        models,
        toJson: (model) => model.toJson(),
      ),
    );
  }

  Future<List<Tool>> getLocalTools() {
    return _readSafely(
      errorMessage: 'Failed to retrieve local tools',
      fallback: List<Tool>.empty(growable: false),
      read: () async {
        final parsed = await _decodeCacheJsonList(
          await _readCacheValue(_localToolsKey),
          debugLabel: 'decode_local_tools',
        );
        return parsed.map(Tool.fromJson).toList(growable: false);
      },
    );
  }

  Future<void> saveLocalTools(List<Tool> tools) {
    return _writeSafely(
      errorMessage: 'Failed to save local tools',
      write: () => _writeCacheJsonList(
        _localToolsKey,
        tools,
        toJson: (tool) => tool.toJson(),
      ),
    );
  }

  Future<Model?> getLocalDefaultModel() {
    return _readNullableSafely(
      errorMessage: 'Failed to retrieve local default model',
      read: () async {
        final cached = await _withDatabase<({String? model, String? models})>(
          (database) => database.transaction(() async {
            final model = await database.appCacheDao.getValue(
              _localDefaultModelKey,
            );
            final models = await database.appCacheDao.getValue(_localModelsKey);
            return (model: model, models: models);
          }),
        );
        final stored = cached?.model;
        if (stored == null) return null;
        final parsedModel = _decodeJsonObject(stored, Model.fromJson);
        if (parsedModel == null) return null;

        final cachedModels = (await _decodeCacheJsonList(
          cached?.models,
          debugLabel: 'decode_local_models_for_default',
        )).map(Model.fromJson).toList(growable: false);
        final hasMatch = cachedModels.any(
          (model) =>
              model.id == parsedModel.id ||
              model.name.trim() == parsedModel.name.trim(),
        );
        if (cachedModels.isNotEmpty && !hasMatch) {
          return null;
        }
        return parsedModel;
      },
    );
  }

  Future<void> saveLocalDefaultModel(Model? model) {
    return _writeSafely(
      errorMessage: 'Failed to save local default model',
      write: () async {
        if (model == null) {
          await _deleteCacheValue(_localDefaultModelKey);
          return;
        }
        await _writeCacheValue(
          _localDefaultModelKey,
          jsonEncode(normalizeJsonLikeValue(model.toJson())),
        );
      },
    );
  }

  // ---------------------------------------------------------------------------
  // Batch operations
  // ---------------------------------------------------------------------------
  Future<void> _clearUserScopedCacheEntries() async {
    // Capture the logical owner before any database resolution or query can
    // suspend. A concurrent server switch must not make cleanup that started
    // for A remove B's per-server transport preferences after the Drift work
    // settles.
    final initiatingServerId = _rawStoredActiveServerId();

    // Active store: the per-server Drift app cache.
    await _withDatabase<void>(
      (database) => database.appCacheDao.deleteKeys(<String>[
        _localUserKey,
        _localUserAvatarKey,
        _localBackendConfigKey,
        _localToolsKey,
        _localDefaultModelKey,
        _localModelsKey,
      ]),
    );
    // Transport options moved to shared_preferences (PR-1).
    if (initiatingServerId != null && initiatingServerId.isNotEmpty) {
      await PreferencesStore.remove(_transportOptionsKey(initiatingServerId));
    }
    // Legacy Hive caches-box cleanup for installs that predate the Drift cache.
    await Future.wait([
      _cachesBox.delete(_localUserKey),
      _cachesBox.delete(_localUserAvatarKey),
      _cachesBox.delete(_localBackendConfigKey),
      _cachesBox.delete(_localTransportOptionsKey),
      _cachesBox.delete(_localToolsKey),
      _cachesBox.delete(_localDefaultModelKey),
      _cachesBox.delete(_localModelsKey),
      _cachesBox.delete(_localConversationsKey),
      _cachesBox.delete(_localFoldersKey),
    ]);
  }

  /// Clear user-scoped cached data while preserving token and saved credentials.
  ///
  /// Used when an existing token is invalidated but saved credentials may still
  /// be used for a silent re-login.
  Future<void> clearUserScopedAuthData() async {
    await _authStateLock.synchronized(_clearUserScopedCacheEntries);
    DebugLogger.log(
      'User-scoped auth data cleared',
      scope: 'storage/optimized',
    );
  }

  /// Clear authentication-related data (tokens, credentials, user data).
  /// Connection settings remain available for quick re-login: the URL,
  /// self-signed-certificate policy, user-configured custom headers, and the
  /// mTLS client identity are prerequisites for reaching the sign-in page at
  /// all. Session credentials embedded in configs (the legacy apiKey bearer
  /// and captured proxy Cookie headers) are deliberately revoked.
  ///
  /// The browser sign-in sessions it deletes are told of on
  /// [droppedBrowserSessions], to be revoked: it finishes a sign-out that was
  /// cut short before it could revoke them.
  Future<void> clearAuthData() async {
    final dropped = <StoredBrowserSignInSession>[];
    try {
      await _authStateLock.synchronized(() => _clearAuthDataUnlocked(dropped));
    } finally {
      _notifyBrowserSessionsDropped(dropped);
    }

    DebugLogger.log(
      'Auth data cleared (non-auth server settings preserved)',
      scope: 'storage/optimized',
    );
  }

  /// Clears auth data only if [canClear] still owns the session after waiting
  /// for every earlier auth mutation. Checking under [_authStateLock] closes
  /// the race where a logout observes a loading login, then deletes the new
  /// token immediately after that login commits.
  Future<bool> clearAuthDataIf({required bool Function() canClear}) async {
    final dropped = <StoredBrowserSignInSession>[];
    final bool cleared;
    try {
      cleared = await _authStateLock.synchronized(() async {
        if (!canClear()) return false;
        await _clearAuthDataUnlocked(dropped);
        return true;
      });
    } finally {
      _notifyBrowserSessionsDropped(dropped);
    }
    if (cleared) {
      DebugLogger.log(
        'Auth data conditionally cleared',
        scope: 'storage/optimized',
      );
    }
    return cleared;
  }

  /// Like [clearAuthDataIf], for the active account alone.
  ///
  /// Its live token and saved sign-in go, along with anything vaulted under
  /// its id and its captured proxy cookies. Every other account stays signed
  /// in: their sessions are in the vault, untouched.
  ///
  /// The account's browser sign-in session goes too, told of on
  /// [droppedBrowserSessions] once taken, to be revoked: what this clear
  /// took, whatever became of a read of it before, or of the steps after.
  Future<bool> clearActiveAccountAuthDataIf({
    required bool Function() canClear,
  }) async {
    StoredBrowserSignInSession? droppedBrowserSession;
    final bool cleared;
    try {
      cleared = await _authStateLock.synchronized(() async {
        if (!canClear()) return false;
        await _clearActiveAccountAuthDataUnlocked(
          onBrowserSessionDropped: (session) => droppedBrowserSession = session,
        );
        return true;
      });
    } finally {
      _notifyBrowserSessionsDropped([?droppedBrowserSession]);
    }
    if (cleared) {
      DebugLogger.log(
        'Active account auth data conditionally cleared',
        scope: 'storage/optimized',
      );
    }
    return cleared;
  }

  /// How long a sign-out waits, in its hold of the auth lock, for the
  /// WebView purge it started. The phone's purge deletes the cookies (and
  /// checks none are left), the web storage and the cache, queued behind any
  /// other WebView data operation; the desktop's empties its cookie jars and
  /// writes them. Either takes well under a second, and seconds with a large
  /// cache: past this, it is a failure, and the sign-out fails safe.
  static const signOutWebViewPurgeLimit = Duration(seconds: 15);

  /// Takes a sign-out's session off this device, in one hold of the lock
  /// every change of the account in use takes, with the WebView purge the
  /// sign-out started.
  ///
  /// The session is the one the sign-out began with: [token] on [serverId]
  /// (the signed-out account's server, captured when it began; read from
  /// [accountId] when not given), held by [accountId] or by another account
  /// on that server that a merge moved it to; never an account on another
  /// server. A newer session of the same account (another token in its live
  /// slots) keeps what is its own: a stale copy of this session beside it
  /// goes alone.
  ///
  /// It is found by [token] in the live slots (when the account in use is on
  /// that server) and in that server's vaults; in two places, both go. Not
  /// found, it is looked for by [accountId], with [byIdIfNotFound]: live
  /// when in use, otherwise in its vault. With no token known (a switch had
  /// taken it off the client), what the account holds is this session. With
  /// a token found nowhere, the account's slots are cleared only when they
  /// hold no token: another token there came with a sign-in since (a
  /// renewal's bearer is committed as one), and is never this session. With
  /// no account known there is no server to tell it by, and only the live
  /// slots can hold it, as for a sign-out of the account in use.
  ///
  /// Decided once, as the hold begins (no sign-in commits while it lasts):
  ///
  /// - a sign-in committed since the sign-out began, wherever a park or a
  ///   switch has moved it since ([newerSessionCommitted]): the sign-out
  ///   yields to it, as a sign-out always has. No marker is set, and the
  ///   purge's answer changes nothing; only this session's own copies go,
  ///   best-effort: the live slots when they hold this very token for an
  ///   account that has not signed in since ([signedInSince]), its copies
  ///   in its server's vaults (the account in use's own copy as a stale
  ///   copy only), and with no token known, [accountId]'s vault when another
  ///   account is in use and [accountId] has not signed in since. A
  ///   same-token sign-in is never newer (the sign-out marks the token ended
  ///   before it awaits anything); the sign-out's second call for it comes
  ///   after the server ended the token, with no newer session to yield to,
  ///   and clears it then.
  /// - the marker of an earlier sign-out still set ([markerFound]): that one
  ///   could not finish, and every saved sign-in is cleared now, as the next
  ///   refresh or start would.
  ///
  /// The marker ([markIncomplete], [retireMarker]) is set before anything is
  /// deleted and cleared once everything succeeded, the purge included, all
  /// in this hold: the crash recovery reads it under the same lock, so a
  /// refresh never sees it mid-sign-out. Anything else ends as a failed
  /// sign-out always has:
  ///
  /// - a step fails (a delete, a vault read, the marker, the purge, or the
  ///   purge outlasting [signOutWebViewPurgeLimit]): every saved sign-in is
  ///   cleared in this hold and the marker kept;
  /// - whose the live slots are cannot be told (the saved servers or the
  ///   live token unread, the server unknown): they are deleted, as a
  ///   sign-out of the account in use deletes them, and so is [accountId]'s
  ///   own vault, by its id; it stops there with the marker kept, for the
  ///   next refresh, start or sign-out to clear every saved sign-in.
  ///
  /// Either way the result carries the error.
  Future<SignOutSessionResult> signOutSession({
    required String? accountId,
    required String? token,
    required bool Function() newerSessionCommitted,
    required Future<bool> Function() markIncomplete,
    required Future<bool> Function() retireMarker,
    bool Function()? markerFound,
    bool Function(String? accountId)? signedInSince,
    String? serverId,
    Future<bool>? webViewPurge,
    bool byIdIfNotFound = true,
  }) async {
    final dropped = <StoredBrowserSignInSession>[];
    final hasToken = token != null && token.isNotEmpty;
    final SignOutSessionResult result;
    try {
      result = await _authStateLock.synchronized(() async {
        Future<bool> twice(Future<bool> Function() write) async {
          for (var attempt = 0; attempt < 2; attempt++) {
            try {
              if (await write()) return true;
            } catch (_) {}
          }
          return false;
        }

        // A sign-out that cannot finish ends as one always has: every saved
        // sign-in cleared, the marker kept.
        Future<SignOutSessionResult> failSafe(
          Object error, {
          String? ended,
        }) async {
          try {
            await _clearAuthDataUnlocked(dropped);
          } catch (_) {
            // The marker leaves it to the crash recovery.
          }
          final bearer = ended ?? token;
          return (
            inUse: true,
            token: bearer == null || bearer.isEmpty ? null : bearer,
            error: error,
          );
        }

        Future<SignOutSessionResult> finish({
          required bool inUse,
          required String? ended,
        }) async {
          var purged = true;
          if (webViewPurge != null) {
            try {
              purged = await webViewPurge.timeout(
                signOutWebViewPurgeLimit,
                onTimeout: () => false,
              );
            } catch (_) {
              purged = false;
            }
          }
          if (!purged) {
            return failSafe(
              StateError('The WebView could not be purged.'),
              ended: ended,
            );
          }
          if (!await twice(retireMarker)) {
            return failSafe(
              StateError('The incomplete sign-out marker was not cleared.'),
              ended: ended,
            );
          }
          return (
            inUse: inUse,
            token: ended == null || ended.isEmpty ? null : ended,
            error: null,
          );
        }

        if (newerSessionCommitted()) {
          return (
            inUse: false,
            token: await _yieldSignOutUnlocked(
              accountId: accountId,
              token: hasToken ? token : null,
              serverId: serverId,
              signedInSince: (id) => signedInSince?.call(id) ?? false,
              dropped: dropped,
            ),
            error: null,
          );
        }

        // The bearer to end at the server when a wipe goes first: the one
        // captured, else the account's own, read before anything deletes it.
        Future<String?> heldById() async {
          if (hasToken) return token;
          if (accountId == null) return null;
          try {
            return await _secureCredentialStorage.getServerToken(accountId);
          } catch (_) {
            return null;
          }
        }

        final unfinishedBefore = markerFound?.call() ?? false;
        if (!await twice(markIncomplete)) {
          return failSafe(
            StateError('The incomplete sign-out marker was not written.'),
            ended: await heldById(),
          );
        }

        if (unfinishedBefore) {
          final ended = await heldById();
          try {
            await _clearAuthDataUnlocked(dropped);
          } catch (error) {
            return (inUse: true, token: ended, error: error);
          }
          return finish(inUse: true, ended: ended);
        }

        List<ServerConfig>? configs;
        OpenWebUiRegistry? registry;
        String? liveToken;
        var liveRead = false;
        try {
          configs = await _serverConfigsLock.synchronized(
            _getServerConfigsStrictUnlockedBypassingSuppression,
          );
          registry = await _retrySecureStorageRead<OpenWebUiRegistry>(
            () => _getRegistryStrictUnlocked(bypassReadSuppression: true),
            scope: 'storage/optimized/sign-out',
          );
        } catch (_) {}
        try {
          liveToken = await _retrySecureStorageRead(
            () => _getAuthTokenStrictUnlocked(bypassReadSuppression: true),
            scope: 'storage/optimized/sign-out',
          );
          liveRead = true;
        } catch (_) {}
        final server =
            serverId ??
            (accountId == null ? null : registry?.account(accountId)?.serverId);

        if (accountId == null && !hasToken) {
          // Nothing was in use: nothing to clear but the WebView.
          return finish(inUse: false, ended: null);
        }
        // With no account known there is no server to tell it by: as a
        // sign-out of the account in use, only the live slots can hold it.
        if (configs == null ||
            registry == null ||
            !liveRead ||
            (server == null && accountId != null)) {
          // Whose the live slots are cannot be told: deleted as a sign-out of
          // the account in use deletes them. The account's own vault is its
          // by its id, with nothing to attribute: it goes too (empty while
          // the account is in use; its session after a switch or a park).
          final ended = await heldById();
          try {
            await _clearActiveAccountAuthDataUnlocked(
              onBrowserSessionDropped: dropped.add,
            );
          } catch (_) {}
          if (accountId != null) {
            try {
              await _clearVaultedAccountUnlocked(accountId, dropped);
            } catch (_) {}
          }
          return (
            inUse: true,
            token: ended,
            error: StateError('Whose the signed-out session is was not read.'),
          );
        }

        final activeId = _effectiveActiveServerId(
          configs: configs,
          rawActiveServerId: _rawStoredActiveServerId(
            bypassReadSuppression: true,
          ),
        );
        bool isThisSession(String? id, String? held, {bool live = false}) =>
            _isSignedOutSession(
              token: token,
              server: server,
              registry: registry!,
              id: id,
              held: held,
              live: live,
            );

        String? found;
        try {
          var live = false;
          final vaulted = <String>{};
          if (hasToken) {
            live = isThisSession(activeId, liveToken, live: true);
            for (final config in configs) {
              // Only that server's vaults are read: another account's read
              // failing must not fail this sign-out.
              if (!_onSignedOutServer(server, registry, config.id)) continue;
              if (isThisSession(
                config.id,
                await _secureCredentialStorage.getServerToken(config.id),
              )) {
                vaulted.add(config.id);
              }
            }
          }
          found = live || vaulted.isNotEmpty ? token : null;
          // A token found nowhere left only what has no token of its own:
          // another token in the account's slots is a sign-in since (a
          // renewal's bearer is committed as one), never this session.
          if (byIdIfNotFound && !live && vaulted.isEmpty && accountId != null) {
            if (accountId == activeId) {
              if (!hasToken || liveToken == null) {
                found = liveToken;
                live = true;
              }
            } else {
              final held = await _secureCredentialStorage.getServerToken(
                accountId,
              );
              if (!hasToken || held == null) {
                found = held;
                vaulted.add(accountId);
              }
            }
          }

          if (live) {
            // The live session is the active account's, wherever it began: a
            // merge hands it on with the saved sign-in it came with.
            await _clearActiveAccountAuthDataUnlocked(
              onBrowserSessionDropped: dropped.add,
            );
            if (accountId != null &&
                accountId != activeId &&
                configs.any((config) => config.id == accountId)) {
              vaulted.add(accountId);
            }
          }
          for (final id in vaulted) {
            if (live && id == activeId) continue;
            // A stale copy beside a newer session of the same account (the
            // account in use, its live slots holding another token): only the
            // copy goes. That session's sign-in, browser session and cookies
            // are its own.
            if (id == activeId && liveToken != null && liveToken != token) {
              await _clearStaleVaultCopyUnlocked(id);
            } else {
              await _clearVaultedAccountUnlocked(id, dropped);
            }
          }
          _sessionRevocationRevision++;
          return await finish(inUse: live, ended: found);
        } catch (error) {
          return await failSafe(error, ended: found);
        }
      });
    } finally {
      _notifyBrowserSessionsDropped(dropped);
    }
    DebugLogger.log(
      result.error == null
          ? 'Signed-out session cleared'
          : 'Signed-out session not cleared; failing safe',
      scope: 'storage/optimized',
    );
    return result;
  }

  /// Whether [held], in [id]'s slots, is the session a sign-out began with:
  /// its [token], on its [server]. Without a server known (no account was),
  /// only the live slots can hold it; live slots with no account in use
  /// count as its server's.
  static bool _isSignedOutSession({
    required String? token,
    required String? server,
    required OpenWebUiRegistry registry,
    required String? id,
    required String? held,
    required bool live,
  }) {
    if (token == null || token.isEmpty || held != token) return false;
    if (server == null || id == null) return live;
    return _onSignedOutServer(server, registry, id);
  }

  /// Whether [id] is an account on the signed-out session's [server]: the
  /// one test of it, for the session match and for which vaults are read at
  /// all.
  static bool _onSignedOutServer(
    String? server,
    OpenWebUiRegistry registry,
    String? id,
  ) => server != null && id != null && registry.account(id)?.serverId == server;

  /// A sign-out a newer sign-in overtook: the live slots when they hold
  /// [token] for an account that has not signed in since, [token]'s copies
  /// in its server's vaults, and with no token, [accountId]'s vault when
  /// another account is in use and [accountId] has not signed in since
  /// ([signedInSince]). Otherwise the account in use belongs
  /// to a newer sign-in: its live slots, saved sign-in, browser session and
  /// cookies stay, and a copy of [token] in its vault goes as a stale copy
  /// only. Best-effort: a step that fails is logged and leaves something
  /// out, as a sign-out that yielded always left all of it. Returns the
  /// token to end at the server.
  Future<String?> _yieldSignOutUnlocked({
    required String? accountId,
    required String? token,
    required String? serverId,
    required bool Function(String? accountId) signedInSince,
    required List<StoredBrowserSignInSession> dropped,
  }) async {
    var ended = token;
    void failed(String step, Object error) => DebugLogger.warning(
      'sign-out-yield-delete-failed',
      scope: 'storage/optimized',
      data: {'step': step, 'errorType': error.runtimeType.toString()},
    );
    try {
      final configs = await _serverConfigsLock.synchronized(
        _getServerConfigsStrictUnlockedBypassingSuppression,
      );
      final registry = await _getRegistryStrictUnlocked(
        bypassReadSuppression: true,
      );
      final server =
          serverId ??
          (accountId == null ? null : registry.account(accountId)?.serverId);
      if (server == null) return ended;
      final activeId = _effectiveActiveServerId(
        configs: configs,
        rawActiveServerId: _rawStoredActiveServerId(
          bypassReadSuppression: true,
        ),
      );
      bool onItsServer(String id) => registry.account(id)?.serverId == server;
      bool isThisSession(String? id, String? held, {bool live = false}) =>
          _isSignedOutSession(
            token: token,
            server: server,
            registry: registry,
            id: id,
            held: held,
            live: live,
          );
      if (token != null && !signedInSince(activeId)) {
        // This session, live for an account that has not signed in since
        // (one switched back to).
        try {
          if (isThisSession(
            activeId,
            await _getAuthTokenStrictUnlocked(bypassReadSuppression: true),
            live: true,
          )) {
            await _clearActiveAccountAuthDataUnlocked(
              onBrowserSessionDropped: dropped.add,
            );
          }
        } catch (error) {
          failed('live', error);
        }
      }
      if (token != null) {
        for (final config in configs) {
          if (!_onSignedOutServer(server, registry, config.id)) continue;
          try {
            if (!isThisSession(
              config.id,
              await _secureCredentialStorage.getServerToken(config.id),
            )) {
              continue;
            }
            if (config.id == activeId) {
              await _clearStaleVaultCopyUnlocked(config.id);
            } else {
              await _clearVaultedAccountUnlocked(config.id, dropped);
            }
          } catch (error) {
            failed('vault', error);
          }
        }
      } else if (accountId != null &&
          !signedInSince(accountId) &&
          accountId != activeId &&
          onItsServer(accountId) &&
          configs.any((config) => config.id == accountId)) {
        try {
          ended = await _secureCredentialStorage.getServerToken(accountId);
        } catch (_) {}
        try {
          await _clearVaultedAccountUnlocked(accountId, dropped);
        } catch (error) {
          failed('vault', error);
        }
      }
    } catch (_) {
      // Whose a copy is was not read: it stays, as when a sign-out always
      // yielded.
    }
    _sessionRevocationRevision++;
    return ended == null || ended.isEmpty ? null : ended;
  }

  /// Clears [accountId]'s saved sign-in out of the vault, for a sign-out of
  /// it while another account, or none, is in use: its vaulted token and
  /// credentials, a live saved sign-in naming it, its browser sign-in
  /// session and its captured cookies. Every step is attempted; the first
  /// failure is thrown once all ran.
  Future<void> _clearVaultedAccountUnlocked(
    String accountId,
    List<StoredBrowserSignInSession> dropped,
  ) async {
    if (_sessionLeftInVaultFor == accountId) _sessionLeftInVaultFor = null;
    Object? firstError;
    StackTrace? firstStackTrace;
    Future<void> attempt(Future<void> Function() step) async {
      try {
        await step();
      } catch (error, stackTrace) {
        firstError ??= error;
        firstStackTrace ??= stackTrace;
      }
    }

    await _serverConfigsLock.synchronized(() async {
      BrowserSignInSession? session;
      try {
        session = BrowserSignInSession.tryDecode(
          await _secureCredentialStorage.getBrowserSignInSession(accountId),
        );
      } catch (_) {}
      await attempt(() => _secureCredentialStorage.deleteServerToken(accountId));
      await attempt(
        () => _secureCredentialStorage.deleteServerCredentials(accountId),
      );
      await attempt(() async {
        await _secureCredentialStorage.deleteBrowserSignInSession(accountId);
        if (session != null) {
          dropped.add((accountId: accountId, session: session));
        }
      });
      await attempt(() async {
        final live = await _secureCredentialStorage
            .getSavedCredentialsPayloadStrict();
        if (_savedCredentialsServerId(live) == accountId) {
          await _deleteSavedCredentialsUnlocked();
        }
      });
      await attempt(
        () => _scrubServerConfigAuthArtifactsUnlocked(accountId: accountId),
      );
    });
    if (firstError != null) {
      Error.throwWithStackTrace(firstError!, firstStackTrace!);
    }
  }

  /// Drops a stale copy of a session from [accountId]'s vault, beside a
  /// newer session of that account: its vaulted token and credentials only.
  /// Both are attempted; the first failure is thrown.
  Future<void> _clearStaleVaultCopyUnlocked(String accountId) async {
    if (_sessionLeftInVaultFor == accountId) _sessionLeftInVaultFor = null;
    Object? firstError;
    StackTrace? firstStackTrace;
    for (final delete in [
      () => _secureCredentialStorage.deleteServerToken(accountId),
      () => _secureCredentialStorage.deleteServerCredentials(accountId),
    ]) {
      try {
        await delete();
      } catch (error, stackTrace) {
        firstError ??= error;
        firstStackTrace ??= stackTrace;
      }
    }
    if (firstError != null) {
      Error.throwWithStackTrace(firstError, firstStackTrace!);
    }
  }

  Future<void> _clearActiveAccountAuthDataUnlocked({
    void Function(StoredBrowserSignInSession session)? onBrowserSessionDropped,
  }) async {
    Object? firstError;
    StackTrace? firstStackTrace;

    Future<void> attempt(Future<void> Function() operation) async {
      try {
        await operation();
      } catch (error, stackTrace) {
        firstError ??= error;
        firstStackTrace ??= stackTrace;
      }
    }

    await _serverConfigsLock.synchronized(() async {
      Future<(List<ServerConfig>, String?)> activeAccount() async {
        final configs =
            await _getServerConfigsStrictUnlockedBypassingSuppression();
        return (
          configs,
          _effectiveActiveServerId(
            configs: configs,
            rawActiveServerId: _rawStoredActiveServerId(
              bypassReadSuppression: true,
            ),
          ),
        );
      }

      // A saved sign-in the live slots hold for another account is filed
      // under it first, so that account is not signed out with this one.
      // One that could not be filed stays where it is: it is not this
      // account's to delete, and the next commit files it.
      var foreignSignInKept = false;
      await attempt(() async {
        final (configs, activeId) = await activeAccount();
        if (activeId == null) return;
        try {
          await _fileForeignSavedCredentialsUnlocked(activeId, configs);
        } on _ForeignSignInNotFiled {
          foreignSignInKept = true;
          rethrow;
        }
      });
      await attempt(_deleteAuthTokenUnlocked);
      if (!foreignSignInKept) await attempt(_deleteSavedCredentialsUnlocked);
      // Like every step here, a failed read is recorded and the rest still
      // runs: the staged candidate and the cached user data go regardless.
      await attempt(() async {
        final (_, activeId) = await activeAccount();
        if (activeId == null) return;
        // Read before either delete below reaches it, and told of once one
        // of them has: the vault's cleanup deletes it too.
        StoredBrowserSignInSession? session;
        try {
          if (BrowserSignInSession.tryDecode(
                await _secureCredentialStorage.getBrowserSignInSession(
                  activeId,
                ),
              )
              case final read?) {
            session = (accountId: activeId, session: read);
          }
        } catch (_) {}
        var sessionDeleted = false;
        await attempt(() async {
          await _secureCredentialStorage.deleteBrowserSignInSession(activeId);
          sessionDeleted = true;
        });
        await attempt(() async {
          await _deleteVaultedSessionUnlocked(activeId);
          sessionDeleted = true;
        });
        if (sessionDeleted && session != null) {
          onBrowserSessionDropped?.call(session);
        }
        await attempt(
          () => _scrubServerConfigAuthArtifactsUnlocked(accountId: activeId),
        );
      });
      _stagedServerConfigCandidate = null;
    });
    await attempt(_clearUserScopedCacheEntries);
    // Every step above is attempted, so this runs however they went.
    _sessionRevocationRevision++;
    if (firstError != null) {
      Error.throwWithStackTrace(firstError!, firstStackTrace!);
    }
  }

  /// Revokes the proxy cookies captured for [accountId], or for every
  /// account, on every route of their servers. Scrubbing the projected
  /// configs would reach only the routes in use. The registry never stores a
  /// legacy apiKey, so the cookies are all there is to revoke.
  ///
  /// After a wipe whose delete failed, the old registry is still stored,
  /// cookies and all, under the one writes build on: written over, the wipe
  /// is finished.
  Future<void> _scrubServerConfigAuthArtifactsUnlocked({
    String? accountId,
  }) async {
    final registry = await _registryForWriteUnlocked();
    final scrubbed = registry.withoutCapturedHeaders(accountId: accountId);
    if (scrubbed != registry || _registryLeftByWipe != null) {
      await _saveRegistryUnlocked(
        scrubbed,
        authorizeReads: false,
        checkRoutes: false,
      );
    }
  }

  /// Adds the browser sign-in sessions it deletes to [droppedBrowserSessions].
  Future<void> _clearAuthDataUnlocked(
    List<StoredBrowserSignInSession> droppedBrowserSessions,
  ) async {
    Object? firstError;
    StackTrace? firstStackTrace;

    Future<void> attempt(Future<void> Function() operation) async {
      try {
        await operation();
      } catch (error, stackTrace) {
        firstError ??= error;
        firstStackTrace ??= stackTrace;
      }
    }

    await _serverConfigsLock.synchronized(() async {
      // Keep every fail-closed leg independent: platform storage can fail for
      // one key while the other secret and the sanitized owner remain writable.
      await attempt(_deleteAuthTokenUnlocked);
      await attempt(_deleteSavedCredentialsUnlocked);
      // The vault too, and not only the active token: leaving another
      // server's session in the keychain would make "sign out" untrue, and
      // switching back would silently resurrect a session the user believed
      // they had ended. `_clearAllUnlocked` gets this for free through
      // `clearAll`, which wipes the whole store; this path is selective and
      // has to say so.
      await attempt(_secureCredentialStorage.deleteAllServerTokens);
      await attempt(_secureCredentialStorage.deleteAllServerCredentials);
      // Read first, to be revoked once deleted. Unread, they are deleted all
      // the same.
      var browserSessions = const <String, String>{};
      try {
        browserSessions = await _secureCredentialStorage
            .browserSignInSessions();
      } catch (error) {
        DebugLogger.warning(
          'browser-sessions-unread-before-clear',
          scope: 'storage/optimized',
          data: {'errorType': error.runtimeType.toString()},
        );
      }
      // Each told of once deleted, and tried again for one a passing refusal
      // kept.
      void tell(String accountId) {
        final payload = browserSessions[accountId];
        if (BrowserSignInSession.tryDecode(payload) case final session?) {
          droppedBrowserSessions.add((accountId: accountId, session: session));
        }
      }

      try {
        await _secureCredentialStorage.deleteAllBrowserSignInSessions(
          onDeleted: tell,
        );
      } catch (_) {
        await attempt(
          () => _secureCredentialStorage.deleteAllBrowserSignInSessions(
            onDeleted: tell,
          ),
        );
      }
      await attempt(_scrubServerConfigAuthArtifactsUnlocked);
      _stagedServerConfigCandidate = null;
    });
    await attempt(_clearUserScopedCacheEntries);
    _sessionRevocationRevision++;
    if (firstError != null) {
      Error.throwWithStackTrace(firstError!, firstStackTrace!);
    }
  }

  Future<void> clearAll() async {
    try {
      await _authStateLock.synchronized(
        () => _serverConfigsLock.synchronized(
          () => _clearAllUnlocked(
            preserveServerDetails: false,
            preserveLogoutFence: false,
          ),
        ),
      );

      DebugLogger.log('All storage cleared', scope: 'storage/optimized');
    } catch (error) {
      DebugLogger.log(
        'Failed to clear all storage: $error',
        scope: 'storage/optimized',
      );
      rethrow;
    }
  }

  /// Clears all app data if [canClear] still owns the authenticated session.
  ///
  /// When [preserveServerDetails] is true, only sanitized Open WebUI
  /// connection settings are restored after the broad wipe. Authentication
  /// artifacts, app preferences, Direct profiles, and Hermes credentials are
  /// always removed.
  Future<bool> clearAllIf({
    required bool Function() canClear,
    required bool preserveServerDetails,
  }) async {
    try {
      final cleared = await _authStateLock.synchronized(
        () => _serverConfigsLock.synchronized(() async {
          if (!canClear()) return false;
          await _clearAllUnlocked(
            preserveServerDetails: preserveServerDetails,
            preserveLogoutFence: true,
          );
          return true;
        }),
      );
      if (cleared) {
        DebugLogger.log(
          preserveServerDetails
              ? 'All storage cleared; server details restored'
              : 'All storage cleared',
          scope: 'storage/optimized',
        );
      }
      return cleared;
    } catch (error) {
      DebugLogger.log(
        'Failed to clear all storage: $error',
        scope: 'storage/optimized',
      );
      rethrow;
    }
  }

  Future<void> _clearAllUnlocked({
    required bool preserveServerDetails,
    required bool preserveLogoutFence,
  }) async {
    Object? firstError;
    StackTrace? firstStackTrace;

    Future<void> attempt(Future<void> Function() operation) async {
      try {
        await operation();
      } catch (error, stackTrace) {
        firstError ??= error;
        firstStackTrace ??= stackTrace;
      }
    }

    final initiatingServerId = _rawStoredActiveServerId(
      bypassReadSuppression: true,
    );
    var retainedRegistry = OpenWebUiRegistry.empty;
    var retainedSelection = const <String, String>{};
    String? retainedActiveServerId;
    if (preserveServerDetails) {
      await attempt(() async {
        // After an earlier wipe whose delete failed, what it meant to leave,
        // not the old registry still stored.
        retainedRegistry = _retainNonSecretServerDetails(
          _registryLeftByWipe ??
              await _getRegistryStrictUnlocked(bypassReadSuppression: true),
        );
        retainedSelection = Map.of(_endpointSelection());
        retainedActiveServerId = _effectiveActiveServerId(
          configs: retainedRegistry.projectAll(),
          rawActiveServerId: initiatingServerId,
        );
      });
    }

    // Fence every pre-wipe ownership snapshot before the first mutation.
    _authTokenReadSuppressed = true;
    _savedCredentialsReadSuppressed = true;
    _serverConfigsReadSuppressed = true;
    _activeServerIdReadSuppressed = true;
    _serverOwnershipRevision++;
    _stagedServerConfigCandidate = null;

    // Keep every fail-closed mutation independent. An individual Keychain
    // failure must not prevent the later broad wipe.
    await attempt(_deleteAuthTokenUnlocked);
    await attempt(_deleteSavedCredentialsUnlocked);
    await attempt(_scrubServerConfigAuthArtifactsUnlocked);

    try {
      await attempt(
        () => _withDatabase<void>(
          (database) => Future.wait([
            database.appCacheDao.deleteKeys(_allCacheKeys),
            database.attachmentQueueDao.clearAll(),
          ]),
          expectedServerId: initiatingServerId,
        ),
      );
      await attempt(
        () => PreferencesStore.clear(
          preserve: {
            PreferenceKeys.hiveToPrefsMigrationV1,
            if (preserveLogoutFence) PreferenceKeys.incompleteLogoutFence,
          },
        ),
      );
      await attempt(_secureCredentialStorage.clearAll);
      await attempt(_cachesBox.clear);
      await attempt(_attachmentQueueBox.clear);
      await attempt(() async {
        final migrationVersion =
            _metadataBox.get(HiveStoreKeys.migrationVersion) as int?;
        await _metadataBox.clear();
        if (migrationVersion != null) {
          await _metadataBox.put(
            HiveStoreKeys.migrationVersion,
            migrationVersion,
          );
        }
      });
    } finally {
      // A partially successful platform wipe must never expose stale secure
      // data again during this process.
      _cacheManager.clear();
      _authTokenReadSuppressed = true;
      _savedCredentialsReadSuppressed = true;
      _serverConfigsReadSuppressed = true;
      _activeServerIdReadSuppressed = true;
      _cacheManager.write<String>(_authTokenKey, null, ttl: _authTokenTtl);
      _cacheManager.write<bool>(
        'has_credentials',
        false,
        ttl: _credentialsFlagTtl,
      );
      _selectedEndpoints = null;
      _cacheRegistry(OpenWebUiRegistry.empty);
      _registryLeftByWipe = retainedRegistry;
      _cacheActiveServerId(null);
    }

    if (preserveServerDetails) {
      var configsRestored = false;
      var activeIdRestored = false;
      await attempt(() async {
        // Every route is kept, so each server stays on the one it was
        // reached through. Only for this run: the launch hint went with the
        // other preferences, and the next launch probes again.
        _selectedEndpoints = Map.of(retainedSelection)
          ..removeWhere(
            (serverId, endpointId) =>
                retainedRegistry.server(serverId)?.endpoint(endpointId) == null,
          );
        await _saveRegistryUnlocked(
          retainedRegistry,
          authorizeReads: false,
          checkRoutes: false,
        );
        configsRestored = true;
      });
      await attempt(() async {
        // The sign-out wipe holds the preference write barrier; this restore
        // is part of that wipe, like the keys PreferencesStore.clear keeps.
        await _writeActiveServerIdWithoutConfigSync(
          retainedActiveServerId,
          bypassAppDataClearBarrier: true,
        );
        activeIdRestored = true;
      });
      if (configsRestored && activeIdRestored) {
        _serverConfigsReadSuppressed = false;
        _activeServerIdReadSuppressed = false;
        _cacheActiveServerId(retainedActiveServerId);
      } else {
        _serverConfigsReadSuppressed = true;
        _activeServerIdReadSuppressed = true;
      }
    }

    _sessionRevocationRevision++;
    if (firstError != null) {
      Error.throwWithStackTrace(firstError!, firstStackTrace!);
    }
  }

  Future<bool> isSecureStorageAvailable() async {
    return _secureCredentialStorage.isSecureStorageAvailable();
  }

  String? _normalizeServerId(String? serverId) {
    if (serverId == null || serverId.isEmpty) {
      return null;
    }
    return serverId;
  }

  ({bool hasCachedId, String? rawServerId}) _readActiveServerIdState() {
    if (_activeServerIdReadSuppressed) {
      return (hasCachedId: true, rawServerId: null);
    }
    final (hit: hasCachedId, value: cachedId) = _cacheManager.lookup<String>(
      _activeServerIdKey,
    );
    return (
      hasCachedId: hasCachedId,
      rawServerId: hasCachedId
          ? cachedId
          : PreferencesStore.getString(_activeServerIdKey),
    );
  }

  List<ServerConfig>? _readCachedServerConfigs() {
    if (_serverConfigsReadSuppressed) return const <ServerConfig>[];
    final (hit: hasCachedConfigs, value: cachedConfigs) = _cacheManager
        .lookup<List<ServerConfig>>(_serverConfigsCacheKey);
    return hasCachedConfigs ? cachedConfigs : null;
  }

  ({bool didValidate, String? serverId}) _validateServerIdAgainstConfigs(
    String? serverId,
    List<ServerConfig>? configs,
  ) {
    final normalizedServerId = _normalizeServerId(serverId);
    if (normalizedServerId == null) {
      return (didValidate: true, serverId: null);
    }
    if (configs == null) {
      return (didValidate: false, serverId: null);
    }

    final hasMatch = configs.any((config) => config.id == normalizedServerId);
    return (didValidate: true, serverId: hasMatch ? normalizedServerId : null);
  }

  String? _finalizeValidatedActiveServerId({
    required String? rawServerId,
    required ({bool didValidate, String? serverId}) validation,
    bool cacheWhenUnchanged = false,
  }) {
    if (!validation.didValidate) {
      return null;
    }

    final validatedServerId = validation.serverId;
    if (cacheWhenUnchanged || validatedServerId != rawServerId) {
      _cacheActiveServerId(validatedServerId);
    }
    return validatedServerId;
  }

  Future<String?> _resolveValidatedActiveServerIdUnlocked({
    required String? rawServerId,
    bool cacheWhenUnchanged = false,
  }) async {
    var validation = _validateServerIdAgainstConfigs(
      rawServerId,
      _readCachedServerConfigs(),
    );
    if (!validation.didValidate) {
      validation = _validateServerIdAgainstConfigs(
        rawServerId,
        await _getServerConfigsStrictRetryingUnlocked(),
      );
    }
    return _finalizeValidatedActiveServerId(
      rawServerId: rawServerId,
      validation: validation,
      cacheWhenUnchanged: cacheWhenUnchanged,
    );
  }

  T? _decodeJsonObject<T>(
    Object? stored,
    T? Function(Map<String, dynamic> json) fromJson,
  ) {
    final json = _decodeJsonMap(stored);
    if (json == null) {
      return null;
    }
    return fromJson(json);
  }

  Map<String, dynamic>? _decodeJsonMap(Object? stored) {
    if (stored is String) {
      final decoded = jsonDecode(stored);
      if (decoded is Map) {
        return Map<String, dynamic>.from(decoded);
      }
      return null;
    }
    if (stored is Map<String, dynamic>) {
      return stored;
    }
    if (stored is Map) {
      return Map<String, dynamic>.from(stored);
    }
    return null;
  }

  void _cacheRegistry(OpenWebUiRegistry registry) {
    final configs = registry.projectAll(
      selectedEndpoints: _endpointSelection(),
    );
    _cacheManager.write('server_config_count', configs.length);
    _cacheManager.write(_registryCacheKey, registry, ttl: _serverConfigsTtl);
    _cacheManager.write(
      _serverConfigsCacheKey,
      List<ServerConfig>.unmodifiable(configs),
      ttl: _serverConfigsTtl,
    );
  }

  void _cacheActiveServerId(String? serverId) {
    _cacheManager.write(_activeServerIdKey, serverId, ttl: _serverIdTtl);
  }

  // ---------------------------------------------------------------------------
  // Cache helpers
  // ---------------------------------------------------------------------------
  void clearCache() {
    _cacheManager.clear();
    DebugLogger.log('Storage cache cleared', scope: 'storage/optimized');
  }

  SocketTransportAvailability? _transportFromJson(Map<String, dynamic> json) {
    try {
      return SocketTransportAvailability.fromJson(json);
    } catch (_) {
      return null;
    }
  }

  // ---------------------------------------------------------------------------
  // Legacy migration hooks (no-op)
  // ---------------------------------------------------------------------------
  Future<void> migrateFromLegacyStorage() async {
    try {
      DebugLogger.log(
        'Starting migration from legacy storage',
        scope: 'storage/optimized',
      );
      DebugLogger.log(
        'Legacy storage migration completed',
        scope: 'storage/optimized',
      );
    } catch (error) {
      DebugLogger.log(
        'Legacy storage migration failed: $error',
        scope: 'storage/optimized',
      );
    }
  }

  Map<String, dynamic> getStorageStats() {
    return _cacheManager.stats();
  }
}

List<Map<String, dynamic>> _decodeStoredJsonListWorker(
  Map<String, dynamic> payload,
) {
  final stored = payload['stored'];
  if (stored is String) {
    final decoded = jsonDecode(stored);
    if (decoded is List) {
      return decoded
          .whereType<Map>()
          .map((item) => Map<String, dynamic>.from(item))
          .toList();
    }
    return <Map<String, dynamic>>[];
  }

  if (stored is List) {
    return stored
        .whereType<Map>()
        .map((item) => Map<String, dynamic>.from(item))
        .toList();
  }

  return <Map<String, dynamic>>[];
}

/// The saved servers or accounts changed after a caller read them: what it
/// was about to stage was made from what was saved before.
final class ServerConfigsChangedException implements Exception {
  const ServerConfigsChangedException();

  @override
  String toString() => 'The saved servers changed meanwhile.';
}
