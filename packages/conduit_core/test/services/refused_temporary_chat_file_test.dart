/// The files of a new temporary chat the account may not have: its message is
/// refused, so they go nowhere.
library;

import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/attached_files_provider.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show prefilledInputTextProvider;
import 'package:conduit_core/features/chat/services/chat_send_route.dart';
import 'package:conduit_core/features/direct_connections/direct_connections.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/attachment_upload_queue.dart';
import 'package:conduit_core/services/file_refusal.dart';
import 'package:conduit_core/services/media_upload.dart';
import 'package:conduit_core/services/share_import.dart';
import 'package:conduit_core/services/share_staging_cleanup.dart';
import 'package:drift/native.dart';
import 'package:fake_async/fake_async.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

const _servers = Model(id: 'server-model', name: 'Server model');

final class _Selected extends SelectedModel {
  @override
  Model? build() => _servers;

  void pick(Model? model) => state = model;
}

/// Runs [_Coordinator.beforeItem] as an item of a native share comes.
final class _Coordinator extends MediaUploadCoordinator {
  _Coordinator(
    super.ref, {
    required super.convertImage,
    required super.encodeImage,
    required super.imageSize,
    required super.cacheImage,
  });

  void Function(int item)? beforeItem;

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
    beforeItem?.call(identity.itemOrdinal);
    return super.enqueueNativeShareUpload(
      filePath: filePath,
      fileName: fileName,
      identity: identity,
      fileSize: fileSize,
      mimeType: mimeType,
      checksum: checksum,
      publishAttachment: publishAttachment,
    );
  }
}

final _coordinator = Provider(
  (ref) => _Coordinator(
    ref,
    convertImage: (_) async => null,
    encodeImage: (_) async => null,
    imageSize: (_) async => null,
    cacheImage: (_, _, _, _) {},
  ),
);

