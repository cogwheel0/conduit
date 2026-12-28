import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:conduit_core/conduit_core.dart';
import 'package:drift/drift.dart'
    show OpeningDetails, QueryExecutor, QueryExecutorUser;
import 'package:drift/native.dart' show NativeDatabase;
import 'package:meta/meta.dart';
import 'package:path/path.dart' as p;

import 'package:conduit_core/features/chat/composer/stored_composer_item.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/utils/debug_logger.dart';

import 'app_database.dart';

/// Owns the per-server [AppDatabase] lifecycle (CDT-RFC-001 §6, D-08).
///
/// One database is active at a time. A database retired by a server switch is
/// normally closed immediately, but a scoped [DatabaseLifetimeLease] keeps it
/// alive until the asynchronous write that owns the lease has settled. This
/// lets the next server become active without invalidating in-flight durable
/// work for the previous server.
class DatabaseManager {
  /// Production code passes [opener]; the host decides where database files
  /// live. [databaseDirectory] and [openDatabase] remain individual
  /// test seams and win over [opener] when both are supplied.
  ///
  /// [opener] is a callback rather than an instance so that constructing a
  /// manager never resolves the port. Opening a database used to be the first
  /// thing that touched `path_provider`, and several tests read the manager
  /// provider without ever opening anything.
  ///
  /// Omitting all three is legal at construction time and fails only if the
  /// manager is actually used, which keeps a test that overrides just one of
  /// them from having to supply the others.
  ///
  /// A manager whose [databaseFileName] names files another way passes
  /// [databaseFilePattern] to match them (group 1 the file name, as
  /// [databaseFileName] gives it) and its own [pendingWipeKey], so its
  /// sweeps and pending wipes never touch another manager's files.
  DatabaseManager({
    DatabaseOpenerPort Function()? opener,
    Future<Directory> Function()? databaseDirectory,
    AppDatabase Function(String fileName)? openDatabase,
    String Function(String serverId)? databaseFileName,
    RegExp? databaseFilePattern,
    String pendingWipeKey = PreferenceKeys.pendingAccountDatabaseWipe,
  }) : _databaseDirectory =
           databaseDirectory ??
           (opener != null
               ? (() => opener().databaseDirectory())
               : () => _missingOpener('databaseDirectory')),
       _openDatabase =
           openDatabase ??
           (opener != null
               ? ((fileName) => AppDatabase(opener().open(fileName)))
               : (_) => _missingOpener('openDatabase')),
       _databaseFileName = databaseFileName ?? fileNameFor,
       _databaseFilePattern = databaseFilePattern ?? _serverDatabaseFile,
       _pendingWipeKey = pendingWipeKey;

  static final _deletions = StreamController<void>.broadcast();

  /// A database was deleted, by any manager.
  static Stream<void> get deletions => _deletions.stream;

  static Never _missingOpener(String seam) => throw StateError(
    'DatabaseManager needs a DatabaseOpenerPort (or an explicit $seam). '
    'The Flutter app wires one in main.dart; the daemon wires its own.',
  );

  final Future<Directory> Function() _databaseDirectory;
  final AppDatabase Function(String fileName) _openDatabase;
  final String Function(String serverId) _databaseFileName;
  final RegExp _databaseFilePattern;
  final String _pendingWipeKey;

  _ManagedDatabase? _active;
  final Map<_ManagedDatabase, Future<void>> _explicitCloseOperations =
      Map<_ManagedDatabase, Future<void>>.identity();
  final Map<String, _ManagedDatabase> _failedExplicitCloses =
      <String, _ManagedDatabase>{};
  final Map<String, _ManagedDatabase> _retired = <String, _ManagedDatabase>{};
  final Map<String, _ManagedDatabase> _draining = <String, _ManagedDatabase>{};
  final Map<String, _ManagedDatabase> _closing = <String, _ManagedDatabase>{};
  final Map<AppDatabase, _ManagedDatabase> _byDatabase =
      Map<AppDatabase, _ManagedDatabase>.identity();
  // Reverse ownership must outlive the operational map. `_byDatabase` is
  // removed immediately before physical close so no new lease can start, but
  // detached callbacks can still hold the executor and must never reinterpret
  // it as an unmanaged test database. Expando keeps that provenance without
  // retaining closed database objects.
  final Expando<String> _stableServerIdByDatabase = Expando<String>(
    'managed database server id',
  );
  final Map<String, String> _fileOwners = <String, String>{};
  final Map<String, _FailedDatabaseClose> _closeFailures =
      <String, _FailedDatabaseClose>{};
  final Map<String, _FailedCloseRetryOperation> _failedCloseRetryOperations =
      <String, _FailedCloseRetryOperation>{};
  final Map<String, Future<void>> _pendingDeletions = <String, Future<void>>{};
  final Map<String, String> _deletingFileOwners = <String, String>{};
  Future<void>? _serverDatabasesDeletion;

  /// The closed databases that are read now ([_readAsItIs]), by file name.
  final Map<String, Future<void>> _reading = <String, Future<void>>{};

  /// The file names [_serverDatabasesDeletion] deletes; null for all.
  Set<String>? _serverDatabasesDeletionOnly;

