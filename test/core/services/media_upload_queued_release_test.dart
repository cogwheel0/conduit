import 'dart:async';
import 'dart:io';

import 'package:conduit/core/services/media_upload_controller.dart';
import 'package:conduit_core/features/chat/providers/attached_files_provider.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

/// A file a queued draft lets go is cleaned up only once nothing names it:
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
