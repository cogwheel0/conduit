import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:conduit_core/features/chat/providers/attached_files_provider.dart';
import 'package:conduit_core/features/direct_connections/direct_connections.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/librechat/models/librechat_model.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/attachment_upload_queue.dart';
import 'package:conduit_core/services/media_upload.dart';
import 'package:conduit_core/services/share_import.dart';
import 'package:conduit_core/services/share_staging_cleanup.dart';
import 'package:mocktail/mocktail.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

typedef _Row = Map<String, dynamic>;

class _Queue extends Fake implements AttachmentUploadQueue {
  @override
  final queue = <QueuedAttachment>[];
}

const _served = Model(id: 'ruby', name: 'Ruby');

class _ServedModel extends SelectedModel {
  @override
  Model? build() => _served;
}

class _Uploads extends Fake implements MediaUploadCoordinator {
  _Uploads(this.items);
  final List<String> items;

  @override
  Future<NativeShareUploadAcceptance> enqueueNativeShareUpload({
    required String filePath,
    required String fileName,
    required NativeShareUploadIdentity identity,
    int? fileSize,
    String? mimeType,
    String? checksum,
    LocalAttachment? publishAttachment,
  }) async {
    final action = items[identity.itemOrdinal];
    if (action == 'reject') throw StateError('Synthetic admission failure');
    return NativeShareUploadAcceptance(
      receiptKey: identity.itemOrdinal.toString(),
      providedPathOwned: action == 'owned',
    );
  }
}