  /// The database files a full sign-out is to delete, which stay closed
  /// until they are gone: null when there are none, and `files` null for every
  /// account database. Recorded in preferences too, for the next start.
  ({Set<String>? files})? _pendingWipe;
  Future<void>? _pendingWipeFinish;

  /// Sync, lazy-open accessor for [server]'s database.
  AppDatabase openFor(ServerConfig server) => openForServerId(server.id);

  /// Attempts to open [server]'s database without surfacing an expected
  /// lifecycle transition as a synchronous error.
  ///
  /// A rapid A -> B -> A switch can request A while its first executor is
  /// still closing. Opening another executor would race SQLite teardown, while
  /// a synchronous caller cannot await it. In that case this returns
  /// [DatabaseOpenDeferred] with the future after which the caller may retry.
  DatabaseOpenAttempt openForIfReady(ServerConfig server) =>
      openForServerIdIfReady(server.id);

  /// Server-id form of [openForIfReady].
  DatabaseOpenAttempt openForServerIdIfReady(String serverId) {
    final sweep = _serverDatabasesDeletion;
    if (sweep != null) {
      return DatabaseOpenDeferred(sweep);
    }
    if (_heldForPendingWipe(serverId)) {
      return DatabaseOpenDeferred(_afterPendingWipe());
    }
    final deletion = _pendingDeletions[serverId];
    if (deletion != null) {
      return DatabaseOpenDeferred(deletion);
    }
    final failedCloseRetry = _failedCloseRetryOperations[serverId];
    if (failedCloseRetry != null) {
      return DatabaseOpenDeferred(failedCloseRetry.outcome.then<void>((_) {}));
    }
    final draining = _draining[serverId];
    if (draining != null) {
      return DatabaseOpenDeferred(draining.closed.future);
    }
    final closing = _closing[serverId];
    if (closing != null) {
      return DatabaseOpenDeferred(closing.closed.future);
    }
    final reading = _reading[_databaseFileName(serverId)];
    if (reading != null) return DatabaseOpenDeferred(reading);
    return DatabaseOpenReady(openForServerId(serverId));
  }

  /// Sync, lazy-open accessor when only the stable server id is available.
  ///
  /// Reactive callers that can tolerate temporary unavailability should use
  /// [openForServerIdIfReady]. This strict accessor intentionally rejects an
  /// overlapping close so non-reactive code cannot create a second executor
  /// for the same SQLite file.
  AppDatabase openForServerId(String serverId) {
    if (_serverDatabasesDeletion != null) {
      throw StateError('Every server database is being deleted.');
    }
    if (_heldForPendingWipe(serverId)) {
      throw StateError('Database for logical id $serverId awaits deletion.');
    }
    final fileName = _databaseFileName(serverId);
    final deletingOwner = _deletingFileOwners[fileName];
    if (deletingOwner != null) {
      throw StateError(
        'Database file $fileName is being deleted for logical id '
        '$deletingOwner.',
      );
    }
    if (_draining.containsKey(serverId)) {
      throw StateError(
        'Database for logical id $serverId is waiting for active leases to '
        'close.',
      );
    }
    if (_failedCloseRetryOperations.containsKey(serverId)) {
      throw StateError(
        'Database for logical id $serverId is retrying a failed close.',
      );
    }
    final closing = _closing[serverId];
    if (closing != null) {
      throw StateError('Database for logical id $serverId is still closing.');
    }
    final closeFailure = _closeFailures[serverId];
    if (closeFailure != null && !closeFailure.entry.closed.isCompleted) {
      // Do not reuse an executor until the failed close attempt has completely
      // unwound. In practice this window is only the close chain's finalizer,
      // but preserving it makes the ownership transition explicit.
      Error.throwWithStackTrace(closeFailure.error, closeFailure.stackTrace);
    }
    final owner = _fileOwners[fileName];
    if (owner != null && owner != serverId) {
      throw StateError(
        'Database file $fileName is already owned by logical id $owner.',
      );
    }

    final active = _active;
    if (active != null && active.serverId == serverId) {
      return active.database;
    }
    if (active != null) {
      _active = null;
      _retire(active);
    }

    // A failed close does not prove that the executor released its file. Reuse
    // that exact executor instead of opening a second connection to the same
    // path. If the executor was left unusable by the failed close, its next
    // operation will surface that concrete error and deleteFor can still retry
    // the close without unlinking the file prematurely.
    if (closeFailure != null &&
        identical(_closeFailures[serverId], closeFailure)) {
      _closeFailures.remove(serverId);
      final recovered = closeFailure.entry;
      if (identical(_failedExplicitCloses[serverId], recovered)) {
        _failedExplicitCloses.remove(serverId);
      }
      recovered.resetAfterFailedClose(isRetired: false, closeRequested: false);
      _active = recovered;
      _byDatabase[recovered.database] = recovered;
      DebugLogger.log(
        'reuse-after-close-failure',
        scope: 'db/manager',
        data: {'serverId': serverId},
      );
      return recovered.database;
    }

    // A leased database remains a valid connection while retired. Reuse that
    // exact instance when the user switches back before its lease is released.
    final retained = _retired.remove(serverId);
    if (retained != null && !retained.isClosing) {
      retained.isRetired = false;
      _active = retained;
      DebugLogger.log(
        'reuse-retained',
        scope: 'db/manager',
        data: {'serverId': serverId, 'leases': retained.leaseCount},
      );
      return retained.database;
    }

    DebugLogger.log('open', scope: 'db/manager', data: {'serverId': serverId});
    final claimedFile = owner == null;
    if (claimedFile) _fileOwners[fileName] = serverId;
    late final AppDatabase db;
    try {
      db = _openDatabase(fileName);
    } catch (_) {
      if (claimedFile) _fileOwners.remove(fileName);
      rethrow;
    }
    final entry = _ManagedDatabase(serverId: serverId, database: db);
    _active = entry;
    _byDatabase[db] = entry;
    _stableServerIdByDatabase[db] = serverId;
    return db;
  }

