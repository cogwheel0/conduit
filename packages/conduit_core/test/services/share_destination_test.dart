import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/chat/providers/attached_files_provider.dart';
import 'package:conduit_core/features/direct_connections/direct_connections.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/attachment_upload_queue.dart';
import 'package:conduit_core/services/media_upload.dart';
import 'package:conduit_core/services/share_import.dart';
import 'package:conduit_core/services/share_staging_cleanup.dart';
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

const _served = Model(id: 'server-model', name: 'Server model');

final class _Selected extends SelectedModel {
  _Selected(this.initial);

  final Model? initial;

  @override
  Model? build() => initial;
}

/// No discovery prunes the test's models.
final class _IdleDirectDiscovery extends DirectModelDiscoveryController {
  @override
  Future<DirectModelDiscoveryState> build() async =>
      DirectModelDiscoveryState();
}

/// Calls [taken] before it takes each file, with how many it was asked for.
final class _Queue extends AttachmentUploadQueue {
  void Function(int asked)? taken;
  var _asked = 0;

  @override
  Future<DurableAttachmentEnqueueResult> enqueueOrJoin({
    required String filePath,
    String? sourcePath,
    required String fileName,
    required int fileSize,
    String? mimeType,
    String? checksum,
    bool holdForOwner = false,
    String? durableKey,
    bool receiptHeld = false,
  }) {
    taken?.call(++_asked);
    return super.enqueueOrJoin(
      filePath: filePath,
      fileName: fileName,
      fileSize: fileSize,
      mimeType: mimeType,
      checksum: checksum,
      holdForOwner: holdForOwner,
      durableKey: durableKey,
      receiptHeld: receiptHeld,
    );
  }
}

/// A share under way, for a case to change things in.
final class _Share {
  _Share(this.container, this.queue, this.onDevice);

  final ProviderContainer container;
  final _Queue queue;
  final Model onDevice;

  /// What the default for new chats turns out to be, once it is known.
  final standard = Completer<Model?>();

  /// Once that default is asked for: the files are copied by then, where the
  /// new chat was opened before.
  final asked = Completer<void>();

  void Function()? whileCopied;

  /// Lets the time run out that a share waits for the default.
  void Function() endWait = () {};

  void openAnotherChat() => container
      .read(activeConversationProvider.notifier)
      .set(
        Conversation(
          id: 'chat-1',
          title: 'Tides',
          createdAt: DateTime.utc(2026),
          updatedAt: DateTime.utc(2026),
        ),
      );

  /// Another account signs in, whose chat has a model of this device.
  void changeAccount() {
    container.invalidate(openWebUiAuthSessionEpochProvider);
    pick(onDevice);
  }

  void pick(Model model) {
    container.read(isManualModelSelectionProvider.notifier).set(true);
    container.read(selectedModelProvider.notifier).set(model);
  }
}

final class _Case {
  const _Case(
    this.name, {
    required this.shown,
    required this.arrange,
    required this.uploaded,
    this.opened = true,
    this.files = 1,
    this.attempts = 1,
    this.queuedBefore = 0,
    this.meanwhile,
    this.handedBack,
    this.id = 'share-1',
  });

  final String name;

  /// The model chosen as the share is taken.
  final Model? Function(Model onDevice) shown;

  /// Whether the new chat was opened before, while the files were copied.
  final bool opened;
  final int files;
  final void Function(_Share share) arrange;

  /// Once the share waits for the default; nothing may have gone anywhere by
  /// then.
  final void Function(_Share share)? meanwhile;
  final int attempts;

  /// How many of its files the queue of the account before had taken.
  final int queuedBefore;

  /// Once the share was handed back, before it is tried again.
  final void Function(_Share share)? handedBack;

  /// Null for a share of the plugin's.
  final String? id;

  /// Whether the files go to the server; else they stay on this device.
  final bool uploaded;
}

