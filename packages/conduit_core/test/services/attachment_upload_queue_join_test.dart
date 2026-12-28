import 'dart:async';
import 'dart:io';

import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/services/attachment_upload_queue.dart';
import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:test/test.dart';

/// Rows an earlier run of the app left, and a queue that reads them.
void _unclaimed() {
  late AppDatabase database;
  late Directory folder;
  late AttachmentUploadQueue queue;
  final sent = <String>[];

  setUp(() async {
    database = AppDatabase(NativeDatabase.memory());
    addTearDown(database.close);
    folder = await Directory(
      '${Directory.systemTemp.path}/conduit-picked-files',
    ).create();
    sent.clear();
  });

  File staged(String name) {
    final id = '540f82e5-30cc-40c4-9d7a-${pid.toString().padLeft(12, '0')}';
    final file = File('${folder.path}/$id-$name')..writeAsStringSync(name);
    addTearDown(() {
      if (file.existsSync()) file.deleteSync();
    });
    return file;
  }

  Future<File> left(
    String name, {
    String? status,
    String? shareKey,
    String? source,
  }) async {
    final file = staged(name);
    await database.attachmentQueueDao.upsert(
      AttachmentQueueCompanion.insert(
        id: name,
        filePath: file.path,
        sourcePath: Value(source),
        fileName: name,
        fileSize: file.lengthSync(),
        checksum: Value('${sha256.convert(file.readAsBytesSync())}'),
        durableKey: Value(shareKey),
        receiptHeld: Value(shareKey != null),
        status: status ?? 'pending',
        enqueuedAt: 0,
      ),
    );
    return file;
  }

  Future<void> start({String? held, Set<String> drafts = const {}}) async {
    queue = AttachmentUploadQueue();
    addTearDown(queue.dispose);
    await queue.initialize(
      onUpload: (path, name, {cancelToken}) async {
        sent.add(name);
        return 'id-$name';
      },
      database: () => database,
      isHeld: (path) => path == held,
      inDrafts: () async => drafts,
    );
    await pumpEventQueue();
  }

  Future<List<String>> rows() async => [
    for (final row in await database.attachmentQueueDao.getAll()) row.id,
  ];

  test('an upload that nothing in the app holds any more does not go out, and '
      'its copy goes', () async {
    final waiting = await left('waiting.txt');
    final failed = await left('failed.txt', status: 'failed');
    final cut = await left('cut.txt', status: 'uploading');
    final done = await left('done.txt', status: 'completed');
    final held = await left('held.txt');
    await start(held: held.path);

    expect(sent, ['held.txt']);
    expect(await rows(), ['held.txt']);
    for (final gone in [waiting, failed, cut, done]) {
      expect(gone.existsSync(), isFalse);
    }
  });

  // The queue is built again while the app runs, too.
  test('one that is done leaves the file which a message box still shows', () async {
    final shown = await left('shown.png', status: 'completed');
    await start(held: shown.path);
    expect(shown.existsSync(), isTrue);
    expect(await rows(), ['shown.png']);
  });

  test('that of a converted picture is known by the picture which the message '
      'box holds', () async {
    const pasted = '/synthetic/pasted.jpg';
    final waiting = await left('waiting.jpg', source: pasted);
    final sending = await left(
      'sending.jpg',
      status: 'uploading',
      source: pasted,
    );
    await start(held: pasted);
    expect(sent, ['waiting.jpg']);
    expect(await rows(), ['waiting.jpg', 'sending.jpg']);
    expect([waiting, sending].every((copy) => copy.existsSync()), isTrue);
  });

  test('one whose end can\'t be stored keeps its file until it can', () async {
    final file = await left('waiting.txt');
    await database.customStatement(
      'CREATE TRIGGER full BEFORE UPDATE ON attachment_queue '
      "BEGIN SELECT RAISE(ABORT, 'disk full'); END",
    );
    await start();
    expect(sent, isEmpty);
    expect(file.existsSync(), isTrue);
    expect(await rows(), ['waiting.txt']);

    await database.customStatement('DROP TRIGGER full');
    await start();
    expect(sent, isEmpty);
    expect(file.existsSync(), isFalse);
    expect(await rows(), isEmpty);
  });

  test('one that ended, but whose clean-up failed, goes at a later start',
      () async {
    final file = await left('cancelled.txt', status: 'cancelled');
    await start();
    expect(file.existsSync(), isFalse);
    expect(await rows(), isEmpty);
  });

  test('that of a file which a stored draft names waits for the draft', () async {
    final file = await left('draft.txt');
    final done = await left('done.png', status: 'completed');
    await start(
      drafts: {file.uri.pathSegments.last, done.uri.pathSegments.last},
    );
    expect(sent, isEmpty);
    expect(await rows(), ['draft.txt', 'done.png']);
    expect(done.existsSync(), isTrue);
    expect(file.existsSync(), isTrue);
  });

  test('that of a share waits until the share comes again', () async {
    final file = await left('shared.txt', shareKey: 'share:0');
    await start();
    expect(sent, isEmpty);
    expect(file.existsSync(), isTrue);

    final join = await queue.enqueueOrJoin(
      filePath: file.path,
      fileName: 'shared.txt',
      fileSize: file.lengthSync(),
      durableKey: 'share:0',
      receiptHeld: true,
    );
    expect(join.inserted, isFalse);
    await pumpEventQueue();
    expect(sent, ['shared.txt']);
  });

  for (final status in ['pending', 'completed']) {
  test('that of a share that does not come again goes ($status)', () async {
    final file = await left(
      'shared.txt',
      status: status,
      shareKey: 'share:0',
    );
    await start();
    expect(file.existsSync(), isTrue);
    expect(queue.unclaimedShares, {'share:0'});
    await queue.releaseDurableReceipts(['share:0']);
    await pumpEventQueue();
    expect(sent, isEmpty);
    expect(await rows(), isEmpty);
    expect(file.existsSync(), isFalse);
  });
  }
}