  /// Acquires a lifetime lease when [database] is owned by this manager.
  ///
  /// Provider tests often override an [AppDatabase] without its manager, so
  /// callers may use this best-effort form and receive `null`. Production
  /// databases opened by [openForServerId] always return a lease.
  DatabaseLifetimeLease? tryAcquireLease(AppDatabase database) {
    final entry = _byDatabase[database];
    if (entry == null ||
        entry.isClosing ||
        entry.closeRequested ||
        _pendingDeletions.containsKey(entry.serverId)) {
      return null;
    }
    entry.leaseCount += 1;
    DebugLogger.log(
      'lease-acquired',
      scope: 'db/manager',
      data: {'serverId': entry.serverId, 'leases': entry.leaseCount},
    );
    return DatabaseLifetimeLease._(this, entry);
  }

  /// Stable logical owner for every database instance opened by this manager.
  ///
  /// This intentionally remains available while and after physical close.
  /// Callers use a non-null value to require a fresh [tryAcquireLease]; a
  /// closing executor must never fall through an "unmanaged test database"
  /// compatibility path merely because its operational entry was removed.
  String? serverIdForDatabase(AppDatabase database) =>
      _byDatabase[database]?.serverId ?? _stableServerIdByDatabase[database];

  /// Closes the database that is active when this call begins and joins any
  /// unresolved explicit close/retry work already owned by this manager.
  ///
  /// Existing lifetime leases may finish, but this future does not complete
  /// until that exact executor has physically closed. If its close fails, a
  /// subsequent call retries the same executor without requiring a reopen.
  Future<void> closeActive() {
    final target = _active;
    if (target != null) {
      _active = null;
      _requestClose(target, reason: 'close-active');
      _trackExplicitClose(target);
    }

    return _settleOutstandingExplicitCloses();
  }

  /// Closes every database this manager holds, for a shutdown, and
  /// completes once each has physically closed: the active one, as
  /// [closeActive] closes it; each one a switch retired while it was leased,
  /// which waits for its leases as the active one does; and those already
  /// draining or closing. One whose close failed earlier is closed once more.
  /// Every close settles before a failure is thrown.
  Future<void> closeAll() {
    final targets = <_ManagedDatabase>[
      ?_active,
      ..._retired.values,
      ..._draining.values,
      ..._closing.values,
    ];
    _active = null;
    for (final entry in targets) {
      _requestClose(entry, reason: 'close-all');
      _trackExplicitClose(entry);
    }
    for (final MapEntry(key: serverId, value: failure)
        in _closeFailures.entries) {
      _failedExplicitCloses[serverId] ??= failure.entry;
    }
    return _settleOutstandingExplicitCloses();
  }

  Future<void> _settleOutstandingExplicitCloses() {
    final operations = <Future<void>>[];
    final explicitlyClosing = Set<_ManagedDatabase>.identity();
    for (final entry in _explicitCloseOperations.entries) {
      explicitlyClosing.add(entry.key);
      operations.add(entry.value);
    }
    final joinedRetryServers = <String>{};
    for (final operation in _failedCloseRetryOperations.values) {
      joinedRetryServers.add(operation.serverId);
      operations.add(
        _observeFailedCloseRetry(operation, recordExplicitFailure: true),
      );
    }
    final failures = Map<String, _ManagedDatabase>.of(_failedExplicitCloses);
    for (final entry in failures.entries) {
      if (explicitlyClosing.contains(entry.value) ||
          joinedRetryServers.contains(entry.key)) {
        continue;
      }
      final failure = _closeFailures[entry.key];
      if (failure == null || !identical(failure.entry, entry.value)) {
        if (identical(_failedExplicitCloses[entry.key], entry.value)) {
          _failedExplicitCloses.remove(entry.key);
        }
        continue;
      }
      final retry = _retryFailedCloseOperation(
        entry.key,
        failure,
        reason: 'close-active-retry',
      );
      joinedRetryServers.add(entry.key);
      operations.add(
        _observeFailedCloseRetry(retry, recordExplicitFailure: true),
      );
    }
    // A Future<void>, not the List the wait yields: a caller's catchError
    // handler returns nothing.
    return operations.isEmpty
        ? Future<void>.value()
        : Future.wait<void>(operations).then((_) {});
  }

  Future<void> _trackExplicitClose(_ManagedDatabase target) {
    final existing = _explicitCloseOperations[target];
    if (existing != null) return existing;
    late final Future<void> tracked;
    tracked = _awaitExplicitClose(target).whenComplete(() {
      if (identical(_explicitCloseOperations[target], tracked)) {
        _explicitCloseOperations.remove(target);
      }
    });
    _explicitCloseOperations[target] = tracked;
    return tracked;
  }

