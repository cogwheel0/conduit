import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/conduit_core.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_manager.dart';
import 'package:conduit_core/services/share_staging_cleanup.dart';
import 'package:drift/native.dart';
import 'package:path/path.dart' as path;
import 'package:test/test.dart';

/// As `MainActivity.uniqueStagingFileName` names it.
const _staged =
    '540f82e5-30cc-40c4-9d7a-1b2c3d4e5f60-'
    '0f1e2d3c-4b5a-6978-8a9b-0c1d2e3f4a5b-0-tides.txt';

final class _CacheAt extends NoNativeShareStaging {
  const _CacheAt(this.cache, {this.kept, this.keepsNone = false});

  final Directory cache;
  final Directory? kept;

  /// The system does not say where the app's own storage is.
  final bool keepsNone;

  @override
  Future<Directory?> keptRoot() async =>
      keepsNone ? throw Exception('no such directory') : kept;

  @override
  Future<Directory?> cacheRoot() async => cache;
}

/// What the system's pickers picked gets a path of its own, and what was shared
/// goes with its upload.
void main() {
  late Directory temp;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('conduit_picked_');
    temp = Directory(await temp.resolveSymbolicLinks());
    addTearDown(() => temp.delete(recursive: true));
  });

  Future<T> run<T>(Future<T> Function() body) => IOOverrides.runZoned(
    body,
    getSystemTempDirectory: () => temp,
  );

  Future<List<String>> files() async => [
    await for (final entry in temp.list(recursive: true))
      if (entry is File) path.relative(entry.path, from: temp.path),
  ];

  test('the picker\'s copy moves, each time to another path, and goes with '
      'its attachment', () => run(() async {
    final copy = File('${temp.path}/picker/tides.txt')
      ..createSync(recursive: true);
    final taken = <String>[];
    for (final words in ['High at six.', 'High at seven.']) {
      copy.writeAsStringSync(words);
      final file = await takePickedFile(copy.path);
      taken.add(file.path);
      check(await file.readAsString()).equals(words);
      check(path.basename(file.path)).endsWith('-tides.txt');
      check(copy.existsSync()).isFalse();
    }
    check(taken.toSet()).length.equals(2);

    check(await cleanupTerminalAttachmentFile(taken.first)).isTrue();
    check(await files()).length.equals(1);
  }));

  /// The host's cache folder, apart from Dart's temporary one, as on Android.
  Future<Directory> cacheApart({
    Directory? kept,
    bool keepsNone = false,
  }) async {
    final cache = await Directory.systemTemp.createTemp('conduit_cache_');
    addTearDown(() => cache.delete(recursive: true));
    final before = ShareStagingPort.hostDefault;
    ShareStagingPort.hostDefault = _CacheAt(
      cache,
      kept: kept,
      keepsNone: keepsNone,
    );
    addTearDown(() => ShareStagingPort.hostDefault = before);
    return cache;
  }

  test('a file shared into the host\'s cache folder is used where it is, and '
      'goes with its upload', () async {
    final cache = await cacheApart();
    final shared = File('${cache.path}/conduit-shared-intents/$_staged')
      ..createSync(recursive: true);
    final notOurs = File('${cache.path}/other/$_staged')
      ..createSync(recursive: true);
    await run(() async {
      final staged = await stageIncomingSharedFileWithResult(shared.path);
      check(staged.copied).isFalse();
      check(await cleanupTerminalAttachmentFile(staged.file.path)).isTrue();
      check(shared.existsSync()).isFalse();
      await cleanupTerminalAttachmentFile(notOurs.path);
      check(notOurs.existsSync()).isTrue();
    });
  });

  test('what was left behind goes after a week, but for what a stored upload of '
      'any account names', () async {
    final cache = await cacheApart();
    final databases = await Directory.systemTemp.createTemp('conduit_db_');
    addTearDown(() => databases.delete(recursive: true));
    const waiting = '540f82e5-30cc-40c4-9d7a-1b2c3d4e5f61-herons.txt';
    final gone = [
      '${temp.path}/conduit-picked-files/$_staged',
      '${temp.path}/conduit-shared-intents/$_staged',
      '${cache.path}/conduit-shared-intents/$_staged',
      '${cache.path}/file_picker/17/tides.txt',
    ];
    final kept = [
      '${temp.path}/conduit-picked-files/$waiting',
      '${cache.path}/conduit-shared-intents/$waiting',
      '${cache.path}/elsewhere/tides.txt',
    ];
    for (final file in [...gone, ...kept]) {
      File(file).createSync(recursive: true);
    }
    for (final account in ['here', 'other']) {
      final database = AppDatabase(
        NativeDatabase(File('${databases.path}/server_$account.sqlite')),
      );
      if (account == 'other') {
        await database.attachmentQueueDao.upsert(
          AttachmentQueueCompanion.insert(
            id: 'waiting',
            // The same folder may have another name in the row.
            filePath: '/data/user/0/app/cache/conduit-shared-intents/$waiting',
            fileName: 'herons.txt',
            fileSize: 0,
            status: 'pending',
            enqueuedAt: 0,
          ),
        );
      } else {
        await database.customSelect('SELECT 1').get();
      }
      await database.close();
    }
    final manager = DatabaseManager(databaseDirectory: () async => databases);
    Future<void> sweep(int days, Future<Set<String>> Function() names) => run(
      () => sweepStagedFiles(
        storedNames: names,
        runBegan: DateTime.now(),
        now: DateTime.now().add(Duration(days: days)),
      ),
    );
    bool there(String file) => File(file).existsSync();

    await sweep(6, manager.storedFileNames);
    check([...gone, ...kept].every(there)).isTrue();
    await sweep(8, () => throw StateError('Not to be read now.'));
    check([...gone, ...kept].every(there)).isTrue();
    await sweep(8, manager.storedFileNames);
    check(gone.any(there)).isFalse();
    check(kept.every(there)).isTrue();
    check(Directory('${cache.path}/file_picker/17').existsSync()).isFalse();
  });

  test('a picked file lies in the app\'s own storage, and goes at the next start '
      'unless a draft names it', () async {
    final made = await Directory.systemTemp.createTemp('conduit_support_');
    final storage = Directory(await made.resolveSymbolicLinks());
    addTearDown(() => storage.delete(recursive: true));
    final cache = await cacheApart(kept: storage);
    File pick(String name) => File('${cache.path}/$name')
      ..writeAsStringSync('High at six.');
    await run(() async {
      final named = await takePickedFile(pick('named.txt').path);
      final unnamed = await takePickedFile(pick('unnamed.txt').path);
      check(path.isWithin(storage.path, named.path)).isTrue();
      final name = (await keptFileName(named.path))!;
      check((await keptFile(name))!.path).equals(named.path);
      final copied = await keepCopyOf(pick('shared.txt').path);
      check((await keptFile(copied!))!.existsSync()).isTrue();

      final before = DateTime.now().subtract(const Duration(minutes: 1));
      await sweepStagedFiles(storedNames: () async => {}, runBegan: before);
      check(unnamed.existsSync()).isTrue();
      await sweepStagedFiles(
        storedNames: () async => {name},
        runBegan: DateTime.now().add(const Duration(seconds: 1)),
      );
      check(named.existsSync()).isTrue();
      check(unnamed.existsSync()).isFalse();
      check((await keptFile(copied))!.existsSync()).isFalse();

      // Wanted again while the stored names are read.
      final wanted = await takePickedFile(pick('wanted.txt').path);
      var inUse = false;
      await sweepStagedFiles(
        storedNames: () async {
          inUse = true;
          return {name};
        },
        inUse: (file) => inUse,
        runBegan: DateTime.now().add(const Duration(seconds: 1)),
      );
      check(wanted.existsSync()).isTrue();

      // Written, and not named by what is stored yet.
      late final File written;
      Future<void> sweep() => sweepStagedFiles(
        storedNames: () async => {name},
        runBegan: DateTime.now().add(const Duration(seconds: 1)),
      );
      await storeKeptFiles((begins) async {
        final kept = await keepBytes(
          'tide.png',
          Stream.value([1, 2, 3]),
          begins: begins,
        );
        written = (await keptFile(kept!))!;
        await sweep();
        check(written.existsSync()).isTrue();
      });
      await sweep();
      check(written.existsSync()).isFalse();
      check(await cleanupTerminalAttachmentFile(named.path)).isTrue();
      check(named.existsSync()).isFalse();
    });
  });

  for (final unknown in [false, true]) {
  test('where the app\'s own storage ${unknown ? 'is not told' : 'takes nothing'}, '
      'a picked file lies in the temporary folder, and no draft may name it', () async {
    final cache = await cacheApart(
      kept: Directory('/nowhere/at/all'),
      keepsNone: unknown,
    );
    final copy = File('${cache.path}/tides.txt')..writeAsStringSync('High.');
    await run(() async {
      final file = await takePickedFile(copy.path);
      check(path.isWithin(temp.path, file.path)).isTrue();
      check(await keptFileName(file.path)).isNull();
      check(await keepCopyOf(file.path)).isNull();
    });
  });
  }

  test('the picker\'s copy moves from a cache folder of the host too, with the '
      'folder made for it', () async {
    final cache = await cacheApart();
    final alone = File('${cache.path}/file_picker/17/tides.txt');
    final beside = File('${cache.path}/file_picker/18/tides.txt');
    final other = File('${cache.path}/file_picker/18/herons.txt');
    final direct = File('${cache.path}/photo.jpg');
    for (final copy in [alone, beside, other, direct]) {
      copy
        ..createSync(recursive: true)
        ..writeAsStringSync('High at six.');
    }
    await run(() async {
      for (final copy in [alone, beside, direct]) {
        final file = await takePickedFile(copy.path);
        check(await file.readAsString()).equals('High at six.');
        check(copy.existsSync()).isFalse();
      }
    });
    check(alone.parent.existsSync()).isFalse();
    check(other.existsSync()).isTrue();
  });

  test('a file that is not the app\'s is copied, and stays', () async {
    final elsewhere = await Directory.systemTemp.createTemp('conduit_other_');
    addTearDown(() => elsewhere.delete(recursive: true));
    final original = File('${elsewhere.path}/tides.txt')
      ..writeAsStringSync('High at six.');
    await run(() async {
      final file = await takePickedFile(original.path);
      check(await file.readAsString()).equals('High at six.');
      check(original.existsSync()).isTrue();
      await check(takePickedFile('${elsewhere.path}/gone.txt'))
          .throws<FileSystemException>();
      check(await files()).length.equals(1);
    });
  });
}
