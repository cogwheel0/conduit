import 'dart:async';
import 'dart:io';

import 'package:conduit/core/services/media_upload_controller.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/features/chat/providers/attached_files_provider.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/attachment_upload_queue.dart';
import 'package:conduit_core/services/share_staging_cleanup.dart';
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

/// When the app deletes the files it staged for an upload. A file a queued
/// draft lets go is cleaned up only once nothing names it:
/// not another draft holding the same file, nor the composer's tray. A file
/// kept on the device for a Direct or Apple model (not uploaded anywhere)
/// is the only copy the message will be read from.
void main() {
  test('releasing a queued draft leaves a file another draft or the tray '
      'still names', () async {
    final staging = Directory(
      '${Directory.systemTemp.path}/conduit-native-paste',
    );
    await staging.create();
    File staged(String name) {
      final file = File(
        '${staging.path}/123e4567-e89b-12d3-a456-4266141742$name.txt',
      )..writeAsStringSync(name);
      addTearDown(() async {
        if (await file.exists()) await file.delete();
      });
      return file;
    }

    FileUploadState onDevice(File file) => FileUploadState(
      file: file,
      fileName: file.uri.pathSegments.last,
      fileSize: 2,
      progress: 1,
      status: FileUploadStatus.completed,
      fileId: 'device-${file.path}',
    );

    final shared = staged('01');
    final trayHeld = staged('02');
    final alone = staged('03');
    final cleaned = <String>[];
    final aloneCleaned = Completer<void>();
    final container = ProviderContainer(
      overrides: [
        apiServiceProvider.overrideWithValue(null),
        selectedModelProvider.overrideWith(_NoModel.new),
        attachedFilesProvider.overrideWith(() => _Tray([onDevice(trayHeld)])),
        terminalAttachmentCleanupProvider.overrideWithValue((
          filePath, {
          required beforeDeleteAdmission,
          required canDelete,
        }) async {
          cleaned.add(filePath);
          if (filePath == alone.path && !aloneCleaned.isCompleted) {
            aloneCleaned.complete();
          }
          return false;
        }),
      ],
    );
    addTearDown(container.dispose);
    container.read(mediaUploadControllerProvider);
    final held = container.read(queuedDraftAttachmentsProvider.notifier)
      ..adopt([
        QueuedDraftAttachment(id: 'a', queueId: 'q', upload: onDevice(shared)),
        QueuedDraftAttachment(id: 'b', queueId: 'q', upload: onDevice(shared)),
        QueuedDraftAttachment(
          id: 'c',
          queueId: 'q',
          upload: onDevice(trayHeld),
        ),
        QueuedDraftAttachment(id: 'd', queueId: 'q', upload: onDevice(alone)),
      ]);

    // One draft of two lets the shared file go; the tray still holds the
    // other; then a file nothing else names, whose cleanup is the milestone.
    held.release('q', ['a']);
    held.release('q', ['c']);
    held.release('q', ['d']);
    await aloneCleaned.future;

    expect(cleaned, [alone.path]);
    expect(shared.existsSync(), isTrue);
    expect(trayHeld.existsSync(), isTrue);
  });

  test(
    'native share receipt key survives re-delivered re-encoded bytes',
    () async {
      final database = AppDatabase(NativeDatabase.memory());
      addTearDown(database.close);
      final stagingDirectory = Directory(
        '${Directory.systemTemp.path}/conduit-app-intents',
      );
      await stagingDirectory.create();
      final staged = File(
        '${stagingDirectory.path}/'
        '123e4567-e89b-12d3-a456-426614174130-shared.txt',
      );
      await staged.writeAsBytes([1, 2, 3]);
      addTearDown(() async {
        if (await staged.exists()) await staged.delete();
      });
      var uploadCalls = 0;
      final queue = AttachmentUploadQueue();
      await queue.initialize(
        onUpload: (filePath, fileName, {cancelToken}) async {
          uploadCalls++;
          return 'server-file';
        },
        database: () => database,
      );
      addTearDown(queue.dispose);

      // The app releases the staged bytes of each delivery on its own time.
      final firstReleased = Completer<void>();
      final secondReleased = Completer<void>();
      ProviderContainer buildContainer(Completer<void> released) =>
          ProviderContainer(
            overrides: [
              terminalAttachmentCleanupProvider.overrideWithValue((
                filePath, {
                required beforeDeleteAdmission,
                required canDelete,
              }) async {
                final cleaned = await cleanupTerminalAttachmentFile(
                  filePath,
                  beforeDeleteAdmission: (_) => beforeDeleteAdmission(),
                  canDelete: (_) => canDelete(),
                );
                if (!released.isCompleted) released.complete();
                return cleaned;
              }),
              apiServiceProvider.overrideWithValue(null),
              selectedModelProvider.overrideWith(_NoModel.new),
              attachmentUploadQueueProvider.overrideWithValue(queue),
              attachedFilesProvider.overrideWith(() => _Tray([])),
            ],
          );
      const identity = NativeShareUploadIdentity(
        payloadId: 'native-rejoin',
        itemOrdinal: 0,
      );

      final firstContainer = buildContainer(firstReleased);
      addTearDown(firstContainer.dispose);
      final firstAcceptance = await firstContainer
          .read(mediaUploadControllerProvider)
          .enqueueNativeShareUpload(
            filePath: staged.path,
            fileName: 'shared.txt',
            fileSize: 3,
            identity: identity,
            publishAttachment: LocalAttachment(
              file: staged,
              displayName: 'shared.txt',
            ),
          );
      // Taking it out releases the staged bytes; the held receipt row stays
      // because the native payload has not been acknowledged yet.
      await queue.untilUploaded();
      await firstContainer
          .read(mediaUploadControllerProvider)
          .removeAttachment(staged.path);
      await firstReleased.future;
      expect(await staged.exists(), isFalse);
      expect(uploadCalls, 1);
      expect(queue.queue.single.receiptHeld, isTrue);

      // Simulated restart: the unacknowledged payload is re-delivered and
      // in-place conversion re-encodes it to different bytes at the same
      // staged pathname. The durable key must not depend on those bytes.
      await staged.writeAsBytes([9, 8, 7, 6]);
      final restartContainer = buildContainer(secondReleased);
      addTearDown(restartContainer.dispose);
      final rejoinAcceptance = await restartContainer
          .read(mediaUploadControllerProvider)
          .enqueueNativeShareUpload(
            filePath: staged.path,
            fileName: 'shared.txt',
            fileSize: 4,
            identity: identity,
            publishAttachment: LocalAttachment(
              file: staged,
              displayName: 'shared.txt',
            ),
          );

      expect(rejoinAcceptance.receiptKey, firstAcceptance.receiptKey);
      expect(uploadCalls, 1);
      expect(queue.queue, hasLength(1));
      expect(queue.queue.single.fileId, 'server-file');
      await restartContainer
          .read(mediaUploadControllerProvider)
          .removeAttachment(staged.path);
      await secondReleased.future;
      expect(await staged.exists(), isFalse);

      await restartContainer
          .read(mediaUploadControllerProvider)
          .releaseNativeShareReceipts([rejoinAcceptance.receiptKey]);
      expect(queue.queue, isEmpty);
      expect(await database.attachmentQueueDao.getAll(), isEmpty);
    },
  );
}

extension on AttachmentUploadQueue {
  Future<void> untilUploaded() async {
    while (queue.single.status != QueuedAttachmentStatus.completed) {
      await queueStream.first;
    }
  }
}

final class _Tray extends AttachedFilesNotifier {
  _Tray(this.files);

  final List<FileUploadState> files;

  @override
  List<FileUploadState> build() => List.of(files);
}

final class _NoModel extends SelectedModel {
  @override
  Model? build() => null;
}