  Future<void> _awaitExplicitClose(_ManagedDatabase target) async {
    final outcome = await target.closeOutcome.future;
    final error = outcome.error;
    if (error != null) {
      _failedExplicitCloses[target.serverId] = target;
      Error.throwWithStackTrace(error, outcome.stackTrace!);
    }
    if (identical(_failedExplicitCloses[target.serverId], target)) {
      _failedExplicitCloses.remove(target.serverId);
    }
  }

  /// Closes the active database when it belongs to [serverId], then deletes
  /// the database file plus its rollback-journal, `-wal`, and `-shm` siblings.
  ///
  /// `drift_flutter`'s `driftDatabase(name:)` stores the file as
  /// `<directory>/<name>.sqlite` (verified against drift_flutter 0.x
  /// `_openConnection`); WAL mode produces `.sqlite-wal` / `.sqlite-shm`
  /// siblings. NativeDatabase can also use SQLite's default rollback journal,
  /// which leaves a `.sqlite-journal` sibling after an unclean shutdown.
  Future<void> deleteFor(String serverId) {
    final pending = _pendingDeletions[serverId];
    if (pending != null) return pending;

    final fileName = _databaseFileName(serverId);
    final deletingOwner = _deletingFileOwners[fileName];
    if (deletingOwner != null) {
      return Future<void>.error(
        StateError(
          'Cannot delete database file $fileName while it is being deleted '
          'for logical id $deletingOwner.',
        ),
      );
    }

    final completer = Completer<void>();
    final deletion = completer.future;
    _pendingDeletions[serverId] = deletion;
    _deletingFileOwners[fileName] = serverId;
    unawaited(
      _runDeletion(
        serverId: serverId,
        fileName: fileName,
        deletion: deletion,
        completer: completer,
      ),
    );
    return deletion;
  }

  Future<void> _runDeletion({
    required String serverId,
    required String fileName,
    required Future<void> deletion,
    required Completer<void> completer,
  }) async {
    try {
      await _deleteFor(serverId, fileName);
      completer.complete();
      _deletions.add(null);
    } catch (error, stackTrace) {
      completer.completeError(error, stackTrace);
    } finally {
      if (identical(_pendingDeletions[serverId], deletion)) {
        _pendingDeletions.remove(serverId);
      }
      if (_deletingFileOwners[fileName] == serverId) {
        _deletingFileOwners.remove(fileName);
      }
    }
  }

  Future<void> _deleteFor(String serverId, String fileName) async {
    final owner = _fileOwners[fileName];
    if (owner != null && owner != serverId) {
      throw StateError(
        'Cannot delete database file $fileName owned by logical id $owner.',
      );
    }

    final priorFailure = _closeFailures[serverId];
    if (priorFailure != null) {
      await _retryFailedClose(serverId, priorFailure);
    }

    _ManagedDatabase? target;
    final active = _active;
    if (active?.serverId == serverId) {
      _active = null;
      target = active;
    } else {
      target =
          _retired.remove(serverId) ??
          _draining[serverId] ??
          _closing[serverId];
    }
    if (target != null) {
      _requestClose(target, reason: 'delete');
      // Deletion owns filesystem unlinking, but the executor close is still an
      // explicit manager operation. Register it so a concurrent closeActive()
      // joins this exact physical outcome instead of reporting success while
      // the deletion-owned close can still fail.
      await _trackExplicitClose(target);
    }

    // Only this logical database can own this file. Unrelated server databases
    // close independently, so a stuck executor for A cannot block deleting B.
    final closeFailure = _closeFailures[serverId];
    if (closeFailure != null) {
      Error.throwWithStackTrace(closeFailure.error, closeFailure.stackTrace);
    }
    final directory = await _databaseDirectory();
    final base = p.join(directory.path, '$fileName.sqlite');
    for (final path in [base, '$base-journal', '$base-wal', '$base-shm']) {
      final file = File(path);
      if (await file.exists()) {
        await file.delete();
      }
    }
    if (owner == serverId) _fileOwners.remove(fileName);
    DebugLogger.log(
      'deleted',
      scope: 'db/manager',
      data: {'serverId': serverId},
    );
  }

  /// Deletes the database of every server, open or not: each [fileNameFor]
  /// file in the database directory with its rollback-journal, `-wal` and
  /// `-shm` siblings. Nothing else there is touched, the direct-local
  /// database included. No database opens until this has finished.
  ///
  /// It needs no list of servers, so a full sign-out also removes databases
  /// whose accounts can no longer be read or were already forgotten. With
  /// [only], just the databases of those file names go.
  Future<void> deleteAllServerDatabases({Set<String>? only}) {
    final running = _serverDatabasesDeletion;
    final runningOnly = _serverDatabasesDeletionOnly;
    if (running != null &&
        (runningOnly == null ||
            (only != null && runningOnly.containsAll(only)))) {
      return running;
    }
    // A narrower sweep is running: this one follows it rather than reporting
    // its success, and no database opens in between.
    final deletion = running == null
        ? _deleteAllServerDatabases(only)
        : running
              .then<void>((_) {}, onError: (_, _) {})
              .then((_) => _deleteAllServerDatabases(only));
    late final Future<void> sweep;
    sweep = deletion.whenComplete(() {
      if (identical(_serverDatabasesDeletion, sweep)) {
        _serverDatabasesDeletion = null;
        _serverDatabasesDeletionOnly = null;
      }
    });
    _serverDatabasesDeletion = sweep;
    _serverDatabasesDeletionOnly = only == null ? null : Set.of(only);
    return sweep;
  }

