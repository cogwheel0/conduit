import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_manager.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:drift/native.dart';
import 'package:test/test.dart';
import 'package:path/path.dart' as p;

import 'package:conduit_core/testing.dart';

ServerConfig _server(String id) =>
    ServerConfig(id: id, name: 'Server $id', url: 'https://$id.example');

void main() {
  late Directory tempDir;
  late List<String> openedFileNames;
  late DatabaseManager manager;

  /// Mirrors drift_flutter's `driftDatabase(name:)` location:
  /// `<directory>/<name>.sqlite`, but against a temp dir and without
  /// platform channels.
  File fileFor(String fileName) =>
      File(p.join(tempDir.path, '$fileName.sqlite'));

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('conduit_db_test');
    openedFileNames = [];
    manager = DatabaseManager(
      databaseDirectory: () async => tempDir,
      openDatabase: (fileName) {
        openedFileNames.add(fileName);
        return AppDatabase(NativeDatabase(fileFor(fileName)));
      },
    );
  });

  tearDown(() async {
    await manager.closeActive();
    if (tempDir.existsSync()) {
      tempDir.deleteSync(recursive: true);
    }
  });

  group('storedFileNames', () {
    Future<void> queue(AppDatabase database, String name) =>
        database.attachmentQueueDao.upsert(
          AttachmentQueueCompanion.insert(
            id: name,
            filePath: '/staged/$name',
            fileName: name,
            fileSize: 1,
            status: 'pending',
            enqueuedAt: 0,
          ),
        );

    // Another connection's read would fail a write of the open one.
    test('asks an open database through its own connection', () async {
      final closed = manager.openFor(_server('beta'));
      await queue(closed, 'closed.txt');
      final open = manager.openFor(_server('alpha'));
      await queue(open, 'open.txt');
      await _waitForClosed(closed);
      await open.customStatement('BEGIN EXCLUSIVE');
      check(await manager.storedFileNames())
          .unorderedEquals(['open.txt', 'closed.txt']);
      await open.customStatement('COMMIT');
    });

    test('has a closed database opened only once it is read', () async {
      await queue(manager.openFor(_server('beta')), 'closed.txt');
      await manager.closeActive();
      final names = manager.storedFileNames();
      while (manager.readingClosed == null) {
        await Future<void>.delayed(Duration.zero);
      }
      final attempt = manager.openForIfReady(_server('beta'));
      check(attempt).isA<DatabaseOpenDeferred>();
      check(await names).deepEquals({'closed.txt'});
      await (attempt as DatabaseOpenDeferred).retryAfter;
      check(manager.openForIfReady(_server('beta'))).isA<DatabaseOpenReady>();
    });
  });

  group('openFor', () {
    test('returns the cached instance for the same server id', () async {
      final first = manager.openFor(_server('alpha'));
      final second = manager.openFor(_server('alpha'));
      check(identical(first, second)).isTrue();
      check(openedFileNames.length).equals(1);
    });

    test('switching servers closes the previous database', () async {
      final first = manager.openFor(_server('alpha'));
      // Force the lazy executor open so close() has something to tear down.
      await first.customSelect('SELECT 1').get();

      final second = manager.openFor(_server('beta'));
      check(identical(first, second)).isFalse();

      // The close is fire-and-forget; poll until the old database refuses
      // work.
      await _waitForClosed(first);
      // The new database stays usable.
      check((await second.customSelect('SELECT 1 AS one').get())).isNotEmpty();
    });

    test('distinct servers map to distinct database files', () async {
      final first = manager.openFor(_server('alpha'));
      await first.customSelect('SELECT 1').get();
      final second = manager.openFor(_server('beta'));
      await second.customSelect('SELECT 1').get();

      check(openedFileNames.toSet().length).equals(2);
      check(fileFor(DatabaseManager.fileNameFor('alpha')).existsSync())
          .isTrue();
      check(fileFor(DatabaseManager.fileNameFor('beta')).existsSync()).isTrue();
    });

    test(
      'rapid switch-back defers until close before opening a new executor',
      () async {
        await manager.closeActive();
        final databases = <String, List<GatedCloseDatabase>>{};
        manager = DatabaseManager(
          databaseDirectory: () async => tempDir,
          openDatabase: (fileName) {
            final database = GatedCloseDatabase(
              NativeDatabase(fileFor(fileName)),
            )..failClose = false;
            databases.putIfAbsent(fileName, () => []).add(database);
            return database;
          },
        );

        final alphaFile = DatabaseManager.fileNameFor('alpha');
        final originalAlpha = manager.openFor(_server('alpha'));
        await originalAlpha.customSelect('SELECT 1').get();
        final alphaCloseGate = Completer<void>();
        databases[alphaFile]!.single.closeGate = alphaCloseGate;

        manager.openFor(_server('beta'));
        await _waitForCloseAttempts(databases[alphaFile]!.single, 1);

        final deferred = manager.openForIfReady(_server('alpha'));
        check(deferred is DatabaseOpenDeferred).isTrue();
        check(databases[alphaFile]!.length).equals(1);

        alphaCloseGate.complete();
        await (deferred as DatabaseOpenDeferred).retryAfter;

        final reopened = manager.openForIfReady(_server('alpha'));
        check(reopened is DatabaseOpenReady).isTrue();
        final reopenedAlpha = (reopened as DatabaseOpenReady).database;
        check(identical(reopenedAlpha, originalAlpha)).isFalse();
        check(databases[alphaFile]!.length).equals(2);
        check((await reopenedAlpha.customSelect('SELECT 1').get()))
            .isNotEmpty();
      },
    );
  });

  group('lifetime leases', () {
    test(
      'managed provenance survives physical close for detached lease guards',
      () async {
        await manager.closeActive();
        late GatedCloseDatabase database;
        manager = DatabaseManager(
          databaseDirectory: () async => tempDir,
          openDatabase: (fileName) {
            database = GatedCloseDatabase(NativeDatabase(fileFor(fileName)))
              ..failClose = false;
            return database;
          },
        );

        final opened = manager.openFor(_server('alpha'));
        await opened.customSelect('SELECT 1').get();
        check(manager.serverIdForDatabase(opened)).equals('alpha');
        final closeGate = Completer<void>();
        addTearDown(() {
          if (!closeGate.isCompleted) closeGate.complete();
        });
        database.closeGate = closeGate;

        final close = manager.closeActive();
        await _waitForCloseAttempts(database, 1);

        // Operational ownership is already revoked, so a late callback cannot
        // acquire a lease. Stable provenance must nevertheless remain visible
        // or callers could mistake this executor for an unmanaged test seam
        // and issue SQL while/after it closes.
        check(manager.tryAcquireLease(opened)).isNull();
        check(manager.serverIdForDatabase(opened)).equals('alpha');

        closeGate.complete();
        await close;
        check(manager.tryAcquireLease(opened)).isNull();
        check(manager.serverIdForDatabase(opened)).equals('alpha');
      },
    );

    test(
      'retired database stays usable until its final lease releases',
      () async {
        final first = manager.openFor(_server('alpha'));
        await first.customSelect('SELECT 1').get();
        final lease = manager.tryAcquireLease(first);
        check(lease).isNotNull();

        final second = manager.openFor(_server('beta'));
        check(identical(first, second)).isFalse();
        check((await second.customSelect('SELECT 1').get())).isNotEmpty();
        check((await first.customSelect('SELECT 1').get())).isNotEmpty();

        await lease!.release();
        await _waitForClosed(first);
        check((await second.customSelect('SELECT 1').get())).isNotEmpty();
      },
    );

    test('switching back reuses a leased retired database', () async {
      final first = manager.openFor(_server('alpha'));
      await first.customSelect('SELECT 1').get();
      final lease = manager.tryAcquireLease(first)!;

      manager.openFor(_server('beta'));
      final reopened = manager.openFor(_server('alpha'));

      check(identical(reopened, first)).isTrue();
      check(
        openedFileNames
            .where((name) => name == DatabaseManager.fileNameFor('alpha'))
            .length,
      ).equals(1);
      await lease.release();
      // Releasing an active database does not close it under its caller.
      check((await reopened.customSelect('SELECT 1').get())).isNotEmpty();

      manager.openFor(_server('gamma'));
      await _waitForClosed(first);
    });

    test(
      'closeActive waits for a leased database and release unblocks it',
      () async {
        final db = manager.openFor(_server('alpha'));
        await db.customSelect('SELECT 1').get();
        final lease = manager.tryAcquireLease(db)!;

        var closeCompleted = false;
        final close = manager.closeActive().whenComplete(
          () => closeCompleted = true,
        );
        await Future<void>.delayed(Duration.zero);
        check(closeCompleted).isFalse();
        check((await db.customSelect('SELECT 1').get())).isNotEmpty();
        check(manager.openForIfReady(_server('alpha')))
            .isA<DatabaseOpenDeferred>();
        check(manager.tryAcquireLease(db)).isNull();

        await lease.release();
        await close;
        check(closeCompleted).isTrue();
        await _waitForClosed(db);
      },
    );

    test('an unmanaged database cannot acquire a manager lease', () async {
      final unmanaged = AppDatabase(NativeDatabase.memory());
      addTearDown(unmanaged.close);

      check(manager.tryAcquireLease(unmanaged)).isNull();
    });

    test(
      'lease release and unrelated deletion do not wait for another file close',
      () async {
        await manager.closeActive();
        final databases = <String, GatedCloseDatabase>{};
        manager = DatabaseManager(
          databaseDirectory: () async => tempDir,
          openDatabase: (fileName) {
            final database = GatedCloseDatabase(
              NativeDatabase(fileFor(fileName)),
            )..failClose = false;
            databases[fileName] = database;
            return database;
          },
        );

        final alpha = manager.openFor(_server('alpha'));
        await alpha.customSelect('SELECT 1').get();
        final alphaGate = Completer<void>();
        databases[DatabaseManager.fileNameFor('alpha')]!.closeGate = alphaGate;
        addTearDown(() async {
          if (!alphaGate.isCompleted) alphaGate.complete();
          await _waitForClosed(alpha);
        });

        final beta = manager.openFor(_server('beta'));
        await _waitForCloseAttempts(
          databases[DatabaseManager.fileNameFor('alpha')]!,
          1,
        );
        final betaLease = manager.tryAcquireLease(beta)!;
        final gamma = manager.openFor(_server('gamma'));
        await gamma.customSelect('SELECT 1').get();

        // Releasing B is immediate bookkeeping, and B's physical close starts
        // independently even though A's different SQLite file is still stuck.
        var releaseCompleted = false;
        final release = betaLease.release().whenComplete(
          () => releaseCompleted = true,
        );
        await Future<void>.delayed(Duration.zero);
        check(releaseCompleted).isTrue();
        await release;
        await _waitForCloseAttempts(
          databases[DatabaseManager.fileNameFor('beta')]!,
          1,
        );
        check(alphaGate.isCompleted).isFalse();

        // Deleting C likewise awaits only C's exact executor.
        await manager.deleteFor('gamma');
        check(alphaGate.isCompleted).isFalse();
        check(fileFor(DatabaseManager.fileNameFor('gamma')).existsSync())
            .isFalse();

        alphaGate.complete();
        await _waitForClosed(alpha);
      },
    );
  });

  group('closeActive', () {
    test('closes and forgets the active database', () async {
      final db = manager.openFor(_server('alpha'));
      await db.customSelect('SELECT 1').get();
      await manager.closeActive();
      await _waitForClosed(db);

      // Re-opening the same server yields a fresh instance.
      final reopened = manager.openFor(_server('alpha'));
      check(identical(db, reopened)).isFalse();
      check((await reopened.customSelect('SELECT 1').get())).isNotEmpty();
    });

    test('is a no-op when nothing is open', () async {
      await manager.closeActive();
    });

    test('propagates failure from its own close attempt', () async {
      await manager.closeActive();
      late GatedCloseDatabase database;
      manager = DatabaseManager(
        databaseDirectory: () async => tempDir,
        openDatabase: (fileName) {
          database = GatedCloseDatabase(NativeDatabase(fileFor(fileName)));
          return database;
        },
      );

      final opened = manager.openFor(_server('alpha'));
      await opened.customSelect('SELECT 1').get();

      await check(manager.closeActive()).throws<StateError>();
      check(database.closeAttempts).equals(1);

      // A second explicit close retries the exact failed executor; callers do
      // not need to reopen it merely to make cleanup possible.
      database.failClose = false;
      await manager.closeActive();
      check(database.closeAttempts).equals(2);

      final reopened = manager.openFor(_server('alpha'));
      check(identical(reopened, opened)).isFalse();
      check((await reopened.customSelect('SELECT 1').get())).isNotEmpty();
      database.failClose = false;
      await manager.closeActive();
    });

    test(
      'concurrent failed-close retries share and report one attempt',
      () async {
        await manager.closeActive();
        late GatedCloseDatabase database;
        manager = DatabaseManager(
          databaseDirectory: () async => tempDir,
          openDatabase: (fileName) {
            database = GatedCloseDatabase(NativeDatabase(fileFor(fileName)));
            return database;
          },
        );

        final opened = manager.openFor(_server('alpha'));
        await opened.customSelect('SELECT 1').get();
        await check(manager.closeActive()).throws<StateError>();

        final retryGate = Completer<void>();
        addTearDown(() {
          if (!retryGate.isCompleted) retryGate.complete();
        });
        database.closeGate = retryGate;
        final firstRetry = manager.closeActive();
        final firstObserved = check(firstRetry).throws<StateError>();
        await _waitForCloseAttempts(database, 2);

        final secondRetry = manager.closeActive();
        final secondObserved = check(secondRetry).throws<StateError>();
        retryGate.complete();

        await Future.wait<void>([firstObserved, secondObserved]);
        check(database.closeAttempts).equals(2);

        database.failClose = false;
        await manager.closeActive();
        check(database.closeAttempts).equals(3);
      },
    );

    test('active close joins an older failed executor and every waiter settles both', () async {
      await manager.closeActive();
      final databases = <String, GatedCloseDatabase>{};
      manager = DatabaseManager(
        databaseDirectory: () async => tempDir,
        openDatabase: (fileName) {
          final database = GatedCloseDatabase(
            NativeDatabase(fileFor(fileName)),
          );
          databases[fileName] = database;
          return database;
        },
      );
      final alphaFile = DatabaseManager.fileNameFor('alpha');
      final betaFile = DatabaseManager.fileNameFor('beta');

      final alpha = manager.openFor(_server('alpha'));
      await alpha.customSelect('SELECT 1').get();
      await check(manager.closeActive()).throws<StateError>();
      final alphaDatabase = databases[alphaFile]!;

      final beta = manager.openFor(_server('beta'));
      await beta.customSelect('SELECT 1').get();
      final betaDatabase = databases[betaFile]!..failClose = false;
      alphaDatabase.failClose = false;
      final alphaRetryGate = Completer<void>();
      final betaCloseGate = Completer<void>();
      addTearDown(() {
        if (!alphaRetryGate.isCompleted) alphaRetryGate.complete();
        if (!betaCloseGate.isCompleted) betaCloseGate.complete();
      });
      alphaDatabase.closeGate = alphaRetryGate;
      betaDatabase.closeGate = betaCloseGate;

      var firstCompleted = false;
      final first = manager.closeActive().whenComplete(
        () => firstCompleted = true,
      );
      await _waitForCloseAttempts(alphaDatabase, 2);
      await _waitForCloseAttempts(betaDatabase, 1);

      var joinedCompleted = false;
      final joined = manager.closeActive().whenComplete(
        () => joinedCompleted = true,
      );
      betaCloseGate.complete();
      await Future<void>.delayed(Duration.zero);
      check(firstCompleted).isFalse();
      check(joinedCompleted).isFalse();

      alphaRetryGate.complete();
      await Future.wait<void>([first, joined]);
      check(alphaDatabase.closeAttempts).equals(2);
      check(betaDatabase.closeAttempts).equals(1);
    });
  });

  group('closeAll', () {
    Future<bool> isClosed(AppDatabase db) async {
      try {
        await db.customSelect('SELECT 1').get();
        return false;
      } catch (_) {
        return true;
      }
    }

    /// A manager whose databases are [GatedCloseDatabase]s, keyed by server.
    Map<String, GatedCloseDatabase> gatedManager() {
      final databases = <String, GatedCloseDatabase>{};
      manager = DatabaseManager(
        databaseDirectory: () async => tempDir,
        openDatabase: (fileName) {
          final database = GatedCloseDatabase(NativeDatabase(fileFor(fileName)))
            ..failClose = false;
          for (final id in ['alpha', 'beta']) {
            if (fileName == DatabaseManager.fileNameFor(id)) {
              databases[id] = database;
            }
          }
          return database;
        },
      );
      return databases;
    }

    /// Completes once the close under way for [serverId] has ended, failed
    /// or not, and the manager has recorded how.
    Future<void> closeEnded(String serverId) async {
      final attempt = manager.openForIfReady(_server(serverId));
      check(attempt).isA<DatabaseOpenDeferred>();
      await (attempt as DatabaseOpenDeferred).retryAfter;
    }

    test('waits for a database a switch left leased, then closes it and the '
        'active one', () async {
      final alpha = manager.openFor(_server('alpha'));
      await alpha.customSelect('SELECT 1').get();
      final lease = manager.tryAcquireLease(alpha)!;
      addTearDown(lease.release);
      final beta = manager.openFor(_server('beta'));
      await beta.customSelect('SELECT 1').get();

      var closed = false;
      final closing = manager.closeAll().whenComplete(() => closed = true);
      await closeEnded('beta');
      check(await isClosed(alpha)).isFalse();
      check(closed).isFalse();

      await lease.release();
      await closing;
      check(await isClosed(alpha)).isTrue();
      check(await isClosed(beta)).isTrue();
    });

    test('waits for the close a switch already started', () async {
      await manager.closeActive();
      final databases = gatedManager();
      manager.openFor(_server('alpha'));
      final alpha = databases['alpha']!;
      await alpha.customSelect('SELECT 1').get();
      final gate = Completer<void>();
      addTearDown(() {
        if (!gate.isCompleted) gate.complete();
      });
      alpha.closeGate = gate;
      final beta = manager.openFor(_server('beta'));
      await beta.customSelect('SELECT 1').get();
      await alpha.closeStarted.future;

      var closed = false;
      final closing = manager.closeAll().whenComplete(() => closed = true);
      await closeEnded('beta');
      check(await isClosed(beta)).isTrue();
      check(closed).isFalse();

      gate.complete();
      await closing;
      check(await isClosed(alpha)).isTrue();
      check(await isClosed(beta)).isTrue();
    });

    test('closes again a database whose close failed in the background, and '
        'reports a failure that repeats', () async {
      await manager.closeActive();
      final databases = gatedManager();
      manager.openFor(_server('alpha'));
      final alpha = databases['alpha']!..failClose = true;
      await alpha.customSelect('SELECT 1').get();
      manager.openFor(_server('beta'));
      await closeEnded('alpha');

      await check(manager.closeAll()).throws<StateError>();
      check(alpha.closeAttempts).equals(2);

      alpha.failClose = false;
      await manager.closeAll();
      check(alpha.closeAttempts).equals(3);
      check(await isClosed(alpha)).isTrue();
    });

    test('completes with nothing open, and opens nothing', () async {
      await manager.closeAll();
      check(openedFileNames).isEmpty();
    });
  });

  group('deleteFor', () {
    test(
      'cannot reopen a server while deletion waits for its final lease',
      () async {
        final original = manager.openFor(_server('alpha'));
        await original.customSelect('SELECT 1').get();
        final lease = manager.tryAcquireLease(original)!;
        final base = fileFor(DatabaseManager.fileNameFor('alpha'));

        final deletion = manager.deleteFor('alpha');
        final duplicateDeletion = manager.deleteFor('alpha');
        check(identical(deletion, duplicateDeletion)).isTrue();
        await Future<void>.delayed(Duration.zero);

        // Once deleteFor owns the path, stale holders cannot extend its lease
        // set and keep account isolation pending indefinitely.
        check(manager.tryAcquireLease(original)).isNull();

        AppDatabase? reopened;
        Object? reopenError;
        try {
          reopened = manager.openFor(_server('alpha'));
          await reopened.customSelect('SELECT 1').get();
        } catch (error) {
          reopenError = error;
        }

        await lease.release();
        await deletion;

        // Before the deletion tombstone existed, [reopened] was a live second
        // executor here even though its SQLite path had just been unlinked.
        check(reopened != null && !base.existsSync()).isFalse();
        check(reopened).isNull();
        check(reopenError is StateError).isTrue();
        check(base.existsSync()).isFalse();

        // Once deletion has settled, a clean reopen is allowed and creates a
        // real backing file instead of retaining an executor to an unlinked
        // inode.
        final cleanReopen = manager.openFor(_server('alpha'));
        await cleanReopen.customSelect('SELECT 1').get();
        check(base.existsSync()).isTrue();
      },
    );

    test(
      'closes the active database and deletes db + journal + wal + shm files',
      () async {
        final db = manager.openFor(_server('alpha'));
        await db.customSelect('SELECT 1').get();

        final base = fileFor(DatabaseManager.fileNameFor('alpha'));
        check(base.existsSync()).isTrue();
        // Simulate leftover WAL artifacts (present while a database is in WAL
        // mode, and after unclean shutdowns) plus SQLite's rollback journal.
        File('${base.path}-journal').writeAsStringSync('journal');
        File('${base.path}-wal').writeAsStringSync('wal');
        File('${base.path}-shm').writeAsStringSync('shm');

        await manager.deleteFor('alpha');

        check(base.existsSync()).isFalse();
        check(File('${base.path}-journal').existsSync()).isFalse();
        check(File('${base.path}-wal').existsSync()).isFalse();
        check(File('${base.path}-shm').existsSync()).isFalse();
        await _waitForClosed(db);
      },
    );

    test(
      'deletes a non-active server\'s files without touching the active db',
      () async {
        final active = manager.openFor(_server('beta'));
        await active.customSelect('SELECT 1').get();

        final stale = fileFor(DatabaseManager.fileNameFor('alpha'));
        stale.writeAsStringSync('old db');
        File('${stale.path}-wal').writeAsStringSync('wal');

        await manager.deleteFor('alpha');

        check(stale.existsSync()).isFalse();
        check(File('${stale.path}-wal').existsSync()).isFalse();
        check((await active.customSelect('SELECT 1').get())).isNotEmpty();
      },
    );

    test('is a no-op when no files exist', () async {
      await manager.deleteFor('never-opened');
    });

    test(
      'retries failed closes without racing deletion or opening a second db',
      () async {
        await manager.closeActive();
        late GatedCloseDatabase database;
        manager = DatabaseManager(
          databaseDirectory: () async => tempDir,
          openDatabase: (fileName) {
            database = GatedCloseDatabase(NativeDatabase(fileFor(fileName)));
            return database;
          },
        );

        final opened = manager.openFor(_server('alpha'));
        await opened.customSelect('SELECT 1').get();
        final base = fileFor(DatabaseManager.fileNameFor('alpha'));
        check(base.existsSync()).isTrue();

        await check(manager.deleteFor('alpha')).throws<StateError>();
        check(base.existsSync()).isTrue();
        check(database.closeAttempts).equals(1);

        // An actual retry failure is propagated too; the manager does not
        // treat the stale first error as proof that the file is safe to unlink.
        await check(manager.deleteFor('alpha')).throws<StateError>();
        check(base.existsSync()).isTrue();
        check(database.closeAttempts).equals(2);

        database.failClose = false;
        final retryGate = Completer<void>();
        database.closeGate = retryGate;
        final deletion = manager.deleteFor('alpha');
        final duplicateDeletion = manager.deleteFor('alpha');
        check(identical(deletion, duplicateDeletion)).isTrue();
        await _waitForCloseAttempts(database, 3);

        // The failed executor remains the file owner while its close retry is
        // in flight, so open cannot create a competing connection.
        check(() => manager.openFor(_server('alpha'))).throws<StateError>();
        check(base.existsSync()).isTrue();

        retryGate.complete();
        await deletion;
        check(base.existsSync()).isFalse();

        final cleanReopen = manager.openFor(_server('alpha'));
        check(identical(opened, cleanReopen)).isFalse();
        database.failClose = false;
        check((await cleanReopen.customSelect('SELECT 1').get())).isNotEmpty();
      },
    );

    test(
      'delete and close callers both observe a shared retry failure',
      () async {
        await manager.closeActive();
        late GatedCloseDatabase database;
        manager = DatabaseManager(
          databaseDirectory: () async => tempDir,
          openDatabase: (fileName) {
            database = GatedCloseDatabase(NativeDatabase(fileFor(fileName)));
            return database;
          },
        );

        final opened = manager.openFor(_server('alpha'));
        await opened.customSelect('SELECT 1').get();
        await check(manager.closeActive()).throws<StateError>();
        final base = fileFor(DatabaseManager.fileNameFor('alpha'));

        final retryGate = Completer<void>();
        addTearDown(() {
          if (!retryGate.isCompleted) retryGate.complete();
        });
        database.closeGate = retryGate;
        final deletion = manager.deleteFor('alpha');
        final deletionObserved = check(deletion).throws<StateError>();
        await _waitForCloseAttempts(database, 2);

        final close = manager.closeActive();
        final closeObserved = check(close).throws<StateError>();
        retryGate.complete();

        await Future.wait<void>([deletionObserved, closeObserved]);
        check(database.closeAttempts).equals(2);
        check(base.existsSync()).isTrue();

        database.failClose = false;
        await manager.deleteFor('alpha');
        check(database.closeAttempts).equals(3);
        check(base.existsSync()).isFalse();
      },
    );

    test(
      'delete-owned initial close is joined by concurrent close callers',
      () async {
        await manager.closeActive();
        late GatedCloseDatabase database;
        manager = DatabaseManager(
          databaseDirectory: () async => tempDir,
          openDatabase: (fileName) {
            database = GatedCloseDatabase(NativeDatabase(fileFor(fileName)));
            return database;
          },
        );

        final opened = manager.openFor(_server('alpha'));
        await opened.customSelect('SELECT 1').get();
        final closeGate = Completer<void>();
        addTearDown(() {
          if (!closeGate.isCompleted) closeGate.complete();
        });
        database.closeGate = closeGate;

        final deletion = manager.deleteFor('alpha');
        final deletionObserved = check(deletion).throws<StateError>();
        await _waitForCloseAttempts(database, 1);

        // deleteFor has already removed the executor from the active slot, but
        // closeActive must still join that explicit physical close rather than
        // report success while the deletion-owned attempt is unresolved.
        final concurrentClose = manager.closeActive();
        final closeObserved = check(concurrentClose).throws<StateError>();
        closeGate.complete();

        await Future.wait<void>([deletionObserved, closeObserved]);
        check(database.closeAttempts).equals(1);

        // The shared failed executor remains retryable for privacy cleanup.
        database.failClose = false;
        await manager.deleteFor('alpha');
        check(database.closeAttempts).equals(2);
      },
    );

    test('reuses the exact executor after a background close fails', () async {
      await manager.closeActive();
      late GatedCloseDatabase alphaDatabase;
      var openCount = 0;
      manager = DatabaseManager(
        databaseDirectory: () async => tempDir,
        openDatabase: (fileName) {
          openCount += 1;
          final database = GatedCloseDatabase(
            NativeDatabase(fileFor(fileName)),
          );
          database.failClose = openCount == 1;
          if (openCount == 1) alphaDatabase = database;
          return database;
        },
      );

      final opened = manager.openFor(_server('alpha'));
      await opened.customSelect('SELECT 1').get();
      final closeGate = Completer<void>();
      alphaDatabase.closeGate = closeGate;
      manager.openFor(_server('beta'));
      await _waitForCloseAttempts(alphaDatabase, 1);

      check(() => manager.openFor(_server('alpha'))).throws<StateError>();
      check(openCount).equals(2);
      closeGate.complete();

      final recovered = await _waitForOpen(manager, 'alpha');
      check(identical(opened, recovered)).isTrue();
      check(openCount).equals(2); // alpha and beta; no second alpha executor.
      check((await recovered.customSelect('SELECT 1').get())).isNotEmpty();

      alphaDatabase.failClose = false;
      await manager.closeActive();
    });
  });

  group('deleteAllServerDatabases', () {
    test('with only, deletes those databases, open or not, and keeps the '
        'rest', () async {
      final open = manager.openFor(_server('alpha'));
      await open.customSelect('SELECT 1').get();
      final alpha = fileFor(DatabaseManager.fileNameFor('alpha'));
      final beta = fileFor(DatabaseManager.fileNameFor('beta'))
        ..writeAsStringSync('data');
      final gamma = fileFor(DatabaseManager.fileNameFor('gamma'))
        ..writeAsStringSync('data');
      check(await manager.serverDatabaseFileNames()).deepEquals({
        DatabaseManager.fileNameFor('alpha'),
        DatabaseManager.fileNameFor('beta'),
        DatabaseManager.fileNameFor('gamma'),
      });

      await manager.deleteAllServerDatabases(
        only: {
          DatabaseManager.fileNameFor('alpha'),
          DatabaseManager.fileNameFor('beta'),
        },
      );

      check(alpha.existsSync()).isFalse();
      check(beta.existsSync()).isFalse();
      check(gamma.existsSync()).isTrue();
      // The open one was closed before its file went.
      await _waitForClosed(open);

      // The clean-up of what drafts kept hears of one never opened, too.
      await pumpEventQueue();
      final told = <bool>[];
      final hears = DatabaseManager.deletions.listen(
        (_) => told.add(gamma.existsSync()),
      );
      addTearDown(hears.cancel);
      await manager.deleteAllServerDatabases(
        only: {DatabaseManager.fileNameFor('gamma')},
      );
      await pumpEventQueue();
      check(told).deepEquals([false]);
    });

    test(
      'deletes every server database, open or not, and nothing else',
      () async {
        final open = manager.openFor(_server('alpha'));
        await open.customSelect('SELECT 1').get();
        final alpha = fileFor(DatabaseManager.fileNameFor('alpha'));
        // Never opened in this run, e.g. an account the registry lost.
        final beta = fileFor(DatabaseManager.fileNameFor('beta'));
        final directLocal = fileFor('direct_local_v1');
        final unrelated = File(p.join(tempDir.path, 'server_notes.txt'));
        for (final file in [
          beta,
          File('${beta.path}-journal'),
          File('${beta.path}-wal'),
          File('${beta.path}-shm'),
          directLocal,
          File('${directLocal.path}-wal'),
          unrelated,
        ]) {
          file.writeAsStringSync('data');
        }

        final sweep = manager.deleteAllServerDatabases();
        // Nothing may open over files that are being deleted, including a
        // server this manager never opened.
        check(
          manager.openForServerIdIfReady('beta'),
        ).isA<DatabaseOpenDeferred>();
        check(() => manager.openFor(_server('beta'))).throws<StateError>();
        await sweep;

        check(alpha.existsSync()).isFalse();
        check(beta.existsSync()).isFalse();
        check(File('${beta.path}-journal').existsSync()).isFalse();
        check(File('${beta.path}-wal').existsSync()).isFalse();
        check(File('${beta.path}-shm').existsSync()).isFalse();
        check(directLocal.existsSync()).isTrue();
        check(File('${directLocal.path}-wal').existsSync()).isTrue();
        check(unrelated.existsSync()).isTrue();
        await _waitForClosed(open);
        check(
          manager.openForServerIdIfReady('alpha'),
        ).isA<DatabaseOpenReady>();
      },
    );

    test('a full sweep requested during a narrower one deletes every '
        'database', () async {
      final alpha = fileFor(DatabaseManager.fileNameFor('alpha'))
        ..writeAsStringSync('data');
      final beta = fileFor(DatabaseManager.fileNameFor('beta'))
        ..writeAsStringSync('data');

      final narrow = manager.deleteAllServerDatabases(
        only: {DatabaseManager.fileNameFor('alpha')},
      );
      final full = manager.deleteAllServerDatabases();
      await narrow;
      // Nothing opens between the two.
      check(
        manager.openForServerIdIfReady('beta'),
      ).isA<DatabaseOpenDeferred>();
      await full;

      check(alpha.existsSync()).isFalse();
      check(beta.existsSync()).isFalse();
    });

    test('a pending wipe finishes before its account\'s database reopens', () async {
      PreferencesStore.installLoader(() async => InMemoryKeyValueStore());
      await PreferencesStore.ensureInitialized();
      addTearDown(PreferencesStore.debugReset);
      final alpha = fileFor(DatabaseManager.fileNameFor('alpha'))
        ..writeAsStringSync('signed out');
      // A full sign-out could not delete it.
      await manager.recordPendingWipe({DatabaseManager.fileNameFor('alpha')});

      // Signed in to again in the same run: the file goes first.
      final attempt = manager.openForServerIdIfReady('alpha');
      check(attempt).isA<DatabaseOpenDeferred>();
      check(() => manager.openForServerId('alpha')).throws<StateError>();
      await (attempt as DatabaseOpenDeferred).retryAfter;
      check(alpha.existsSync()).isFalse();
      check(
        PreferencesStore.containsKey(PreferenceKeys.pendingAccountDatabaseWipe),
      ).isFalse();
      final reopened = manager.openForServerIdIfReady('alpha');
      final database = (reopened as DatabaseOpenReady).database;
      await database.customStatement('CREATE TABLE queued (body TEXT)');
      await manager.closeActive();

      // The next start keeps what the account wrote since.
      final restarted = DatabaseManager(
        databaseDirectory: () async => tempDir,
        openDatabase: (fileName) =>
            AppDatabase(NativeDatabase(fileFor(fileName))),
      )..resumePendingWipe();
      await restarted.finishPendingWipe();
      check(alpha.existsSync()).isTrue();
      check(
        restarted.openForServerIdIfReady('alpha'),
      ).isA<DatabaseOpenReady>();
      await restarted.closeActive();
    });

    test(
      'a wipe whose record cannot be cleared keeps its files closed',
      () async {
        PreferencesStore.installLoader(() async => InMemoryKeyValueStore());
        await PreferencesStore.ensureInitialized();
        addTearDown(PreferencesStore.debugReset);
        await manager.recordPendingWipe({DatabaseManager.fileNameFor('alpha')});
        PreferencesStore.debugOverride(
          PreferencesStore.instance,
          writeInterceptor: (_, key, value) async =>
              key == PreferenceKeys.pendingAccountDatabaseWipe && value == null
              ? false
              : null,
        );

        await check(manager.finishPendingWipe()).throws<StateError>();

        // Opened now, what the account writes would go at the next start.
        check(
          manager.openForServerIdIfReady('alpha'),
        ).isA<DatabaseOpenDeferred>();
      },
    );

    test('an unreadable wipe record deletes nothing', () async {
      PreferencesStore.installLoader(() async => InMemoryKeyValueStore());
      await PreferencesStore.ensureInitialized();
      addTearDown(PreferencesStore.debugReset);
      final alpha = fileFor(DatabaseManager.fileNameFor('alpha'))
        ..writeAsStringSync('signed in to since');
      await PreferencesStore.put(
        PreferenceKeys.pendingAccountDatabaseWipe,
        '["server_al',
      );

      final restarted = DatabaseManager(
        databaseDirectory: () async => tempDir,
        openDatabase: (fileName) =>
            AppDatabase(NativeDatabase(fileFor(fileName))),
      )..resumePendingWipe();
      await restarted.finishPendingWipe();

      check(alpha.existsSync()).isTrue();
      check(
        PreferencesStore.containsKey(PreferenceKeys.pendingAccountDatabaseWipe),
      ).isFalse();
    });

    test('a wipe a newer sign-out recorded is kept', () async {
      PreferencesStore.installLoader(() async => InMemoryKeyValueStore());
      await PreferencesStore.ensureInitialized();
      addTearDown(PreferencesStore.debugReset);
      await manager.recordPendingWipe({DatabaseManager.fileNameFor('alpha')});

      final finishing = manager.finishPendingWipe();
      await manager.recordPendingWipe(null);
      await finishing;

      check(
        PreferencesStore.getString(PreferenceKeys.pendingAccountDatabaseWipe),
      ).equals('*');
      final attempt = manager.openForServerIdIfReady('beta');
      check(attempt).isA<DatabaseOpenDeferred>();
      await (attempt as DatabaseOpenDeferred).retryAfter;
    });
  });

  group('fileNameFor', () {
    test('encodes server ids without filename collisions', () {
      final slash = DatabaseManager.fileNameFor('server/a');
      final question = DatabaseManager.fileNameFor('server?a');

      check(slash == question).isFalse();
      check(slash.startsWith('server_')).isTrue();
      check(RegExp(r'^[A-Za-z0-9_-]+$').hasMatch(slash)).isTrue();
    });

    test('supports a fixed filename for an independent database', () async {
      await manager.closeActive();
      openedFileNames.clear();
      manager = DatabaseManager(
        databaseDirectory: () async => tempDir,
        openDatabase: (fileName) {
          openedFileNames.add(fileName);
          return AppDatabase(NativeDatabase(fileFor(fileName)));
        },
        databaseFileName: (_) => 'direct_local_v1',
      );

      final db = manager.openForServerId('logical-direct-id');
      await db.customSelect('SELECT 1').get();

      check(openedFileNames).deepEquals(['direct_local_v1']);
      check(fileFor('direct_local_v1').existsSync()).isTrue();

      await manager.deleteFor('logical-direct-id');
      check(fileFor('direct_local_v1').existsSync()).isFalse();
    });

    test('rejects two logical ids that resolve to one filename', () async {
      await manager.closeActive();
      manager = DatabaseManager(
        databaseDirectory: () async => tempDir,
        openDatabase: (fileName) =>
            AppDatabase(NativeDatabase(fileFor(fileName))),
        databaseFileName: (_) => 'shared_name',
      );

      final active = manager.openForServerId('logical-a');
      await active.customSelect('SELECT 1').get();

      check(() => manager.openForServerId('logical-b')).throws<StateError>();
      await check(manager.deleteFor('logical-b')).throws<StateError>();
      check((await active.customSelect('SELECT 1').get())).isNotEmpty();
      check(fileFor('shared_name').existsSync()).isTrue();
    });
  });
}

/// Polls until [db] rejects queries because its executor was closed.
Future<void> _waitForClosed(AppDatabase db) async {
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  while (true) {
    try {
      await db.customSelect('SELECT 1').get();
    } catch (_) {
      return; // Closed.
    }
    if (DateTime.now().isAfter(deadline)) {
      throw TimeoutException('database was never closed');
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

Future<void> _waitForCloseAttempts(
  GatedCloseDatabase database,
  int expected,
) async {
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  while (database.closeAttempts < expected) {
    if (DateTime.now().isAfter(deadline)) {
      throw TimeoutException(
        'database made ${database.closeAttempts} close attempts; '
        'expected $expected',
      );
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

Future<AppDatabase> _waitForOpen(
  DatabaseManager manager,
  String serverId,
) async {
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  while (true) {
    try {
      return manager.openFor(_server(serverId));
    } on StateError {
      if (DateTime.now().isAfter(deadline)) rethrow;
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }
}
