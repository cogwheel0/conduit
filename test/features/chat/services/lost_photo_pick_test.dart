import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:clock/clock.dart';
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
    show isLoadingConversationProvider, startNewChat;
import 'package:conduit_core/features/hermes/models/hermes_capabilities.dart';
import 'package:conduit_core/features/hermes/models/hermes_connection_profile.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/librechat/providers/librechat_model_providers.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart'
    show
        hermesActiveConnectionIdProvider,
        hermesCapabilitiesProvider,
        hermesConnectionsProvider;
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/primary_account_providers.dart';
import 'package:conduit_core/features/librechat/models/librechat_account.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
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
import 'package:flutter_riverpod/misc.dart' show Override;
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

/// The accounts saved on this device, and whether one is signed in to.
final _saved = NotifierProvider<_Value<List<ServerConfig>>, List<ServerConfig>>(
  () => _Value(const [
    ServerConfig(id: 'red', name: 'Red', url: 'https://red.example.com'),
  ]),
);
final _signedIn =
    NotifierProvider<_Value<AuthNavigationState>, AuthNavigationState>(
      () => _Value(AuthNavigationState.authenticated),
    );

class _Value<T> extends Notifier<T> {
  _Value(this.first);
  final T first;
  @override
  T build() => first;
  void put(T value) => state = value;
}

class _NoLibreChat extends LibreChatRegistryController {
  @override
  Future<LibreChatRegistry> build() async =>
      const LibreChatRegistry(accounts: []);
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

/// A photo in memory: a real file would answer whenever the disk does, and
/// [settle] could end before it.
class _Photo extends Fake implements File {
  _Photo(this.bytes);
  final int bytes;
  @override
  String get path => '/photos/shore.png';
  @override
  Future<int> length() async => bytes;
  @override
  int lengthSync() => bytes;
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
    List<Override> extra = const [],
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
        currentUserProvider2.overrideWithValue(
          const User(
            id: 'wren',
            username: 'wren',
            email: 'wren@example.com',
            role: 'user',
          ),
        ),
        serverConfigsProvider.overrideWith((ref) async => ref.watch(_saved)),
        libreChatRegistryProvider.overrideWith(_NoLibreChat.new),
        primaryAuthNavigationStateProvider.overrideWith(
          (ref) => ref.watch(_signedIn),
        ),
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
        fileAttachmentServiceProvider.overrideWith(
          (ref) => ref.watch(selectedModelProvider)?.id == 'finch'
              ? null
              : FileAttachmentService(),
        ),
        lostPhotosProvider.overrideWithValue(() async {
          askedPlugin++;
          return lost;
        }),
        ...extra,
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

  Future<LocalAttachment> photo(int bytes) async =>
      LocalAttachment(file: _Photo(bytes), displayName: 'shore.png');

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

  /// The person opens [chat] themselves.
  void open(ProviderContainer container, Conversation? chat) =>
      container.read(activeConversationProvider.notifier).set(chat);

  /// Loads what a recovery would otherwise poll for in real time.
  Future<void> loaded(ProviderContainer container) async {
    await container.read(activeServerProvider.future);
    await container.read(modelsProvider.future);
    await container.read(serverConfigsProvider.future);
    await container.read(libreChatRegistryProvider.future);
  }

  /// Lets the recovery get as far as it does by itself.
  Future<void> settle() async {
    for (var i = 0; i < 20; i++) {
      await pumpEventQueue();
    }
  }

  test('waits while LibreChat\'s models cannot be read, and goes in once its '
      'chat shows its model again', () async {
    const kept = Model(id: 'librechat:Sample:kept', name: 'Kept');
    await closedBehindCamera(chat: harbour, model: kept);
    lost = [await photo(30)];
    final after = run(
      extra: [
        libreChatModelCatalogProvider.overrideWith(
          (ref) async => throw StateError('the server is away'),
        ),
      ],
    );
    await loaded(after);
    await after
        .read(libreChatModelCatalogProvider.future)
        .then((_) {}, onError: (Object _) {});

    final recovery = after.read(lostPhotoPickProvider);
    await settle();
    check(tray(after)).isEmpty();
    check(PreferencesStore.containsKey(PreferenceKeys.pendingPhotoPick))
        .isTrue();

    (after.read(modelsProvider.notifier) as _Models).list(kept);
    open(after, harbour);
    after.read(selectedModelProvider.notifier).set(kept);
    await recovery;
    check(tray(after)).deepEquals(['shore.png']);
  });

  test('is refused by a model that takes no pictures', () async {
    await closedBehindCamera(chat: harbour);
    lost = [await photo(30)];
    final after = run(model: _blind);
    await loaded(after);
    final back = after.read(lostPhotoPickProvider);
    await settle();
    check(after.read(activeConversationProvider)).isNull();

    open(after, harbour);
    await back;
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
      // Its model is found with no wait that would notice the person.
      await loaded(after);
      final back = after.read(lostPhotoPickProvider);
      // Coming to the front is the start, not the person.
      lifecycle(AppLifecycleState.resumed);

      use();
      await settle();
      check(after.read(activeConversationProvider)).isNull();
      check(tray(after)).isEmpty();

      // It goes in once they open its chat themselves.
      open(after, harbour);
      await back;
      check(tray(after)).deepEquals(['shore.png']);
    });
  }