  /// Records that a full sign-out is to delete [files], or could not -- every
  /// account database when null. They stay closed until [finishPendingWipe] has
  /// deleted them, in this run or, from the preference, the next.
  ///
  /// An account signed in to again in this run has the same file. Opened
  /// before the wipe finished, what it wrote would go at the next start.
  Future<void> recordPendingWipe(Set<String>? files) async {
    // Held before the preference is written, and still held when that write
    // fails: the files stay closed for this run, the safe side, and
    // [finishPendingWipe] still deletes them.
    _pendingWipe = (files: files == null ? null : Set.of(files));
    await PreferencesStore.putChecked(
      _pendingWipeKey,
      pendingAccountDatabaseWipeValue(files),
      bypassAppDataClearBarrier: true,
    );
  }

  /// Records [files] one account's sign-out could not delete, as
  /// [recordPendingWipe] does, but added to a wipe still pending rather than
  /// in its place: another account's sign-out may have left its own.
  Future<void> addPendingWipe(Set<String>? files) {
    final recorded = PreferencesStore.getString(_pendingWipeKey);
    final pending =
        _pendingWipe ??
        (recorded == null
            ? null
            : (files: pendingAccountDatabaseWipeFiles(recorded)));
    if (pending == null) return recordPendingWipe(files);
    final earlier = pending.files;
    return recordPendingWipe(
      earlier == null || files == null ? null : {...earlier, ...files},
    );
  }

  /// Takes up the wipe an earlier run recorded and did not finish.
  void resumePendingWipe() {
    final recorded = PreferencesStore.getString(_pendingWipeKey);
    if (recorded == null) return;
    _pendingWipe = (files: pendingAccountDatabaseWipeFiles(recorded));
  }

  /// Deletes the files a pending wipe names, then forgets it, unless a
  /// newer sign-out recorded another meanwhile.
  Future<void> finishPendingWipe() {
    final pending = _pendingWipe;
    if (pending == null) return Future<void>.value();
    return _pendingWipeFinish ??= () async {
      final key = _pendingWipeKey;
      final recorded = PreferencesStore.getString(key);
      try {
        await deleteAllServerDatabases(only: pending.files);
        if (recorded != null) {
          await PreferencesStore.putCheckedIf(
            key,
            null,
            canWrite: () => PreferencesStore.getString(key) == recorded,
            bypassAppDataClearBarrier: true,
          );
        }
        // The files open again only once the record is gone: one left
        // behind would delete at the next start what they hold from now on.
        if (identical(_pendingWipe, pending)) _pendingWipe = null;
      } finally {
        _pendingWipeFinish = null;
      }
    }();
  }

  /// Names the files a pending wipe of every account's has left, so that the
  /// others open. None of them is newer than the wipe: until it is named here,
  /// or over, no file is made.
  Future<void> namePendingWipe() async {
    final pending = _pendingWipe;
    if (pending == null || pending.files != null) return;
    final left = await serverDatabaseFileNames();
    if (identical(_pendingWipe, pending)) await recordPendingWipe(left);
  }

  bool _heldForPendingWipe(String serverId) {
    final pending = _pendingWipe;
    if (pending == null) return false;
    final files = pending.files;
    return files == null || files.contains(_databaseFileName(serverId));
  }

  /// What an open held by a pending wipe waits for. When the wipe fails it
  /// waits a moment more, so the retry does not spin.
  Future<void> _afterPendingWipe() => finishPendingWipe().then<void>(
    (_) {},
    onError: (Object error, StackTrace stackTrace) {
      DebugLogger.error(
        'pending-wipe-failed',
        scope: 'db/manager',
        error: error,
        stackTrace: stackTrace,
      );
      return Future<void>.delayed(const Duration(seconds: 1));
    },
  );

  Future<void> _deleteAllServerDatabases(Set<String>? only) async {
    // Databases this manager opened go through deleteFor, so their executors
    // have released the files before they are unlinked.
    for (final MapEntry(key: fileName, value: serverId)
        in _fileOwners.entries.toList()) {
      if (only == null || only.contains(fileName)) await deleteFor(serverId);
    }
    final directory = await _databaseDirectory();
    if (!await directory.exists()) return;
    final files = await directory
        .list(followLinks: false)
        .where((entity) {
          if (entity is! File) return false;
          final match = _databaseFilePattern.firstMatch(
            p.basename(entity.path),
          );
          return match != null && (only == null || only.contains(match[1]));
        })
        .toList();
    for (final file in files) {
      if (await file.exists()) await file.delete();
    }
    // Those that were open told of it as they went, the others still there.
    if (files.isNotEmpty) _deletions.add(null);
    DebugLogger.log(
      'deleted-all',
      scope: 'db/manager',
      data: {'files': files.length},
    );
  }

  Future<void> _retryFailedClose(
    String serverId,
    _FailedDatabaseClose failure,
  ) async {
    final retry = _retryFailedCloseOperation(
      serverId,
      failure,
      reason: 'delete-retry',
    );
    await _observeFailedCloseRetry(retry, recordExplicitFailure: false);
  }

