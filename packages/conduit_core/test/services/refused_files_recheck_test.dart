/// A file a model could not read, tried again for the next model chosen.
library;

import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/api_auth_interceptor.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/attached_files_provider.dart';
import 'package:conduit_core/features/chat/providers/chat_connection_notes.dart';
import 'package:conduit_core/features/chat/providers/chat_model_choice.dart';
import 'package:conduit_core/features/direct_connections/direct_connections.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/attachment_upload_queue.dart';
import 'package:conduit_core/services/file_refusal.dart';
import 'package:conduit_core/services/media_upload.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:drift/native.dart';
import 'package:riverpod/misc.dart' show Override;
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

const _server = Model(id: 'river', name: 'River');
final _profile = DirectConnectionProfile(
  id: 'local',
  name: 'Local',
  adapterKey: kOllamaAdapterKey,
  baseUrl: 'http://local.example',
);
const _picture = 'data:image/png;base64,AQ==';

final class _Selected extends SelectedModel {
  @override
  Model? build() => null;
}

final class _OpenChat extends ActiveConversationNotifier {
  @override
  Conversation? build() => null;
}

final class _Models extends Models {
  _Models(this.listed);

  final List<Model> Function() listed;

  @override
  Future<List<Model>> build() async => listed();
}

final class _Discovery extends DirectModelDiscoveryController {
  @override
  Future<DirectModelDiscoveryState> build() async =>
      DirectModelDiscoveryState(models: const []);
}

final class _Api extends ApiService {
  _Api(WorkerManager workers)
    : super(
        serverConfig: const ServerConfig(
          id: 'harbour',
          name: 'Harbour',
          url: 'https://owui.example',
        ),
        workerManager: workers,
      );

  /// All it has, hidden or not.
  List<Model> models = const [];

  /// What the next question waits for, once it was asked.
  Completer<void>? held;

  @override
  Future<List<Model>> getModels({
    bool includeHidden = false,
    ApiAuthSnapshot? authSnapshot,
  }) async {
    final now = models;
    final waits = held;
    held = null;
    await waits?.future;
    return includeHidden
        ? now
        : now.where((model) => !model.isHidden).toList();
  }
}

final class _Hermes extends HermesConfigController {
  @override
  HermesConfig build() => const HermesConfig(
    enabled: true,
    baseUrl: 'https://hermes.example/v1',
    apiKey: 'key',
  );

  void turnOff() => state = state.copyWith(enabled: false);
}

final class _Notes extends ChatConnectionNotes {
  _Notes({required this.readable});

  bool readable;

  @override
  Map<String, ChatNotes> build() =>
      readable ? const {} : throw StateError('The store cannot be read.');
}

