import 'dart:async';

import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/services/attachment_upload_queue.dart';
import 'package:drift/native.dart';
import 'package:test/test.dart';

void main() {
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
