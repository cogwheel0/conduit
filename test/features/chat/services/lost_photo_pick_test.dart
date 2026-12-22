import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit/core/services/media_upload_controller.dart';
import 'package:conduit/features/chat/services/file_attachment_service.dart';
import 'package:conduit/features/chat/services/lost_photo_pick.dart';
import 'package:conduit_core/conduit_core.dart';
import 'package:conduit_core/database/account_storage_isolation.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/composer/pending_photo_pick.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show isLoadingConversationProvider;
import 'package:conduit_core/features/hermes/models/hermes_capabilities.dart';
import 'package:conduit_core/features/hermes/models/hermes_connection_profile.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart'
    show
        hermesActiveConnectionIdProvider,
        hermesCapabilitiesProvider,
        hermesConnectionsProvider;
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/providers/chat_entry_readiness_providers.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:drift/native.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' show AppLifecycleState;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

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
  @override
  void set(Model? model, {bool allowHidden = false}) => state = model;
}

class _Models extends Models {
  _Models(this.model);
  final Model model;
  @override
  Future<List<Model>> build() async => [model];
  void list(Model model) => state = AsyncData([model]);
}

class _Isolation extends OpenWebUiAccountStorageIsolation {
  @override
  void build() {}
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
  late List<String?> uploaded;
  late List<LocalAttachment>? lost;
  late int askedPlugin;
  late List<String> pluginCalls;

  /// What the plugin's camera does: the path of its photo.
  late Future<String?> Function() camera;