final _cases = [
  _Case(
    "1: the new chat's model counts, not that of the chat shared from",
    shown: (onDevice) => onDevice,
    opened: false,
    arrange: (share) => share.standard.complete(_served),
    uploaded: true,
  ),
  _Case(
    '1: the same, with a default of this device',
    shown: (_) => _served,
    opened: false,
    arrange: (share) => share.standard.complete(share.onDevice),
    uploaded: false,
  ),
  _Case(
    '2: a model chosen while the file is copied counts',
    shown: (onDevice) => onDevice,
    arrange: (share) => share.whileCopied = () => share.pick(_served),
    uploaded: true,
  ),
  _Case(
    '3: a model chosen once the files are in the message box does not',
    shown: (onDevice) => onDevice,
    files: 2,
    arrange: (share) {
      share.standard.complete(share.onDevice);
      share.container.listen(attachedFilesProvider, (previous, _) {
        if (previous!.isEmpty) scheduleMicrotask(() => share.pick(_served));
      });
    },
    uploaded: false,
  ),
  _Case(
    '4: a default still being worked out is waited for',
    shown: (_) => null,
    arrange: (_) {},
    meanwhile: (share) => share.standard.complete(share.onDevice),
    uploaded: false,
  ),
  _Case(
    '4: a model chosen by hand ends that wait',
    shown: (_) => null,
    arrange: (_) {},
    meanwhile: (share) => share.pick(share.onDevice),
    uploaded: false,
  ),
  _Case(
    '4: a default that never answers, as after a change of account, holds up '
    'no other share',
    shown: (_) => null,
    arrange: (_) {},
    meanwhile: (share) {
      share.container.invalidate(openWebUiAuthSessionEpochProvider);
      share.container.invalidate(defaultModelProvider);
      share.endWait();
    },
    handedBack: (share) => share.standard.complete(share.onDevice),
    uploaded: false,
  ),
  _Case(
    "4: past the time a share waits, the server's model of the chat before is "
    'no answer',
    shown: (_) => _served,
    arrange: (_) {},
    meanwhile: (share) => share.endWait(),
    handedBack: (share) => share.standard.complete(share.onDevice),
    uploaded: false,
  ),
  _Case(
    '4: nor does it wait any longer once a model is chosen by hand',
    shown: (_) => _served,
    arrange: (_) {},
    meanwhile: (share) => share.endWait(),
    handedBack: (share) => share.pick(share.onDevice),
    uploaded: false,
  ),
  _Case(
    '4: where the default fails, the model on screen counts',
    shown: (_) => _served,
    arrange: (_) {},
    meanwhile: (share) => share.standard.completeError(StateError('None.')),
    uploaded: true,
  ),
  for (final id in [null, 'share-1'])
    _Case(
      '4: with no default, ${id == null ? 'a plugin' : 'a native'} share is '
      'handed back until a model is chosen',
      id: id,
      shown: (_) => null,
      opened: false,
      arrange: (share) => share.standard.complete(null),
      handedBack: (share) => share.pick(share.onDevice),
      uploaded: false,
    ),
  _Case(
    'a chat opened while the default is worked out does not get the file',
    shown: (_) => null,
    arrange: (_) {},
    meanwhile: (share) {
      share.openAnotherChat();
      share.pick(_served);
      share.standard.complete(share.onDevice);
    },
    handedBack: (_) {},
    uploaded: false,
  ),
  _Case(
    'nor does one opened while the file is copied',
    shown: (_) => null,
    arrange: (share) {
      share.standard.complete(share.onDevice);
      share.whileCopied = () {
        share.openAnotherChat();
        share.pick(_served);
      };
    },
    uploaded: false,
  ),
  _Case(
    '5: a second attempt goes where the first one went',
    shown: (_) => _served,
    files: 2,
    attempts: 2,
    arrange: (share) {
      share.standard.complete(_served);
      share.queue.taken = (asked) {
        if (asked != 2) return;
        share.pick(share.onDevice);
        throw StateError('Synthetic queue failure');
      };
    },
    uploaded: true,
  ),
  for (final fails in [true, false])
    _Case(
      "5: what one account's server was to get, another's is not: changed "
      '${fails ? 'before a second attempt' : 'between two files'}',
      shown: (_) => _served,
      files: 2,
      attempts: 2,
      queuedBefore: 1,
      arrange: (share) {
        share.standard.complete(_served);
        share.queue.taken = (asked) {
          if (asked != (fails ? 2 : 1)) return;
          share.changeAccount();
          if (fails) throw StateError('Synthetic queue failure');
        };
      },
      uploaded: false,
    ),
  _Case(
    '6: the second file goes where the first one went',
    shown: (_) => _served,
    files: 2,
    arrange: (share) {
      share.standard.complete(_served);
      share.queue.taken = (asked) {
        if (asked == 1) share.pick(share.onDevice);
      };
    },
    uploaded: true,
  ),
];