  _FailedCloseRetryOperation _retryFailedCloseOperation(
    String serverId,
    _FailedDatabaseClose failure, {
    required String reason,
  }) {
    final existing = _failedCloseRetryOperations[serverId];
    if (existing != null) return existing;

    late final _FailedCloseRetryOperation operation;
    final outcome = _runFailedCloseRetry(serverId, failure, reason: reason)
        .whenComplete(() {
          if (identical(_failedCloseRetryOperations[serverId], operation)) {
            _failedCloseRetryOperations.remove(serverId);
          }
        });
    operation = _FailedCloseRetryOperation(
      serverId: serverId,
      entry: failure.entry,
      outcome: outcome,
    );
    _failedCloseRetryOperations[serverId] = operation;
    return operation;
  }

  Future<_DatabaseCloseOutcome> _runFailedCloseRetry(
    String serverId,
    _FailedDatabaseClose failure, {
    required String reason,
  }) async {
    final entry = failure.entry;

    // A failure is recorded before the attempt's completion signals settle.
    // Wait before replacing those per-attempt completers.
    if (!entry.closed.isCompleted) {
      await entry.closed.future;
    }
    if (!identical(_closeFailures[serverId], failure)) {
      final latest = _closeFailures[serverId];
      return _DatabaseCloseOutcome(
        error: latest?.error,
        stackTrace: latest?.stackTrace,
      );
    }

    entry.resetAfterFailedClose(isRetired: true, closeRequested: true);
    _requestClose(entry, reason: reason);
    return entry.closeOutcome.future;
  }

  Future<void> _observeFailedCloseRetry(
    _FailedCloseRetryOperation operation, {
    required bool recordExplicitFailure,
  }) async {
    final outcome = await operation.outcome;
    final error = outcome.error;
    if (error != null) {
      if (recordExplicitFailure) {
        _failedExplicitCloses[operation.serverId] = operation.entry;
      }
      Error.throwWithStackTrace(error, outcome.stackTrace!);
    }
    if (identical(_failedExplicitCloses[operation.serverId], operation.entry)) {
      _failedExplicitCloses.remove(operation.serverId);
    }
  }

  void _retire(_ManagedDatabase entry, {String reason = 'server-switch'}) {
    if (entry.isClosing) return;
    entry.isRetired = true;
    DebugLogger.log(
      'retire',
      scope: 'db/manager',
      data: {
        'serverId': entry.serverId,
        'leases': entry.leaseCount,
        'reason': reason,
      },
    );
    if (entry.leaseCount > 0) {
      _retired[entry.serverId] = entry;
      return;
    }
    _scheduleClose(entry, reason: reason);
  }

  void _requestClose(_ManagedDatabase entry, {required String reason}) {
    if (entry.isClosing) return;
    entry.isRetired = true;
    entry.closeRequested = true;
    _retired.remove(entry.serverId);
    _draining[entry.serverId] = entry;
    DebugLogger.log(
      'drain',
      scope: 'db/manager',
      data: {
        'serverId': entry.serverId,
        'leases': entry.leaseCount,
        'reason': reason,
      },
    );
    if (entry.leaseCount == 0) {
      _scheduleClose(entry, reason: reason);
    }
  }

  void _releaseLease(_ManagedDatabase entry) {
    if (entry.leaseCount <= 0) return;
    entry.leaseCount -= 1;
    DebugLogger.log(
      'lease-released',
      scope: 'db/manager',
      data: {'serverId': entry.serverId, 'leases': entry.leaseCount},
    );
    if (entry.leaseCount == 0 && entry.isRetired) {
      // Relinquishing a lease is bookkeeping, not a request to await physical
      // SQLite teardown. Explicit close/delete callers already await this
      // entry's closeOutcome; ordinary cache operations must not be held by a
      // slow close after their query has completed.
      _scheduleClose(entry, reason: 'last-lease-released');
    }
  }

  Future<void> _scheduleClose(
    _ManagedDatabase entry, {
    required String reason,
  }) {
    if (entry.isClosing) return entry.closed.future;
    entry.isClosing = true;
    entry.closeRequested = true;
    _closing[entry.serverId] = entry;
    if (identical(_retired[entry.serverId], entry)) {
      _retired.remove(entry.serverId);
    }
    if (identical(_draining[entry.serverId], entry)) {
      _draining.remove(entry.serverId);
    }
    _byDatabase.remove(entry.database);
    DebugLogger.log(
      'close',
      scope: 'db/manager',
      data: {'serverId': entry.serverId, 'reason': reason},
    );
    final attempt = entry.closed;
    var closeSucceeded = false;
    Object? closeError;
    StackTrace? closeStackTrace;
    unawaited(
      Future<void>.sync(() async {
            await entry.database.close();
            closeSucceeded = true;
          })
          .catchError((Object error, StackTrace stackTrace) {
            closeError = error;
            closeStackTrace = stackTrace;
            // Ordinary server switches close in the background, so keep this
            // chain settled. A later privacy-sensitive deleteFor must still
            // observe the failure and refuse to remove/certify the database.
            _closeFailures[entry.serverId] = _FailedDatabaseClose(
              entry: entry,
              error: error,
              stackTrace: stackTrace,
            );
            DebugLogger.error(
              'close-failed',
              scope: 'db/manager',
              error: error,
              stackTrace: stackTrace,
              data: {'serverId': entry.serverId},
            );
          })
          .whenComplete(() {
            if (closeSucceeded) {
              final failure = _closeFailures[entry.serverId];
              if (failure != null && identical(failure.entry, entry)) {
                _closeFailures.remove(entry.serverId);
              }
            }
            if (identical(_closing[entry.serverId], entry)) {
              _closing.remove(entry.serverId);
            }
            if (!entry.closeOutcome.isCompleted) {
              entry.closeOutcome.complete(
                _DatabaseCloseOutcome(
                  error: closeError,
                  stackTrace: closeStackTrace,
                ),
              );
            }
            if (!attempt.isCompleted) attempt.complete();
          }),
    );
    return attempt.future;
  }