void main() {
  late ProviderContainer container;
  late DirectModelRegistry registry;
  var mayAttach = true;
  var session = Object();
  late Directory directory;
  late List<String> uploaded;
  void Function()? whileDefaultSettles;

  /// A box with the server's model and the switch on, as it stays when it was
  /// turned on with a model of this device.
  Future<void> open({Future<Map<String, dynamic>>? permissions}) async {
    final database = AppDatabase(NativeDatabase.memory());
    addTearDown(database.close);
    directory = await Directory.systemTemp.createTemp('refused_temporary_');
    addTearDown(() => directory.delete(recursive: true));
    uploaded = [];
    whileDefaultSettles = null;
    final queue = AttachmentUploadQueue();
    await queue.initialize(
      onUpload: (_, fileName, {cancelToken}) async {
        uploaded.add(fileName);
        return 'server-$fileName';
      },
      database: () => database,
    );
    addTearDown(queue.dispose);
    registry = DirectModelRegistry();
    container = ProviderContainer(
      overrides: [
        apiServiceProvider.overrideWithValue(null),
        appDatabaseProvider.overrideWithValue(null),
        reviewerModeProvider.overrideWithValue(false),
        openWebUiAuthSessionEpochProvider.overrideWith((_) => session),
        directModelRegistryProvider.overrideWithValue(registry),
        selectedModelProvider.overrideWith(_Selected.new),
        defaultModelProvider.overrideWith((_) async {
          // Once the new chat that asks for it is made.
          await Future<void>.value();
          whileDefaultSettles?.call();
          return _servers;
        }),
        temporaryChatAllowedProvider.overrideWithValue(false),
        if (permissions == null)
          openWebUiAttachingSwitchedOnProvider.overrideWith((_) => mayAttach)
        else ...[
          currentUserProvider2.overrideWithValue(null),
          userPermissionsProvider.overrideWith((_) => permissions),
        ],
        attachmentUploadQueueProvider.overrideWithValue(queue),
      ],
    );
    addTearDown(container.dispose);
    // As the page does.
    container.listen(temporaryChatEnabledProvider, (_, _) {});
    container.read(temporaryChatEnabledProvider.notifier).set(true);
  }

  LocalAttachment picked() => LocalAttachment(
    file: File('${directory.path}/tides.txt')..writeAsStringSync('Hi!'),
    displayName: 'tides.txt',
  );

  List<FileUploadState> tray() => container.read(attachedFilesProvider);
  void pick(Model? model) =>
      (container.read(selectedModelProvider.notifier) as _Selected).pick(model);
  Future<void> add({bool pasted = false}) {
    final file = picked();
    container.read(attachedFilesProvider.notifier).addFiles([file]);
    final uploads = container.read(_coordinator);
    return (pasted ? uploads.enqueueUpload : uploads.upload)(
      filePath: file.file.path,
      fileName: file.displayName,
      fileSize: 3,
    );
  }

  void saysWhy(FileUploadState file) => check(file)
    ..has((f) => f.status, 'status').equals(FileUploadStatus.failed)
    ..has((f) => f.error, 'error').equals(kTemporaryChatNotAllowedMessage);

  test('go nowhere from an account that may not add files, and what is there '
      'already stays', () async {
    await open();
    container.read(temporaryChatEnabledProvider.notifier).set(false);
    await add();
    check(uploaded).deepEquals(['tides.txt']);

    mayAttach = false;
    addTearDown(() => mayAttach = true);
    container.invalidate(openWebUiAttachingSwitchedOnProvider);
    final late = LocalAttachment(
      file: File('${directory.path}/ebb.txt')..writeAsStringSync('Low.'),
      displayName: 'ebb.txt',
    );
    container.read(attachedFilesProvider.notifier).addFiles([late]);
    await check(
      container
          .read(_coordinator)
          .upload(filePath: late.file.path, fileName: 'ebb.txt', fileSize: 4),
    ).throws<UploadsNotAllowedException>();
    check(uploaded).deepEquals(['tides.txt']);
    final [first, second] = tray();
    check(first.fileId).equals('server-tides.txt');
    check(second)
      ..has((f) => f.status, 'status').equals(FileUploadStatus.failed)
      ..has((f) => f.refusal?.reason, 'refusal')
          .equals(FileRefusalReason.uploadsNotAllowed);
  });

  test('wait, as the app starts, for what the account may do', () async {
    final said = Completer<Map<String, dynamic>>();
    await open(permissions: said.future);
    container.read(temporaryChatEnabledProvider.notifier).set(false);
    final adding = check(add()).throws<UploadsNotAllowedException>();
    await pumpEventQueue();
    check(uploaded).isEmpty();
    said.complete({
      'chat': {'file_upload': false},
    });
    await adding;
    check(uploaded).isEmpty();
  });

  test('wait no longer than a moment for a server that does not answer', () {
    fakeAsync((async) {
      final container = ProviderContainer(
        overrides: [
          openWebUiAuthSessionEpochProvider.overrideWithValue(Object()),
          userPermissionsProvider.overrideWith(
            (_) => Completer<Map<String, dynamic>>().future,
          ),
        ],
      );
      addTearDown(container.dispose);
      var over = false;
      unawaited(
        accountPermissionsRead(container.read).then((_) => over = true),
      );
      async.elapse(kAccountPermissionsWait - const Duration(seconds: 1));
      check(over).isFalse();
      async.elapse(const Duration(seconds: 1));
      check(over).isTrue();
    });
  });

  const id = '11111111-2222-4333-8444-555555555555';

  /// An attempt at a native share of two files, as the native side stages them.
  Future<SharedPayloadProcessResult> Function() sharing(
    List<List<String>> named,
  ) {
    container.read(temporaryChatEnabledProvider.notifier).set(false);
    final staging = Directory('${directory.path}/$shareStagingDirectoryName')
      ..createSync();
    final share = IncomingShare(
      id: id,
      text: 'Which first?',
      filePaths: [
        for (final (index, name) in ['tides.txt', 'reeds.txt'].indexed)
          (File('${staging.path}/$id-$id-$index-$name')
                ..writeAsStringSync('Hi, $name!'))
              .path,
      ],
    );
    return () => container.read(shareImportProvider).process(
      share,
      attachmentsAvailable: () => true,
      nativeStagingRootResolver: () async => staging,
      uploads: () => container.read(_coordinator),
      onUploadsNotAllowed: named.add,
    );
  }

  test('of a share wait once for a server that does not answer', () async {
    await open(permissions: Completer<Map<String, dynamic>>().future);
    container.read(isManualModelSelectionProvider.notifier).set(true);
    var waits = 0;
    final attempt = sharing([]);
    // Each wait is over at once.
    final result = await runZoned(
      attempt,
      zoneSpecification: ZoneSpecification(
        createTimer: (_, parent, zone, duration, run) {
          if (duration != kAccountPermissionsWait) {
            return parent.createTimer(zone, duration, run);
          }
          waits++;
          return parent.createTimer(zone, Duration.zero, run);
        },
      ),
    );
    check(result).equals(SharedPayloadProcessResult.processed);
    check(tray()).length.equals(2);
    check(waits).equals(1);
  });

  test('of a share are not refused for an account that comes meanwhile and may '
      'add none: the share is tried again', () async {
    await open();
    addTearDown(() => mayAttach = true);
    final named = <List<String>>[];
    final attempt = sharing(named);
    container.read(_coordinator).beforeItem = (item) {
      if (item != 1) return;
      session = Object();
      mayAttach = false;
      container
        ..invalidate(openWebUiAuthSessionEpochProvider)
        ..invalidate(openWebUiAttachingSwitchedOnProvider);
    };
    check(await attempt()).equals(SharedPayloadProcessResult.retry);
    check(named).isEmpty();
  });

  // The right can go before the share, between two of its files, or between
  // two attempts, of which the first left a file in the queue.
  for (final (gone, taken) in [
    ('before it', <String>[]),
    ('after its first file', ['tides.txt']),
    ('after an attempt that queued its first file', ['tides.txt']),
  ]) {
    test('are left out of a share once, with its words kept and what is queued '
        'kept too, when the right goes $gone', () async {
      await open();
      addTearDown(() => mayAttach = true);
      void rightGoes() {
        mayAttach = false;
        container.invalidate(openWebUiAttachingSwitchedOnProvider);
      }

      final named = <List<String>>[];
      final uploads = container.read(_coordinator);
      final attempt = sharing(named);
      if (gone == 'before it') {
        rightGoes();
      } else if (gone == 'after its first file') {
        uploads.beforeItem = (item) => item == 1 ? rightGoes() : null;
      } else {
        uploads.beforeItem = (item) =>
            item == 1 ? throw StateError('The queue failed.') : null;
        check(await attempt()).equals(SharedPayloadProcessResult.retry);
        uploads.beforeItem = null;
        rightGoes();
      }

      check(await attempt()).equals(SharedPayloadProcessResult.processed);
      check(named).deepEquals([
        [
          for (final name in ['tides.txt', 'reeds.txt'])
            if (!taken.contains(name)) name,
        ],
      ]);
      check([for (final file in tray()) file.fileName]).deepEquals(taken);
      check(container.read(prefilledInputTextProvider)).equals('Which first?');
    });
  }

  Future<void> isRefused(Future<void> upload) async {
    await check(upload).throws<AttachmentRouteRefusedException>(
      (it) => it
          .has((e) => e.refusal, 'refusal')
          .equals(ChatSendRefusal.temporaryChatNotAllowed),
    );
    check(uploaded).isEmpty();
  }

  for (final pasted in [false, true]) {
    test('go nowhere, and up when added again with the switch off '
        '(pasted: $pasted)', () async {
      await open();
      await isRefused(add(pasted: pasted));
      saysWhy(tray().single);

      container.read(temporaryChatEnabledProvider.notifier).set(false);
      await container
          .read(_coordinator)
          .removeAttachment(tray().single.file.path);
      await add();
      check(uploaded).deepEquals(['tides.txt']);
      check(tray().single.fileId).equals('server-tides.txt');
    });
  }

  test('stay on this device for a model of its own', () async {
    await open();
    pick(
      registry.replaceProfileModels(
        DirectConnectionProfile(
          id: 'shed',
          name: 'Shed',
          adapterKey: kOllamaAdapterKey,
          baseUrl: 'https://shed.example',
        ),
        [DirectRemoteModel(id: 'reed')],
      ).single,
    );
    await add();
    check(uploaded).isEmpty();
    check(tray().single.fileId).isNotNull().startsWith('direct-local:');
  });

  test('go nowhere while no model is chosen', () async {
    await open();
    pick(null);
    await isRefused(add());
  });

  // An intent hands its picture over before it is in the box.
  test('are refused with why before they are in the box', () async {
    await open();
    final file = picked();
    await isRefused(
      container
          .read(_coordinator)
          .enqueueUpload(
            filePath: file.file.path,
            fileName: file.displayName,
            fileSize: 3,
            publishAttachment: file,
          ),
    );
    check(tray()).isEmpty();
  });

  for (final id in [null, id]) {
    test('are left out of a share, which names them and is over '
        '(${id == null ? "the plugin's" : 'native'})', () async {
      await open();
      container.read(isManualModelSelectionProvider.notifier).set(true);
      container
          .read(sharedAttachmentImportStatusProvider.notifier)
          .set(
            SharedAttachmentImportStatus(
              id: id,
              expectedFileCount: 2,
              isInProgress: false,
              preparedComposer: true,
            ),
          );
      // As the native side stages them.
      final staging = Directory('${directory.path}/$shareStagingDirectoryName')
        ..createSync();
      final prefix = id == null ? '' : '$id-$id-0-';
      final files = [
        for (final name in ['tides.txt', 'reeds.txt'])
          File('${staging.path}/$prefix$name')..writeAsStringSync('Hi!'),
      ];
      final copies = <String>[];
      final named = <List<String>>[];
      final imports = container.read(shareImportProvider);
      final share = IncomingShare(
        id: id,
        text: 'Which first?',
        filePaths: [for (final file in files) file.path],
      );
      // The plugin's opens its new chat here; the switch is on by then.
      whileDefaultSettles = () =>
          container.read(temporaryChatEnabledProvider.notifier).set(true);
      final result = await imports.process(
        share,
        attachmentsAvailable: () => true,
        nativeStagingRootResolver: () async => staging,
        incomingFileStager: id != null
            ? null
            : (path) async {
                copies.add('$path.copy');
                return (file: await File(path).copy(copies.last), copied: true);
              },
        stagedFileRollback: (path) async {
          await File(path).delete();
          return ShareStagingFileCleanupResult.removed;
        },
        uploads: () => container.read(_coordinator),
        onTemporaryChatNotAllowed: named.add,
      );
      check(result).equals(SharedPayloadProcessResult.processed);
      check(named).deepEquals([
        ['tides.txt', 'reeds.txt'],
      ]);
      check(tray()).isEmpty();
      check(container.read(prefilledInputTextProvider)).equals('Which first?');
      check(uploaded).isEmpty();
      // An upload of an earlier attempt may need what was shared.
      check([
        for (final file in files) file.existsSync(),
      ]).deepEquals([true, true]);
      check(copies.where((path) => File(path).existsSync())).isEmpty();
    });
  }
}