void main() {
  late Directory folder;
  late ProviderContainer container;
  late void Function(ApiService? api, List<Override> more) containerWith;
  late Provider<MediaUploadCoordinator> uploads;
  late Model blind;
  late Model sighted;
  late Completer<Model?> standIn;
  late List<String> sent;
  late List<Model> listed;
  Future<String?> Function() encode = () async => _picture;

  setUp(() async {
    folder = Directory.systemTemp.createTempSync('refused-files');
    encode = () async => _picture;
    sent = [];
    standIn = Completer();
    final database = AppDatabase(NativeDatabase.memory());
    final queue = AttachmentUploadQueue();
    await queue.initialize(
      onUpload: (path, name, {cancelToken}) async {
        sent.add(name);
        return 'file-${sent.length}';
      },
      database: () => database,
    );
    final registry = DirectModelRegistry();
    [blind, sighted] = registry.replaceProfileModels(
      _profile,
      [
        DirectRemoteModel(id: 'blind'),
        DirectRemoteModel(id: 'sighted', isMultimodal: true),
      ],
    );
    listed = [blind, sighted];
    uploads = Provider(
      (ref) => MediaUploadCoordinator(
        ref,
        convertImage: (_) async => null,
        encodeImage: (_) => encode(),
        imageSize: (_) async => null,
        cacheImage: (_, _, _, _) {},
      ),
    );
    containerWith = (api, more) => container = ProviderContainer(
      retry: (_, _) => null,
      overrides: [
        apiServiceProvider.overrideWithValue(api),
        ...more,
        reviewerModeProvider.overrideWithValue(false),
        currentUserProvider2.overrideWithValue(null),
        activeServerProvider.overrideWith((ref) async => null),
        selectedModelProvider.overrideWith(_Selected.new),
        activeConversationProvider.overrideWith(_OpenChat.new),
        modelsProvider.overrideWith(() => _Models(() => listed)),
        directModelDiscoveryProvider.overrideWith(_Discovery.new),
        defaultModelProvider.overrideWith((ref) => standIn.future),
        directModelRegistryProvider.overrideWithValue(registry),
        attachmentUploadQueueProvider.overrideWithValue(queue),
      ],
    );
    containerWith(null, const []);
    addTearDown(() async {
      container.dispose();
      queue.dispose();
      await database.close();
      folder.deleteSync(recursive: true);
    });
  });

  void choose(Model model) =>
      container.read(selectedModelProvider.notifier).set(model);

  /// Completes once every file was taken or refused, and none is tried again.
  Future<void> settle() async {
    await pumpEventQueue();
    // A file is read from the disk, which no number of turns covers.
    final settled = Completer<void>();
    final files = container.listen(attachedFilesProvider, (_, files) {
      if (!settled.isCompleted &&
          files.every(
            (file) =>
                file.status == FileUploadStatus.completed ||
                file.status == FileUploadStatus.failed,
          )) {
        settled.complete();
      }
    }, fireImmediately: true);
    await settled.future;
    files.close();
    await pumpEventQueue();
  }

  Future<void> attach(String name, {int bytes = 1}) async {
    final file = File('${folder.path}/$name');
    file.openSync(mode: FileMode.write)
      ..truncateSync(bytes)
      ..closeSync();
    container.read(attachedFilesProvider.notifier).addFiles([
      LocalAttachment(file: file, displayName: name),
    ]);
    await container
        .read(uploads)
        .upload(filePath: file.path, fileName: name)
        .then((_) {}, onError: (_) {});
  }

  FileUploadState only() => container.read(attachedFilesProvider).single;

  test('a picture a Direct model does not read is taken by the next one that '
      'does', () async {
    choose(blind);
    await attach('river.png');
    check(only().refusal?.reason).equals(FileRefusalReason.modelReadsNoImages);

    choose(sighted);
    await settle();
    check(only())
      ..has((file) => file.status, 'status').equals(FileUploadStatus.completed)
      ..has((file) => file.fileId, 'id').equals(_picture);
    check(sent).isEmpty();
  });

  test('a file is refused by the model its chat turned out to have, not by the '
      'one chosen before that was known', () async {
    for (final before in [null, sighted]) {
      standIn = Completer();
      container.invalidate(defaultModelProvider);
      if (before != null) choose(before);
      final date = DateTime(2026);
      container
          .read(activeConversationProvider.notifier)
          .set(
            annotateConversationStorage(
              Conversation(
                id: 'river-${before?.id}',
                title: 'River',
                createdAt: date,
                updatedAt: date,
                model: DirectModelId.encode('local', 'gone'),
              ),
              ChatStorageKind.directLocal,
            ),
          );
      final refused = attach('river.png');
      await pumpEventQueue();
      standIn.complete(blind);
      await refused;
      check(container.read(selectedModelProvider)).equals(blind);
      check(only().refusal?.reason)
          .equals(FileRefusalReason.modelReadsNoImages);

      applyChatModelPick(
        container,
        sighted,
        target: captureChatModelPickTarget(container),
      );
      await settle();
      check(because: 'before: ${before?.name}', only().fileId).equals(_picture);
      container.read(attachedFilesProvider.notifier).clearAll();
    }
  });

  for (final (back, cleared) in [(false, false), (true, false), (true, true)]) {
    test('a file in a chat whose model is gone waits for '
        '${back ? 'it to come back' : 'another'}'
        '${cleared ? ', with none selected' : ''}', () async {
      final gone = Model(id: DirectModelId.encode('local', 'gone'), name: '');
      final date = DateTime(2026);
      container
          .read(activeConversationProvider.notifier)
          .set(
            annotateConversationStorage(
              Conversation(
                id: 'river',
                title: 'River',
                createdAt: date,
                updatedAt: date,
                model: gone.id,
              ),
              ChatStorageKind.directLocal,
            ),
          );
      if (!cleared) choose(gone);
      standIn.complete(null);
      final attached = attach('river.png');
      await pumpEventQueue();
      check(only().status).equals(FileUploadStatus.pending);

      if (back) {
        listed = container
            .read(directModelRegistryProvider)
            .replaceProfileModels(_profile, [
              DirectRemoteModel(id: 'gone', isMultimodal: true),
            ]);
        container.invalidate(modelsProvider);
      } else {
        applyChatModelPick(
          container,
          sighted,
          target: captureChatModelPickTarget(container),
        );
      }
      await attached;
      await settle();
      check(only().fileId).equals(_picture);
      check(sent).isEmpty();
    });
  }

  group('a file in an Open WebUI chat whose model is gone', () {
    const gone = Model(id: 'gone', name: 'Gone');
    late _Api api;
    late _Notes notes;

    setUp(() {
      final workers = WorkerManager();
      addTearDown(workers.dispose);
      api = _Api(workers);
    });

    Future<void> attachIn({
      required bool signedIn,
      bool noted = true,
      void Function()? once,
    }) async {
      final date = DateTime(2026);
      container.dispose();
      containerWith(signedIn ? api : null, [
        isAuthenticatedProvider2.overrideWithValue(signedIn),
        openWebUiDirectConnectionsMovedToTetherProvider
            .overrideWithValue(false),
        chatConnectionNotesProvider.overrideWith(
          () => notes = _Notes(readable: noted),
        ),
        hermesConfigProvider.overrideWith(_Hermes.new),
        hermesSecretsLoadingProvider.overrideWithBuild((_, _) => false),
        hermesDesktopModelsProvider.overrideWith((ref) async => const []),
      ]);
      container
          .read(activeConversationProvider.notifier)
          .set(
            Conversation(
              id: 'river',
              title: 'River',
              createdAt: date,
              updatedAt: date,
              model: gone.id,
            ),
          );
      standIn.complete(null);
      once?.call();
      attach('river.png').ignore();
      await pumpEventQueue();
    }

    for (final attached in [true, false]) {
      test('is refused once Hermes, whose model was picked in it, is turned '
          'off${attached ? ', and waits until then' : ''}', () async {
        void turnOff() =>
            (container.read(hermesConfigProvider.notifier) as _Hermes)
                .turnOff();
        await attachIn(
          signedIn: true,
          once: () {
            applyChatModelPick(
              container,
              hermesDesktopModel(modelId: 'tern', name: 'Tern', provider: ''),
              target: captureChatModelPickTarget(container),
            );
            if (!attached) turnOff();
          },
        );
        if (attached) {
          check(only().status).equals(FileUploadStatus.pending);
          turnOff();
          // The list is put together again without Hermes's models.
          container.invalidate(modelsProvider);
          await pumpEventQueue();
        }
        check(only().status).equals(FileUploadStatus.failed);
      });
    }

    test('is refused at once while signed out', () async {
      await attachIn(signedIn: false);
      check(only().status).equals(FileUploadStatus.failed);
    });

    test('goes on once the server has it again, hidden from the lists', () async {
      await attachIn(signedIn: true);
      check(only().status).equals(FileUploadStatus.pending);

      api.models = const [
        Model(id: 'gone', name: 'Gone', metadata: {'hidden': true}),
      ];
      await container.read(modelsProvider.notifier).refresh();
      check(container.read(modelsProvider).value!.map((model) => model.id))
          .not((ids) => ids.contains('gone'));
      await settle();
      check(sent).deepEquals(['river.png']);
    });

    for (final again in [false, true]) {
      test('goes on where the server has it again while it is asked'
          '${again ? ' once more' : ''}, and that question fails', () async {
        void serverRead(int day) => container
            .read(serverModelsReadAtProvider.notifier)
            .set(DateTime(2026, 1, day));
        final asked = Completer<void>();
        if (!again) api.held = asked;
        await attachIn(signedIn: true);
        if (again) {
          api.held = asked;
          serverRead(2);
          await pumpEventQueue();
        }
        check(api.held).isNull();

        api.models = const [gone];
        serverRead(3);
        await pumpEventQueue();
        check(only().status).equals(FileUploadStatus.pending);
        asked.completeError(StateError('The server cannot be reached.'));
        await settle();
        check(sent).deepEquals(['river.png']);
      });
    }

    test('goes on once it can be read who answered the chat', () async {
      api.models = const [gone];
      await attachIn(signedIn: true, noted: false);
      check(only().status).equals(FileUploadStatus.pending);

      notes.readable = true;
      notes.readAgain();
      await settle();
      check(sent).deepEquals(['river.png']);
    });
  });

  test('a model of a server gets no file kept for one of this device, and the '
      'file says why', () async {
    choose(blind);
    await attach('river.png');
    choose(_server);
    await settle();
    check(only().refusal?.reason)
        .equals(FileRefusalReason.attachedForAnotherModel);

    choose(blind);
    await settle();
    check(only().refusal?.reason).equals(FileRefusalReason.modelReadsNoImages);

    choose(sighted);
    await settle();
    check(only().status).equals(FileUploadStatus.completed);
    check(sent).isEmpty();
  });

  test(
    'a file refused for itself, and one that was taken, are left alone',
    () async {
      choose(sighted);
      await attach('long.txt', bytes: kDirectMaxLocalDocumentBytes + 1);
      await attach('fine.png');
      final before = container.read(attachedFilesProvider);
      check(before.first.refusal?.reason)
          .equals(FileRefusalReason.fileTooLarge);
      check(before.last.status).equals(FileUploadStatus.completed);

      for (final next in [blind, _server]) {
        choose(next);
        await settle();
      }
      final after = container.read(attachedFilesProvider);
      check(after.first).identicalTo(before.first);
      check(after.last).identicalTo(before.last);
      check(sent).isEmpty();
    },
  );

  test('a model chosen before, right at and after a refusal is asked', () async {
    // The refusal is over within a turn: no step of it waits here.
    for (var turns = 0; turns < 4; turns++) {
      choose(blind);
      final refused = attach('river-$turns.png');
      for (var i = 0; i < turns; i++) {
        await null;
      }
      choose(sighted);
      await refused;
      await settle();
      check(
        because: 'chosen after $turns turns',
        only().fileId,
      ).equals(_picture);
      container.read(attachedFilesProvider.notifier).clearAll();
    }
  });

  test('a model chosen while the refusal waits for another file to be prepared '
      'is asked', () async {
    final preparing = Completer<void>();
    final prepared = Completer<String?>();
    encode = () {
      preparing.complete();
      return prepared.future;
    };
    choose(sighted);
    final first = attach('first.png');
    await preparing.future;
    encode = () async => _picture;

    choose(blind);
    final refused = attach('river.png');
    await pumpEventQueue();
    check(container.read(attachedFilesProvider).last.status)
        .equals(FileUploadStatus.pending);
    choose(sighted);
    prepared.complete(_picture);
    await first;
    await refused;
    await settle();
    check([
      for (final file in container.read(attachedFilesProvider)) file.fileId,
    ]).deepEquals([_picture, _picture]);
  });
}