  /// Filesystem-safe, collision-free encoding of [serverId].
  static String fileNameFor(String serverId) {
    final encoded = base64Url.encode(utf8.encode(serverId)).replaceAll('=', '');
    return 'server_$encoded';
  }

  /// A [fileNameFor] database file or one of its SQLite siblings.
  static final RegExp _serverDatabaseFile = RegExp(
    r'^(server_[A-Za-z0-9_-]+)\.sqlite(-journal|-wal|-shm)?$',
  );

  /// The names of the files that stored uploads and drafts need, those of
  /// accounts which are not open included.
  ///
  /// An open database is asked through its own connection: another's read lock
  /// would fail a write of it, as there is no write-ahead log. One that is
  /// closed is not opened before it is read ([openForServerIdIfReady]). It is
  /// read as it is: opening it as an [AppDatabase] would migrate it.
  Future<Set<String>> storedFileNames() async => {
    for (final fileName in await serverDatabaseFileNames())
      ...await _readAsItIs(
        fileName,
        open: (database) async => {
          for (final row in await database.attachmentQueueDao.getAll())
            p.basename(row.filePath),
          for (final item in await database.composerItemsDao.everyPayload())
            ?StoredComposerItem.keptName(item),
        },
        closed: _namesIn,
      ),
  };

  /// Whether the servers' databases, or [serverId]'s alone, hold chats and
  /// notes that their server never got. Read as [storedFileNames] is.
  Future<KeptOnlyHere> neverSent({String? serverId}) async {
    var chats = false;
    var notes = false;
    for (final fileName in await serverDatabaseFileNames()) {
      if (serverId != null && fileName != _databaseFileName(serverId)) continue;
      final found = await _readAsItIs(
        fileName,
        open: (database) async => (
          chats: await _finds(database, 'chats'),
          notes: await _finds(database, 'notes'),
        ),
        closed: (reader) async => (
          chats: await _findsIn(reader, 'chats'),
          notes: await _findsIn(reader, 'notes'),
        ),
      );
      chats |= found.chats;
      notes |= found.notes;
    }
    return (chats: chats, notes: notes);
  }

  /// The ids of the notes in every server's database, and those servers. Read
  /// as [storedFileNames] is; throws where one can't be.
  Future<({Set<String> serverIds, Set<String> noteIds})> storedNotes() async {
    final files = await serverDatabaseFileNames();
    return (
      serverIds: files.map(_serverIdOf).toSet(),
      noteIds: {
        for (final fileName in files)
          ...await _readAsItIs(
            fileName,
            open: (database) async => [
              for (final row
                  in await database.customSelect('SELECT id FROM notes').get())
                row.read<String>('id'),
            ],
            closed: (reader) async => [
              if (await _holds(reader, 'notes'))
                for (final row in await reader.runSelect(
                  'SELECT id FROM notes',
                  const [],
                ))
                  row['id']! as String,
            ],
          ),
      },
    );
  }

  static String _serverIdOf(String fileName) => utf8.decode(
    base64Url.decode(base64Url.normalize(fileName.substring('server_'.length))),
  );

  static String _neverSentIn(String table) =>
      "SELECT 1 FROM $table WHERE deleted = 0 AND id LIKE 'local:%' LIMIT 1";

  static Future<bool> _finds(AppDatabase database, String table) async =>
      (await database.customSelect(_neverSentIn(table)).get()).isNotEmpty;

  static Future<bool> _findsIn(QueryExecutor reader, String table) async =>
      await _holds(reader, table) &&
      (await reader.runSelect(_neverSentIn(table), const [])).isNotEmpty;

  static Future<bool> _holds(QueryExecutor reader, String table) async =>
      (await reader.runSelect('SELECT 1 FROM sqlite_master WHERE name = ?', [
        table,
      ])).isNotEmpty;

  Future<T> _readAsItIs<T>(
    String fileName, {
    required Future<T> Function(AppDatabase database) open,
    required Future<T> Function(QueryExecutor reader) closed,
  }) async {
    final directory = await _databaseDirectory();
    await _closing.values
        .where((entry) => _databaseFileName(entry.serverId) == fileName)
        .firstOrNull
        ?.closed
        .future;
    final entry = _byDatabase.values
        .where((entry) => _databaseFileName(entry.serverId) == fileName)
        .firstOrNull;
    if (entry != null) return open(entry.database);
    final read = Completer<void>();
    _reading[fileName] = read.future;
    try {
      final reader = NativeDatabase.createInBackground(
        File(p.join(directory.path, '$fileName.sqlite')),
        enableMigrations: false,
        setup: (raw) => raw.execute('PRAGMA query_only = ON'),
      );
      try {
        await reader.ensureOpen(const _ReadOnly());
        return await closed(reader);
      } finally {
        await reader.close();
      }
    } finally {
      _reading.remove(fileName);
      read.complete();
    }
  }