void main() {
  _unclaimed();

  for (final insertFails in [true, false]) {
    test('a durable-key join waits for the first insert '
        '(${insertFails ? "which fails" : "which lands"})', () async {
      final database = AppDatabase(NativeDatabase.memory());
      addTearDown(database.close);
      if (insertFails) {
        await database.customStatement('''
            CREATE TRIGGER reject_attachment_queue_insert
            BEFORE INSERT ON attachment_queue
            BEGIN
              SELECT RAISE(ABORT, 'synthetic insert failure');
            END;
          ''');
      }
      final queue = AttachmentUploadQueue(idGenerator: () => 'first-row');
      addTearDown(queue.dispose);
      await queue.initialize(
        onUpload: (filePath, fileName, {cancelToken}) async => 'unused',
        database: () => database,
      );

      // Hold the database so the first insert is still pending when a
      // second staging copy of the same native item joins it.
      final transactionStarted = Completer<void>();
      final releaseTransaction = Completer<void>();
      addTearDown(() {
        if (!releaseTransaction.isCompleted) releaseTransaction.complete();
      });
      final blocker = database.transaction(() async {
        transactionStarted.complete();
        await releaseTransaction.future;
      });
      await transactionStarted.future;

      const durableKey = 'native-share-v2:synthetic-payload:0';
      Future<({QueuedAttachment item, bool inserted})> enqueue(String path) =>
          queue.enqueueOrJoin(
            filePath: path,
            fileName: 'meadow.jpg',
            fileSize: 4,
            durableKey: durableKey,
            holdForOwner: true,
            receiptHeld: true,
          );
      final first = enqueue('/tmp/staging-a/meadow.jpg');
      first.ignore();
      await pumpEventQueue();
      var joinSettled = false;
      final joined = enqueue('/tmp/staging-b/meadow.jpg')
        ..whenComplete(() => joinSettled = true).ignore();
      await pumpEventQueue();
      expect(joinSettled, isFalse);

      releaseTransaction.complete();
      await blocker;
      if (insertFails) {
        await expectLater(first, throwsA(anything));
        await expectLater(joined, throwsA(anything));
        expect(queue.queue, isEmpty);
      } else {
        final inserted = await first;
        final join = await joined;
        expect(inserted.inserted, isTrue);
        expect(join.inserted, isFalse);
        expect(join.item.id, inserted.item.id);
        expect(await database.attachmentQueueDao.getAll(), hasLength(1));
      }
    });
  }
}