void main() {
  final data = jsonDecode(
    File('test/fixtures/attachment_share_lifecycle.json').readAsStringSync(),
  ) as _Row;
  Iterable<_Row> rows(String key) => (data[key] as List).cast<_Row>();

  test(
    'detaching revokes publication, replacing also revokes unlink',
    () async {
      for (final row in rows('ownership')) {
        final attempt = UploadAttempt(generation: row['generation'] as int);
        final latest = row['latest'] as int?;
        final active = switch (row['active']) {
          'self' => attempt,
          'replacement' => UploadAttempt(generation: latest!),
          _ => null,
        };
        if (row['cancel'] == true) await attempt.cancel();
        expect(attempt.canPublish(latest, active), row['publish']);
        expect(attempt.canDeleteSource(latest, active), row['delete']);
      }
    },
  );

  test(
    'cancellation waits for queue admission and shares one cleanup',
    () async {
      for (final row in rows('cancellation')) {
        final attempt = UploadAttempt(generation: 1);
        var calls = 0;
        Future<void> cleanup() async {
          calls++;
        }

        final handler = row['handler'];
        if (handler == 'installed') await attempt.installCancelHandler(cleanup);
        if (handler == 'late' || handler == 'unavailable') {
          attempt.expectCancelHandler();
        }
        final canceled = attempt.cancel();
        expect(attempt.isJoinable, isFalse);
        if (handler == 'late') await attempt.installCancelHandler(cleanup);
        if (handler == 'unavailable') attempt.resolveCancelHandlerUnavailable();
        expect(await canceled, row['queueOwnsCleanup']);
        expect(await attempt.cancel(), row['queueOwnsCleanup']);
        expect(calls, row['calls']);
      }
    },
  );

  test('retry consults the queue snapshot before listener delivery', () {
    for (final row in rows('retry')) {
      final file = FileUploadState(
        file: File(row['remote'] == true ? 'remote://gem' : 'gem.txt'),
        fileName: 'gem.txt',
        fileSize: 1,
        progress: 0,
        status: FileUploadStatus.values.byName(row['status'] as String),
      );
      UploadAttempt? attempt;
      final status = row['queue'] as String?;
      if (status != null) {
        final queue = _Queue();
        if (status != 'missing') {
          queue.queue.add(
            QueuedAttachment(
              id: 'row',
              filePath: file.file.path,
              fileName: file.fileName,
              fileSize: 1,
              status: QueuedAttachmentStatus.values.byName(status),
            ),
          );
        }
        attempt = UploadAttempt(generation: 1)..bindQueueItem(queue, 'row');
      }
      expect(canRetryQueuedUpload(file, attempt), row['retry'], reason: '$row');
    }
  });

  test('native ownership follows the selected backend', () {
    final models = {
      'openWebUi': Model(id: 'ruby', name: 'Ruby'),
      'hermes': hermesSyntheticModel(),
      'direct': DirectModelRegistry().replaceProfileModels(
        DirectConnectionProfile(
          id: 'opal',
          name: 'Opal',
          adapterKey: kOllamaAdapterKey,
          baseUrl: 'https://opal.example.invalid',
        ),
        [DirectRemoteModel(id: 'stone')],
      ).single,
      'libreChat': libreChatCatalog(
        startupConfig: const {},
        endpoints: const {
          'Gem': {'order': 1, 'type': 'custom'},
        },
        models: const {
          'Gem': ['mica'],
        },
      ).single,
    };
    for (final row in rows('nativeOwners')) {
      final source = row['directSource'] as String?;
      expect(
        nativeShareOwnership(
          models[row['model']]!,
          directSource: source == null
              ? null
              : DirectModelSource.values.byName(source),
        ).name,
        row['owner'],
      );
    }
  });

  test('admission distinguishes native records from unkeyed plugin input', () {
    for (final row in rows('admission')) {
      final payload = IncomingShare(
        id: row['id'] as String?,
        text: row['text'] as String,
      );
      expect(payload.isValidNativeImport, row['native']);
      final step = NativeShareProcessingFence().admit(
        payload,
        ready: () => shareComposerReady(
          chatReady: row['ready'] as bool,
          hasModel: row['model'] as bool,
        ),
      );
      expect(step.name, row['step']);
    }
  });

  test(
    'only terminal outcomes ack and a deferred ack bypasses readiness',
    () async {
      for (final row in rows('acknowledgement')) {
        final fence = NativeShareProcessingFence();
        IncomingShare payload() =>
            IncomingShare(id: row['id'] as String?, text: 'Orbit');
        final sent = <String>[];
        final ack = await fence.acknowledge(
          payload: payload(),
          result: SharedPayloadProcessResult.values.byName(
            row['result'] as String,
          ),
          send: (id) async {
            sent.add(id);
            return row['send'] as bool;
          },
        );
        expect(sent, row['sent']);
        expect(ack, row['ack']);
        expect(fence.admit(payload(), ready: () => false).name, row['next']);
      }
    },
  );

  test('receipt survives conversion and restart by id and item ordinal', () {
    final row = data['receipt'] as _Row;
    expect(
      nativeShareReceiptKey(
        NativeShareUploadIdentity(
          payloadId: row['id'] as String,
          itemOrdinal: row['ordinal'] as int,
        ),
      ),
      row['key'],
    );
  });

  for (final row in rows('batches')) {
    test(
      'batch ownership and rollback ${row['items']} ${row['unlinkFailures'] ?? 0}',
      () async {
        final container = ProviderContainer(
          overrides: [
            apiServiceProvider.overrideWithValue(null),
            selectedModelProvider.overrideWith(_ServedModel.new),
            defaultModelProvider.overrideWith((ref) async => _served),
          ],
        );
        addTearDown(container.dispose);
        final session = container.read(shareImportProvider);
        const id = 'lunar';
        final uploads = _Uploads((row['items'] as List).cast<String>());
        final root = await Directory.systemTemp.createTemp('synthetic-share-');
        addTearDown(() => root.delete(recursive: true));
        final files = [
          for (var i = 0; i < uploads.items.length; i++)
            (File('${root.path}/$i')..writeAsStringSync('gem')).path,
        ];
        IncomingShare payload() => IncomingShare(id: id, filePaths: files);
        container
            .read(sharedAttachmentImportStatusProvider.notifier)
            .set(
              SharedAttachmentImportStatus(
                id: id,
                expectedFileCount: files.length,
                isInProgress: false,
                preparedComposer: true,
              ),
            );
        final rollback = <int>[];
        var failures = row['unlinkFailures'] as int? ?? 0;
        var staged = 0;
        Future<SharedPayloadProcessResult> process() => session.process(
          payload(),
          uploads: () => uploads,
          attachmentsAvailable: () => true,
          nativeStagingRootResolver: () async => null,
          incomingFileStager: (path) async {
            staged++;
            return (file: File('$path.copy'), copied: true);
          },
          stagedFileRollback: (path) async {
            rollback.add(files.indexOf(path.replaceFirst('.copy', '')));
            return failures-- > 0
                ? ShareStagingFileCleanupResult.failed
                : ShareStagingFileCleanupResult.removed;
          },
        );
        final result = await process();
        expect(result.name, row['result']);
        if (row['retryBlocked'] == true) {
          expect(await process(), SharedPayloadProcessResult.retry);
          expect(staged, files.length);
        }
        expect(rollback, row['rollback']);
        final released = <int>[];
        Future<bool> ack(bool success) => session.acknowledge(
          payload: payload(),
          result: result,
          send: (_) async => success,
          release: (keys) async => released.addAll(keys.map(int.parse)),
        );
        expect(await ack(false), isFalse);
        expect(released, isEmpty);
        expect(await ack(true), result == SharedPayloadProcessResult.processed);
        expect(released, row['receipts']);
      },
    );
  }
}