  test('opens no chat once something outside has started a new one', () async {
    // A widget that starts the app touches nothing.
    await closedBehindCamera(chat: harbour);
    lost = [await photo(30)];
    final after = run();
    await loaded(after);
    final back = after.read(lostPhotoPickProvider);

    startNewChat(after);
    await settle();
    check(after.read(activeConversationProvider)).isNull();
    check(tray(after)).isEmpty();

    open(after, harbour);
    await back;
    check(tray(after)).deepEquals(['shore.png']);
  });

  for (final (name, chat, wait, goesIn) in [
    ('a new chat', null, const Duration(minutes: 9), true),
    ('a new chat', null, const Duration(minutes: 11), false),
    ('its saved chat', harbour, const Duration(hours: 23), true),
    ('its saved chat', harbour, const Duration(hours: 25), false),
  ]) {
    test('${goesIn ? 'goes in' : 'is dropped'} when $name is first shown '
        'after ${wait.inMinutes} minutes', () async {
      var now = DateTime.now();
      final after = await withClock(Clock(() => now), () async {
        await closedBehindCamera(chat: chat);
        lost = [await photo(30)];
        final after = run();
        await loaded(after);
        final selected = after.read(selectedModelProvider.notifier);
        // Another model is chosen as the app is back.
        selected.set(const Model(id: 'finch', name: 'Finch'));
        final back = after.read(lostPhotoPickProvider);
        uses['touches the screen']!();
        await settle();
        now = now.add(wait);
        open(after, chat);
        selected.set(_heron);
        await back;
        return after;
      });
      check(tray(after)).deepEquals([if (goesIn) 'shore.png']);
      check(PreferencesStore.containsKey(PreferenceKeys.pendingPhotoPick))
          .isFalse();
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

  test('waits while another box is shown, and goes in once', () async {
    const finch = Model(id: 'finch', name: 'Finch');
    void choose(ProviderContainer after, Model model) =>
        after.read(selectedModelProvider.notifier).set(model);
    for (final (away, home) in [
      (
        (ProviderContainer after) => open(after, null),
        (ProviderContainer after) => open(after, harbour),
      ),
      (
        (ProviderContainer after) => choose(after, finch),
        (ProviderContainer after) => choose(after, _heron),
      ),
    ]) {
      await closedBehindCamera(chat: harbour);
      lost = [await photo(30)];
      uploaded.clear();
      final after = run();
      await loaded(after);
      // Right after the last thing set before the photo would go in.
      final moved = Completer<void>();
      after.listen(isManualModelSelectionProvider, (_, _) {
        scheduleMicrotask(() {
          away(after);
          moved.complete();
        });
      });
      final back = after.read(lostPhotoPickProvider);
      await moved.future;
      await settle();
      check(tray(after)).isEmpty();

      home(after);
      await back;
      check(tray(after)).deepEquals(['shore.png']);
      away(after);
      home(after);
      await settle();
      check(uploaded).deepEquals(['shore.png']);
    }
  });

  final endings = <String, FutureOr<void> Function(ProviderContainer)>{
    'its account is signed out of': (after) async {
      final signedIn = after.read(_signedIn.notifier);
      signedIn.put(AuthNavigationState.needsLogin);
      await pumpEventQueue();
      signedIn.put(AuthNavigationState.authenticated);
    },
    'its account is removed': (after) async {
      final saved = after.read(_saved.notifier);
      final accounts = after.read(_saved);
      saved.put(const []);
      await pumpEventQueue();
      saved.put(accounts);
    },
    'a newer picker is opened': (after) {
      camera = () async => null;
      return FileAttachmentService().takePhoto();
    },
  };
  for (final MapEntry(key: name, value: end) in endings.entries) {
    test('is dropped for good when $name', () async {
      await closedBehindCamera(chat: harbour);
      lost = [await photo(30)];
      final after = run();
      await loaded(after);
      final back = after.read(lostPhotoPickProvider);
      uses['touches the screen']!();
      await settle();

      // Nothing is held on to for its box any longer.
      await end(after);
      await back;
      open(after, harbour);
      await settle();

      check(tray(after)).isEmpty();
      check(PreferencesStore.containsKey(PreferenceKeys.pendingPhotoPick))
          .isFalse();
    });
  }

  test('goes into its chat with the model shown there, though LibreChat\'s '
      'models cannot be read', () async {
    const kept = Model(id: 'librechat:Sample:kept', name: 'Kept');
    await closedBehindCamera(chat: harbour, model: kept);
    lost = [await photo(30)];
    final after = run(
      extra: [
        libreChatModelCatalogProvider.overrideWith(
          (ref) async => throw StateError('the server is away'),
        ),
      ],
    );
    await loaded(after);
    await after
        .read(libreChatModelCatalogProvider.future)
        .then((_) {}, onError: (Object _) {});
    final recovery = after.read(lostPhotoPickProvider);
    await settle();

    // The person opens it; the model it had is still the one shown.
    open(after, harbour);
    after.read(selectedModelProvider.notifier).set(kept);
    await recovery;
    check(tray(after)).deepEquals(['shore.png']);
  });

  test('is refused when the models are read again and it takes no pictures '
      'any more', () async {
    await closedBehindCamera(chat: harbour);
    lost = [await photo(30)];
    final load = Completer<Conversation>();
    final after = run(chatLoad: load.future);
    final loading = Completer<void>();
    after.listen(isLoadingConversationProvider, (_, now) {
      if (now) loading.complete();
    });
    final back = after.read(lostPhotoPickProvider);
    await loading.future;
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