  setUp(() {
    TestWidgetsFlutterBinding.ensureInitialized();
    database = AppDatabase(NativeDatabase.memory());
    addTearDown(database.close);
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    addTearDown(PreferencesStore.debugReset);
    uploaded = [];
    lost = null;
    askedPlugin = 0;
    pluginCalls = [];
    camera = () async => null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/image_picker'),
          (call) async {
            pluginCalls.add(call.method);
            return call.method == 'pickImage' ? await camera() : null;
          },
        );
  });

  final harbour = withChatStorageProvenance(
    Conversation(
      id: 'harbour',
      title: 'Example',
      createdAt: DateTime.utc(2026),
      updatedAt: DateTime.utc(2026),
    ),
    ChatStorageKind.openWebUi,
  );

  ProviderContainer run({
    Conversation? active,
    Model model = _heron,
    HermesCapabilities? hermes,
    Future<Conversation>? chatLoad,
  }) {
    final container = ProviderContainer(
      overrides: [
        chatEntryReadyProvider.overrideWithValue(true),
        primaryAccountKindProvider.overrideWithValue(
          PrimaryAccountKind.openWebUi,
        ),
        activeServerProvider.overrideWith(
          (ref) async => const ServerConfig(
            id: 'red',
            name: 'Red',
            url: 'https://red.example.com',
          ),
        ),
        currentUserProvider2.overrideWithValue(null),
        openWebUiAuthSessionEpochProvider.overrideWithValue(Object()),
        appDatabaseProvider.overrideWithValue(database),
        apiServiceProvider.overrideWithValue(null),
        activeConversationProvider.overrideWith(() => _Active(active)),
        selectedModelProvider.overrideWith(() => _Selected(model)),
        modelsProvider.overrideWith(() => _Models(model)),
        appSettingsProvider.overrideWithValue(const AppSettings()),
        isAuthenticatedProvider2.overrideWithValue(true),
        authTokenProvider3.overrideWithValue('synthetic'),
        openWebUiAccountStorageIsolationProvider.overrideWith(_Isolation.new),
        loadConversationProvider(conversationScopedId(harbour))
            .overrideWith((ref) => chatLoad ?? harbour),
        hermesActiveConnectionIdProvider.overrideWithValue('shed'),
        hermesConnectionsProvider.overrideWithValue(const [
          HermesConnectionProfile(
            id: 'shed',
            name: 'Shed',
            documentTrustPrincipalId: 'wren',
            baseUrl: 'https://hermes.example.com',
          ),
        ]),
        if (hermes != null)
          hermesCapabilitiesProvider.overrideWith((ref) async => hermes),
        mediaUploadControllerProvider.overrideWithValue(_Uploads(uploaded)),
        fileAttachmentServiceProvider.overrideWithValue(
          FileAttachmentService(),
        ),
        lostPhotosProvider.overrideWithValue(() async {
          askedPlugin++;
          return lost;
        }),
      ],
    );
    addTearDown(container.dispose);
    container
        .read(openWebUiCertifiedDatabaseServerProvider.notifier)
        .set('red');
    container.read(openWebUiDatabaseAccessProvider.notifier).open();
    return container;
  }

  /// The camera is open in the chat when the app closes: its call never
  /// returns.
  Future<void> closedBehindCamera({
    Conversation? chat,
    Model model = _heron,
  }) async {
    final cameraOpen = Completer<void>();
    final before = run(active: chat, model: model);
    camera = () {
      cameraOpen.complete();
      return Completer<String?>().future;
    };
    await before.read(activeServerProvider.future);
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
    await closedBehindCamera(chat: harbour);
    lost = [await photo(30)];
    final after = run();

    await after.read(lostPhotoPickProvider);

    check(after.read(activeConversationProvider)?.id).equals('harbour');
    check(tray(after)).deepEquals(['shore.png']);
    check(uploaded).deepEquals(['shore.png']);
  });

  test('is refused over 20 MB, as a fresh pick is', () async {
    await closedBehindCamera(chat: harbour);
    lost = [await photo(20 * 1024 * 1024 + 1)];
    final after = run();

    await after.read(lostPhotoPickProvider);

    check(after.read(activeConversationProvider)).isNull();
    check(tray(after)).isEmpty();
  });

  test('is refused by a model that takes no pictures', () async {
    await closedBehindCamera(chat: harbour);
    lost = [await photo(30)];
    final after = run(model: _blind);

    await after.read(lostPhotoPickProvider);

    check(after.read(activeConversationProvider)).isNull();
    check(tray(after)).isEmpty();
  });

  test('is taken by a Hermes server only as its message box offers', () async {
    final hermes = hermesSyntheticModel(name: 'Hermes');
    for (final images in [true, false]) {
      await closedBehindCamera(model: hermes);
      lost = [await photo(30)];
      final after = run(
        model: hermes,
        hermes: HermesCapabilities(inputImages: images),
      );

      await after.read(lostPhotoPickProvider);

      check(tray(after)).deepEquals([if (images) 'shore.png']);
    }
  });

  /// Runs the recovery in [after] on a clock of its own for [time].
  void recoverFor(ProviderContainer after, Duration time) => fakeAsync((async) {
    unawaited(after.read(lostPhotoPickProvider));
    async.elapse(time);
  });

  test('changes nothing when the camera was cancelled', () async {
    await closedBehindCamera(chat: harbour);
    final after = run();

    recoverFor(after, const Duration(minutes: 3));

    check(askedPlugin).isGreaterThan(1);
    check(after.read(activeConversationProvider)).isNull();
    check(tray(after)).isEmpty();
    check(PreferencesStore.containsKey(PreferenceKeys.pendingPhotoPick))
        .isFalse();
  });

  test('is found by the next launch when Android closes the app again while '
      'the plugin copies', () async {
    await closedBehindCamera(chat: harbour);
    final copying = run();
    recoverFor(copying, const Duration(seconds: 90));
    copying.dispose();
    lost = [await photo(30)];
    final after = run();

    await after.read(lostPhotoPickProvider);

    check(after.read(activeConversationProvider)?.id).equals('harbour');
    check(tray(after)).deepEquals(['shore.png']);
  });

  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  void lifecycle(AppLifecycleState state) =>
      binding.handleAppLifecycleStateChanged(state);
  final uses = <String, void Function()>{
    'touches the screen': () =>
        binding.pointerRouter.route(const PointerDownEvent()),
    'presses a key': () => HardwareKeyboard.instance.handleKeyEvent(
      const KeyDownEvent(
        physicalKey: PhysicalKeyboardKey.keyA,
        logicalKey: LogicalKeyboardKey.keyA,
        timeStamp: Duration.zero,
      ),
    ),
    'acts through a screen reader': () =>
        binding.platformDispatcher.onSemanticsActionEvent!(
          const SemanticsActionEvent(
            type: SemanticsAction.tap,
            viewId: 0,
            nodeId: 0,
          ),
        ),
    'leaves the app': () => lifecycle(AppLifecycleState.inactive),
  };
  for (final MapEntry(key: name, value: use) in uses.entries) {
    test('opens no chat once the person $name', () async {
      lifecycle(AppLifecycleState.inactive);
      addTearDown(HardwareKeyboard.instance.clearState);
      await closedBehindCamera(chat: harbour);
      lost = [await photo(30)];
      final after = run();
      // Listed already: finding the model takes no wait that would notice.
      await after.read(modelsProvider.future);
      final back = after.read(lostPhotoPickProvider);
      // Coming to the front is the start, not the person.
      lifecycle(AppLifecycleState.resumed);

      use();
      await back;

      check(after.read(activeConversationProvider)).isNull();
      check(tray(after)).isEmpty();
    });
  }

  test('opens its chat over a start that only comes to the front', () async {
    lifecycle(AppLifecycleState.inactive);
    await closedBehindCamera(chat: harbour);
    lost = [await photo(30)];
    final after = run();
    final back = after.read(lostPhotoPickProvider);
    lifecycle(AppLifecycleState.resumed);
    await back;

    check(tray(after)).deepEquals(['shore.png']);
  });

  test('goes in though the person acts, when its own box is shown', () async {
    // A new chat, touched while the plugin copies.
    await closedBehindCamera();
    final started = run();
    final picked = await photo(30);
    fakeAsync((async) {
      unawaited(started.read(lostPhotoPickProvider));
      async.elapse(const Duration(seconds: 5));
      uses['touches the screen']!();
      async.elapse(const Duration(seconds: 5));
    });
    check(askedPlugin).isGreaterThan(15);
    started.dispose();
    lost = [picked];
    final touched = run();
    final back = touched.read(lostPhotoPickProvider);
    uses['touches the screen']!();
    await back;
    check(tray(touched)).deepEquals(['shore.png']);

    // A saved chat, touched once it is open.
    await closedBehindCamera(chat: harbour);
    final after = run();
    after.listen(isManualModelSelectionProvider, (_, _) {
      uses['touches the screen']!();
    });
    await after.read(lostPhotoPickProvider);
    check(tray(after)).deepEquals(['shore.png']);
  });

  test('goes into no other box the person moves to', () async {
    for (final move in <void Function(ProviderContainer)>[
      (after) => after.read(activeConversationProvider.notifier).set(null),
      (after) => after
          .read(selectedModelProvider.notifier)
          .set(const Model(id: 'finch', name: 'Finch')),
    ]) {
      await closedBehindCamera(chat: harbour);
      lost = [await photo(30)];
      final after = run();
      // The last thing set before the photo goes in.
      after.listen(isManualModelSelectionProvider, (_, _) {
        uses['touches the screen']!();
        scheduleMicrotask(() => move(after));
      });

      await after.read(lostPhotoPickProvider);

      check(tray(after)).isEmpty();
    }
  });

  test('is refused when the models are read again and it takes no pictures '
      'any more', () async {
    await closedBehindCamera(chat: harbour);
    lost = [await photo(30)];
    final load = Completer<Conversation>();
    final after = run(chatLoad: load.future);
    final back = after.read(lostPhotoPickProvider);
    while (!after.read(isLoadingConversationProvider)) {
      await pumpEventQueue();
    }
    (after.read(modelsProvider.notifier) as _Models).list(_blind);
    load.complete(harbour);
    await back;

    check(after.read(activeConversationProvider)?.id).equals('harbour');
    check(tray(after)).isEmpty();
  });

  test('is not looked for when the last picker had answered', () async {
    for (final answer in <Future<String?> Function()>[
      () async => null,
      () async => throw PlatformException(code: 'no_camera'),
    ]) {
      final before = run(active: harbour);
      camera = answer;
      try {
        await pickPhotosForChat(before.read, fromCamera: true);
      } catch (_) {}
      check(PreferencesStore.containsKey(PreferenceKeys.pendingPhotoPick))
          .isFalse();
      await run().read(lostPhotoPickProvider);
    }
    check(askedPlugin).equals(0);
  });

  test('of an earlier picker is thrown away before another opens', () async {
    await FileAttachmentService().takePhoto();

    check(pluginCalls).deepEquals(['retrieve', 'pickImage']);
  });

  /// A chat's camera answers, but its note cannot be removed. Then a camera
  /// with no way back is opened, as a channel's is, and Android closes the
  /// app behind it. Whether that camera opened.
  Future<bool> closedBehindChannelCamera({required bool diskRecovers}) async {
    var full = false;
    Object? onDisk;
    // As SharedPreferences: a write that fails still changes what it reads.
    PreferencesStore.debugOverride(
      InMemoryKeyValueStore(),
      writeInterceptor: (memory, key, value) async {
        await (value == null
            ? memory.remove(key)
            : memory.setString(key, value as String));
        if (!full) onDisk = value;
        return !full;
      },
    );
    final before = run(active: harbour);
    await before.read(activeServerProvider.future);
    camera = () async {
      full = true;
      return null;
    };
    await pickPhotosForChat(before.read, fromCamera: true);
    check(onDisk).isNotNull();
    full = !diskRecovers;

    final opened = Completer<bool>();
    camera = () {
      opened.complete(true);
      return Completer<String?>().future;
    };
    unawaited(
      FileAttachmentService().takePhoto().then<void>(
        (_) {},
        onError: (Object _) => opened.complete(false),
      ),
    );
    final result = await opened.future;
    before.dispose();
    // The next launch reads the disk.
    final memory = InMemoryKeyValueStore();
    if (onDisk case final String note) {
      await memory.setString(PreferenceKeys.pendingPhotoPick, note);
    }
    PreferencesStore.debugOverride(memory);
    return result;
  }

  test('of a channel never goes to the chat of an earlier note', () async {
    check(await closedBehindChannelCamera(diskRecovers: true)).isTrue();
    lost = [await photo(30)];
    final after = run();

    await after.read(lostPhotoPickProvider);

    check(askedPlugin).equals(0);
    check(after.read(activeConversationProvider)).isNull();
    check(uploaded).isEmpty();
  });

  test('is not taken while an earlier note cannot be replaced', () async {
    check(await closedBehindChannelCamera(diskRecovers: false)).isFalse();
    await PendingPhotoPick.note(null);
  });

  test('is Android\'s alone: iOS remembers nothing', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    await closedBehindCamera(chat: harbour);

    check(PreferencesStore.containsKey(PreferenceKeys.pendingPhotoPick))
        .isFalse();
  });
}