/// Where a shared file goes is decided once: by the new chat's model, when
/// that is known and the files are ready.
void main() {
  for (final row in _cases) {
    test(row.name, () async {
      final root = await Directory.systemTemp.createTemp('synthetic-share-');
      addTearDown(() => root.delete(recursive: true));
      final database = AppDatabase(NativeDatabase.memory());
      addTearDown(database.close);
      final uploaded = <String>[];
      final queue = _Queue();
      await queue.initialize(
        onUpload: (_, fileName, {cancelToken}) async {
          uploaded.add(fileName);
          return 'server-$fileName';
        },
        database: () => database,
      );
      addTearDown(queue.dispose);
      final registry = DirectModelRegistry();
      final onDevice = registry.replaceProfileModels(
        DirectConnectionProfile(
          id: 'device',
          name: 'Device',
          adapterKey: kOpenAiCompatibleAdapterKey,
          baseUrl: 'https://provider.example/v1',
        ),
        [DirectRemoteModel(id: 'model')],
      ).single;
      late final _Share share;
      final container = ProviderContainer(
        overrides: [
          apiServiceProvider.overrideWithValue(null),
          appDatabaseProvider.overrideWithValue(null),
          reviewerModeProvider.overrideWithValue(false),
          openWebUiAuthSessionEpochProvider.overrideWith((_) => Object()),
          directModelRegistryProvider.overrideWithValue(registry),
          directModelDiscoveryProvider.overrideWith(_IdleDirectDiscovery.new),
          attachmentUploadQueueProvider.overrideWithValue(queue),
          selectedModelProvider.overrideWith(
            () => _Selected(row.shown(onDevice)),
          ),
          defaultModelProvider.overrideWith((ref) async {
            if (!share.asked.isCompleted) share.asked.complete();
            final model = await share.standard.future;
            if (!ref.read(isManualModelSelectionProvider)) {
              ref.read(selectedModelProvider.notifier).set(model);
            }
            return model;
          }),
        ],
      );
      addTearDown(container.dispose);
      share = _Share(container, queue, onDevice);
      final uploads = Provider(
        (ref) => MediaUploadCoordinator(
          ref,
          convertImage: (_) async => null,
          encodeImage: (_) async => null,
          imageSize: (_) async => null,
          cacheImage: (_, _, _, _) {},
        ),
      );
      if (row.opened) {
        container
            .read(sharedAttachmentImportStatusProvider.notifier)
            .set(
              SharedAttachmentImportStatus(
                id: row.id,
                expectedFileCount: row.files,
                isInProgress: false,
                preparedComposer: true,
              ),
            );
      }
      row.arrange(share);
      final files = [
        for (var i = 0; i < row.files; i++)
          (File('${root.path}/tides-$i.txt')..writeAsStringSync('Six.')).path,
      ];
      final payload = IncomingShare(id: row.id, filePaths: files);
      var copies = 0;
      // The wait for the default ends when the case says so, not by the clock.
      final held = ZoneSpecification(
        createTimer: (self, parent, zone, duration, run) {
          if (duration != kDefaultModelWait) {
            return parent.createTimer(zone, duration, run);
          }
          final timer = parent.createTimer(zone, const Duration(days: 1), () {});
          share.endWait = () {
            timer.cancel();
            run();
          };
          return timer;
        },
      );
      Future<SharedPayloadProcessResult> process() => runZoned(
        zoneSpecification: held,
        () => container.read(shareImportProvider).process(
            payload,
            attachmentsAvailable: () => true,
            nativeStagingRootResolver: () async => null,
            incomingFileStager: (path) async {
              share.whileCopied?.call();
              final copy = '${root.path}/${copies++}-${path.split('/').last}';
              return (file: await File(path).copy(copy), copied: true);
            },
            stagedFileRollback: (path) async {
              await File(path).delete();
              return ShareStagingFileCleanupResult.removed;
            },
            uploads: () => container.read(uploads),
          ),
      );

      List<FileUploadState> attached() => container.read(attachedFilesProvider);
      final settled = Completer<void>();
      container.listen(attachedFilesProvider, (_, now) {
        if (!settled.isCompleted &&
            now.length == row.queuedBefore + row.files &&
            now.every((file) => file.status == FileUploadStatus.completed)) {
          settled.complete();
        }
      });

      for (var attempt = 1; attempt < row.attempts; attempt++) {
        check(await process()).equals(SharedPayloadProcessResult.retry);
      }
      var result = process();
      if (row.meanwhile case final meanwhile?) {
        await share.asked.future;
        check(attached()).isEmpty();
        check(uploaded).isEmpty();
        meanwhile(share);
      }
      if (row.handedBack case final handedBack?) {
        check(await result).equals(SharedPayloadProcessResult.retry);
        check(attached()).isEmpty();
        check(uploaded).isEmpty();
        // Its copies are gone, its files are not.
        check(root.listSync()).length.equals(row.files);
        // As the receiver does, which looks again when one of these changes.
        final imports = container.read(shareImportProvider);
        final letIn = Completer<void>();
        void look() {
          final admission = imports.fence.admit(
            payload,
            ready: () => !imports.waitsForDefault(payload),
          );
          if (admission == ShareAdmission.process && !letIn.isCompleted) {
            letIn.complete();
          }
        }

        look();
        check(letIn.isCompleted).equals(share.standard.isCompleted);
        container
          ..listen(defaultModelProvider, weak: true, (_, _) => look())
          ..listen(isManualModelSelectionProvider, (_, _) => look());
        handedBack(share);
        look();
        await letIn.future;
        result = process();
      }
      check(await result).equals(SharedPayloadProcessResult.processed);
      await settled.future;
      check(container.read(activeConversationProvider)).isNull();

      check(uploaded)
          .length
          .equals(row.queuedBefore + (row.uploaded ? row.files : 0));
      final now = attached().skip(row.queuedBefore);
      check(now).length.equals(row.files);
      for (final file in now) {
        check(file.fileId!).startsWith(row.uploaded ? 'server-' : 'direct-local:');
      }
    });
  }
}