  @visibleForTesting
  Future<void>? get readingClosed => _reading.values.firstOrNull;

  static Future<Set<String>> _namesIn(QueryExecutor reader) async {
    Future<List<String>> column(String table, String name) async => [
      if (await _holds(reader, table))
        for (final row in await reader.runSelect(
          'SELECT $name FROM $table',
          const [],
        ))
          row[name]! as String,
    ];
    return {
      for (final path in await column('attachment_queue', 'file_path'))
        p.basename(path),
      for (final item in await column('composer_items', 'payload'))
        ?StoredComposerItem.keptName(item),
    };
  }

  /// The [fileNameFor] names of the server databases now in the directory,
  /// in the form [deleteAllServerDatabases] takes as `only`.
  Future<Set<String>> serverDatabaseFileNames() async {
    final directory = await _databaseDirectory();
    if (!await directory.exists()) return const <String>{};
    return {
      await for (final entity in directory.list(followLinks: false))
        if (entity is File)
          ?_databaseFilePattern.firstMatch(p.basename(entity.path))?[1],
    };
  }
}

/// The value a failed full sign-out records: the database files it left
/// behind, or every file when it could not list them.
String pendingAccountDatabaseWipeValue(Set<String>? files) =>
    files == null ? '*' : jsonEncode(files.toList()..sort());

/// The files a pending wipe deletes; null for all of them. Only those listed
/// go, so an account signed in to after the failed sign-out keeps its data.
/// A record that cannot be read names none: taken for every file, it would
/// delete accounts signed in to since.
Set<String>? pendingAccountDatabaseWipeFiles(String value) {
  if (value == '*') return null;
  try {
    return {for (final name in jsonDecode(value) as List) name as String};
  } catch (error) {
    DebugLogger.error(
      'pending-wipe-record-unreadable',
      scope: 'db/manager',
      data: {'errorType': error.runtimeType.toString()},
    );
    return const <String>{};
  }
}

/// Chats and notes that are on this device alone, whether there are any.
typedef KeptOnlyHere = ({bool chats, bool notes});

final class _ReadOnly implements QueryExecutorUser {
  const _ReadOnly();

  @override
  int get schemaVersion => 1;

  @override
  Future<void> beforeOpen(QueryExecutor executor, OpeningDetails details) =>
      Future.value();
}

/// Result of a non-blocking [DatabaseManager.openForServerIdIfReady] request.
sealed class DatabaseOpenAttempt {
  const DatabaseOpenAttempt();
}

/// The managed database was ready synchronously.
final class DatabaseOpenReady extends DatabaseOpenAttempt {
  const DatabaseOpenReady(this.database);

  final AppDatabase database;
}

/// A close or deletion owns the database path until [retryAfter] settles.
final class DatabaseOpenDeferred extends DatabaseOpenAttempt {
  const DatabaseOpenDeferred(this.retryAfter);

  final Future<void> retryAfter;
}

/// A scoped ownership token that keeps one managed database usable while its
/// asynchronous owner finishes durable work.
final class DatabaseLifetimeLease {
  DatabaseLifetimeLease._(this._manager, this._entry);

  final DatabaseManager _manager;
  final _ManagedDatabase _entry;
  bool _released = false;

  AppDatabase get database => _entry.database;

  Future<void> release() {
    if (_released) return Future<void>.value();
    _released = true;
    _manager._releaseLease(_entry);
    return Future<void>.value();
  }
}

final class _ManagedDatabase {
  _ManagedDatabase({required this.serverId, required this.database});

  final String serverId;
  final AppDatabase database;
  Completer<void> closed = Completer<void>();
  Completer<_DatabaseCloseOutcome> closeOutcome =
      Completer<_DatabaseCloseOutcome>();
  int leaseCount = 0;
  bool isRetired = false;
  bool isClosing = false;
  bool closeRequested = false;

  void resetAfterFailedClose({
    required bool isRetired,
    required bool closeRequested,
  }) {
    assert(isClosing);
    assert(closed.isCompleted);
    closed = Completer<void>();
    closeOutcome = Completer<_DatabaseCloseOutcome>();
    isClosing = false;
    this.isRetired = isRetired;
    this.closeRequested = closeRequested;
  }
}

final class _DatabaseCloseOutcome {
  const _DatabaseCloseOutcome({this.error, this.stackTrace});

  final Object? error;
  final StackTrace? stackTrace;
}

final class _FailedDatabaseClose {
  const _FailedDatabaseClose({
    required this.entry,
    required this.error,
    required this.stackTrace,
  });

  final _ManagedDatabase entry;
  final Object error;
  final StackTrace stackTrace;
}

final class _FailedCloseRetryOperation {
  const _FailedCloseRetryOperation({
    required this.serverId,
    required this.entry,
    required this.outcome,
  });

  final String serverId;
  final _ManagedDatabase entry;
  final Future<_DatabaseCloseOutcome> outcome;
}
