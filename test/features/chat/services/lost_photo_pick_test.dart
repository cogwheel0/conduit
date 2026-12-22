import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit/core/services/media_upload_controller.dart';
import 'package:conduit/features/chat/services/file_attachment_service.dart';
import 'package:conduit/features/chat/services/lost_photo_pick.dart';
import 'package:conduit/features/navigation/providers/conversation_selection_provider.dart';
import 'package:conduit_core/conduit_core.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/providers/chat_entry_readiness_providers.dart';
import 'package:drift/native.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../../support/fake_time.dart';

const _heron = Model(id: 'heron', name: 'Heron');
const _blind = Model(
  id: 'heron',
  name: 'Heron',
  metadata: {
    'info': {
      'meta': {
        'capabilities': {'vision': false},
      },
    },
  },
);

class _Active extends ActiveConversationNotifier {
  _Active(this.chat);
  final Conversation? chat;
  @override
  Conversation? build() => chat;
  @override
  void set(Conversation? conversation) => state = conversation;
}

class _Selected extends SelectedModel {
  _Selected(this.model);
  final Model model;
  @override
  Model? build() => model;
}

class _Models extends Models {
  _Models(this.model);
  final Model model;
  @override
  Future<List<Model>> build() async => [model];
}

class _Temporary extends TemporaryChatEnabled {
  @override
  bool build() => false;
}

class _Selection extends ConversationSelection {
  _Selection(this.opened);
  final List<String> opened;
  @override
  Future<ConversationSelectionResult> select(Conversation summary) async {
    opened.add(summary.id);
    ref.read(activeConversationProvider.notifier).set(summary);
    return const ConversationSelectionResult.committed();
  }
}

class _Picker extends Fake implements FileAttachmentService {
  _Picker(this.photo);
  final Future<LocalAttachment?> Function() photo;
  @override
  Future<LocalAttachment?> takePhoto() => photo();
}

class _Uploads extends Fake implements MediaUploadController {
  _Uploads(this.uploaded);
  final List<String?> uploaded;
  @override
  dynamic noSuchMethod(Invocation invocation) {
    if (invocation.memberName != #upload) {
      return super.noSuchMethod(invocation);
    }
    uploaded.add(invocation.namedArguments[#fileName] as String?);
    return Future<void>.value();
  }
}

/// A photo taken while Android has closed the app behind the camera.
void main() {
  late AppDatabase database;
  late List<String> opened;
  late List<String?> uploaded;
  late List<LocalAttachment> lost;
  late int askedPlugin;

  setUp(() {
    database = AppDatabase(NativeDatabase.memory());
    addTearDown(database.close);
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    addTearDown(PreferencesStore.debugReset);
    opened = [];
    uploaded = [];
    lost = [];
    askedPlugin = 0;
  });

  ProviderContainer run({
    Conversation? active,
    Model model = _heron,
    Future<LocalAttachment?> Function()? photo,
  }) {
    final container = ProviderContainer(
      overrides: [
        chatEntryReadyProvider.overrideWithValue(true),
        primaryAccountKindProvider.overrideWithValue(
          PrimaryAccountKind.openWebUi,
        ),
        activeServerProvider.overrideWith((ref) async => null),
        currentUserProvider2.overrideWithValue(null),
        openWebUiAuthSessionEpochProvider.overrideWithValue(Object()),
        appDatabaseProvider.overrideWithValue(database),
        apiServiceProvider.overrideWithValue(null),
        activeConversationProvider.overrideWith(() => _Active(active)),
        selectedModelProvider.overrideWith(() => _Selected(model)),
        modelsProvider.overrideWith(() => _Models(model)),
        temporaryChatEnabledProvider.overrideWith(_Temporary.new),
        conversationSelectionProvider.overrideWith(() => _Selection(opened)),
        mediaUploadControllerProvider.overrideWithValue(_Uploads(uploaded)),
        fileAttachmentServiceProvider.overrideWithValue(
          _Picker(photo ?? () async => null),
        ),
        lostPhotosProvider.overrideWithValue(() async {
          askedPlugin++;
          return lost;
        }),
      ],
    );
    addTearDown(container.dispose);
    return container;
  }

  final harbour = withChatStorageProvenance(
    Conversation(
      id: 'harbour',
      title: 'Example',
      createdAt: DateTime.utc(2026),
      updatedAt: DateTime.utc(2026),
    ),
    ChatStorageKind.openWebUi,
  );

  /// The camera is open in the chat when the app closes: its call never
  /// returns.
  Future<void> closedBehindCamera() async {
    final cameraOpen = Completer<void>();
    final before = run(
      active: harbour,
      photo: () {
        cameraOpen.complete();
        return Completer<LocalAttachment?>().future;
      },
    );
    unawaited(pickPhotosForChat(before.read, fromCamera: true));
    await cameraOpen.future;
    before.dispose();
  }

  Future<LocalAttachment> photo(int bytes) async {
    final folder = await Directory.systemTemp.createTemp('lost-photo-test');
    addTearDown(() => folder.delete(recursive: true));
    final file = File('${folder.path}/shore.png');
    final open = await file.open(mode: FileMode.write);
    await open.truncate(bytes);
    await open.close();
    return LocalAttachment(file: file, displayName: 'shore.png');
  }

  List<String> tray(ProviderContainer container) => [
    for (final file in container.read(attachedFilesProvider)) file.fileName,
  ];

  test('is in the message box of its chat after the restart', () async {
    await closedBehindCamera();
    lost = [await photo(30)];
    final after = run();

    await after.read(lostPhotoPickProvider);

    check(after.read(activeConversationProvider)?.id).equals('harbour');
    check(tray(after)).deepEquals(['shore.png']);
    check(uploaded).deepEquals(['shore.png']);
  });

  test('is refused over 20 MB, as a fresh pick is', () async {
    await closedBehindCamera();
    lost = [await photo(20 * 1024 * 1024 + 1)];
    final after = run();
    // A PNG over the limit is converted first; with no converter it stays.
    TestWidgetsFlutterBinding.ensureInitialized();

    await after.read(lostPhotoPickProvider);

    check(opened).deepEquals(['harbour']);
    check(tray(after)).isEmpty();
  });

  test('is refused by a model that takes no pictures', () async {
    await closedBehindCamera();
    lost = [await photo(30)];
    final after = run(model: _blind);

    await after.read(lostPhotoPickProvider);

    check(opened).deepEquals(['harbour']);
    check(tray(after)).isEmpty();
  });

  fakeTimeTest('changes nothing when the camera was cancelled', () async {
    await closedBehindCamera();
    final after = run();

    await after.read(lostPhotoPickProvider);

    check(askedPlugin).isGreaterThan(1);
    check(opened).isEmpty();
    check(tray(after)).isEmpty();
  });

  test('is not looked for when the last picker had answered', () async {
    for (final answer in <Future<LocalAttachment?> Function()>[
      () async => null,
      () async => throw Exception('no camera'),
    ]) {
      final before = run(active: harbour, photo: answer);
      try {
        await pickPhotosForChat(before.read, fromCamera: true);
      } catch (_) {}
      check(PreferencesStore.containsKey(PreferenceKeys.pendingPhotoPick))
          .isFalse();
      await run().read(lostPhotoPickProvider);
    }
    check(askedPlugin).equals(0);
  });

  test('is Android\'s alone: iOS remembers nothing', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    await closedBehindCamera();

    check(PreferencesStore.containsKey(PreferenceKeys.pendingPhotoPick))
        .isFalse();
  });
}
