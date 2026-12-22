import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/api_auth_interceptor.dart';
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/attached_files_provider.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/services/chat_backend_readiness.dart';
import 'package:conduit_core/features/chat/services/chat_message_actions.dart';
import 'package:conduit_core/features/chat/services/historical_message_regeneration.dart';
import 'package:conduit_core/features/direct_connections/direct_connections.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/media_upload.dart';
import 'package:conduit_core/services/optimized_storage_service.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/testing/openwebui_storage_overrides.dart';
import 'package:riverpod/legacy.dart' show StateProvider;
import 'package:riverpod/misc.dart' show Override;
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

const _server = ServerConfig(
  id: 'account',
  name: 'Home',
  url: 'https://owui.example',
);
const _accountDefault = Model(id: 'account-default', name: 'Default');

final class _Storage implements OptimizedStorageService {
  @override
  Future<List<Model>> getLocalModels() async => const [_accountDefault];

  @override
  Future<Model?> getLocalDefaultModel() async => null;

  @override
  Future<void> saveLocalDefaultModel(Model? model) async {}

  @override
  Future<void> saveLocalModels(List<Model> models) async {}

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError(invocation.memberName.toString());
}

final class _Api extends ApiService {
  _Api(WorkerManager workers)
    : super(serverConfig: _server, workerManager: workers);

  @override
  Future<List<Model>> getModels({
    bool includeHidden = false,
    ApiAuthSnapshot? authSnapshot,
  }) async => const [_accountDefault];

  @override
  Future<String?> getDefaultModel() async => _accountDefault.id;
}

final class _OpenChat extends ActiveConversationNotifier {
  @override
  Conversation? build() => null;
}

final class _Settings extends AppSettingsNotifier {
  @override
  AppSettings build() => const AppSettings();

  void change(String id) => state = state.copyWith(defaultModel: id);
}

final class _Preferred extends PreferredBackendController {
  _Preferred(this.backend);
  final PreferredBackend backend;
  @override
  PreferredBackend build() => backend;
}

final class _Hermes extends HermesConfigController {
  @override
  HermesConfig build() => const HermesConfig();
}

final class _Gateway extends HermesConfigController {
  @override
  HermesConfig build() => const HermesConfig(
    enabled: true,
    baseUrl: 'https://hermes.example',
    mode: HermesBackendMode.desktopGateway,
    apiKey: 'synthetic',
  );
}

/// The Direct connections, answered when the test says.
final class _Discovery extends DirectModelDiscoveryController {
  final first = Completer<DirectModelDiscoveryState>();

  @override
  Future<DirectModelDiscoveryState> build() => first.future;

  @override
  Future<void> refresh() async {}

  void list(List<Model> models) {
    final next = DirectModelDiscoveryState(models: models);
    if (first.isCompleted) {
      state = AsyncData(next);
    } else {
      first.complete(next);
    }
  }
}

DirectConnectionProfile _profile(String id) => DirectConnectionProfile(
  id: id,
  name: id,
  adapterKey: kOllamaAdapterKey,
  baseUrl: 'http://$id.example',
);

Conversation _chat(String? model, {String id = 'saved'}) =>
    withChatStorageProvenance(
      Conversation(
        id: id,
        title: 'Saved',
        createdAt: DateTime.utc(2026),
        updatedAt: DateTime.utc(2026),
        model: model,
      ),
      ChatStorageKind.directLocal,
    );

typedef _App = ({
  ProviderContainer container,
  _Discovery discovery,
  DirectModelRegistry registry,
});

void main() {
  final localId = DirectModelId.encode('local', 'sample');

  /// Mints [profile]'s one model, as reading its connection does.
  Model mint(_App app, String profile) => app.registry.replaceProfileModels(
    _profile(profile),
    [DirectRemoteModel(id: 'sample')],
  ).single;

  Future<_App> start({
    required bool signedIn,
    PreferredBackend? primary,
    List<Override> overrides = const [],
  }) async {
    final workers = WorkerManager();
    final api = signedIn ? _Api(workers) : null;
    final discovery = _Discovery();
    final registry = DirectModelRegistry();
    final container = ProviderContainer(
      overrides: [
        reviewerModeProvider.overrideWithValue(false),
        preferredBackendProvider.overrideWith(
          () => _Preferred(
            primary ??
                (signedIn ? PreferredBackend.owui : PreferredBackend.direct),
          ),
        ),
        isAuthenticatedProvider2.overrideWithValue(signedIn),
        isAuthLoadingProvider2.overrideWithValue(false),
        authStatusProvider.overrideWithValue(
          signedIn ? AuthStatus.authenticated : AuthStatus.unauthenticated,
        ),
        authTokenProvider3.overrideWithValue(signedIn ? 'token' : null),
        activeServerProvider.overrideWith(
          (ref) async => signedIn ? _server : null,
        ),
        apiServiceProvider.overrideWithValue(api),
        socketServiceProvider.overrideWithValue(null),
        appSettingsProvider.overrideWith(_Settings.new),
        optimizedStorageServiceProvider.overrideWithValue(_Storage()),
        ...openWebUiStorageOpenOverrides(),
        activeConversationProvider.overrideWith(_OpenChat.new),
        hermesConfigProvider.overrideWith(
          primary == PreferredBackend.hermes ? _Gateway.new : _Hermes.new,
        ),
        directModelRegistryProvider.overrideWithValue(registry),
        directModelDiscoveryProvider.overrideWith(() => discovery),
        ...overrides,
      ],
    );
    addTearDown(() {
      container.dispose();
      api?.dispose();
      workers.dispose();
    });
    await container.read(activeServerProvider.future);
    if (signedIn) {
      container
          .read(openWebUiCertifiedDatabaseServerProvider.notifier)
          .set(_server.id);
    }
    container
      ..listen(chatMessagesProvider, (_, _) {})
      ..listen(modelsProvider, (_, _) {})
      ..listen(selectedModelProvider, (_, _) {})
      ..listen(defaultModelProvider, (_, _) {})
      ..listen(defaultModelSettingSelectionProvider, (_, _) {});
    return (container: container, discovery: discovery, registry: registry);
  }

  void open(_App app, Conversation chat) =>
      app.container.read(activeConversationProvider.notifier).set(chat);

  void pick(_App app, Model model) {
    app.container.read(isManualModelSelectionProvider.notifier).set(true);
    app.container.read(selectedModelProvider.notifier).set(model);
  }

  Model? selected(_App app) => app.container.read(selectedModelProvider);

  Future<void> refused(_App app) =>
      check(Future<void>.sync(() => prepareChatTurnBackend(app.container)))
          .throws<ChatBackendNotReadyException>(
            (it) => it
                .has((error) => error.reason, 'reason')
                .equals(ChatBackendNotReady.modelUnavailable),
          );

  for (final signedIn in [true, false]) {
    group(signedIn ? 'signed in:' : 'no account:', () {
      test('a chat opened after its Direct model went is not moved to another, '
          'and has it again once it is listed', () async {
        final app = await start(signedIn: signedIn);
        final cloud = mint(app, 'cloud');
        app.discovery.list([cloud]);
        await pumpEventQueue();
        check(selected(app)).isNotNull();

        open(app, _chat(localId));
        await pumpEventQueue();
        check(selected(app)).isNull();
        await refused(app);

        // Neither a list read again nor a changed default fills it in.
        await app.container.read(modelsProvider.notifier).refresh();
        app.discovery.list([mint(app, 'cloud')]);
        (app.container.read(appSettingsProvider.notifier) as _Settings).change(
          cloud.id,
        );
        await pumpEventQueue();
        check(selected(app)).isNull();
        await refused(app);

        final local = mint(app, 'local');
        app.discovery.list([local]);
        await pumpEventQueue();
        check(selected(app)).identicalTo(local);
        await prepareChatTurnBackend(app.container);
      });

      test('an open chat whose Direct model goes keeps showing it and sends '
          'nothing until it is back', () async {
        final app = await start(signedIn: signedIn);
        final cloud = mint(app, 'cloud');
        final local = mint(app, 'local');
        app.discovery.list([cloud, local]);
        await pumpEventQueue();
        open(app, _chat(localId));
        await pumpEventQueue();
        check(selected(app)).identicalTo(local);

        app.registry.removeProfile('local');
        app.discovery.list([cloud]);
        await pumpEventQueue();
        await app.container.read(modelsProvider.notifier).refresh();
        await pumpEventQueue();
        check(selected(app)?.id).equals(localId);
        await refused(app);

        final back = mint(app, 'local');
        app.discovery.list([cloud, back]);
        await pumpEventQueue();
        check(selected(app)).identicalTo(back);
        await prepareChatTurnBackend(app.container);
      });

      test(
        'a model picked by hand in a new chat is not swapped when it goes',
        () async {
          final app = await start(signedIn: signedIn);
          final cloud = mint(app, 'cloud');
          final local = mint(app, 'local');
          app.discovery.list([cloud, local]);
          await pumpEventQueue();
          pick(app, local);

          app.registry.removeProfile('local');
          app.discovery.list([cloud]);
          await pumpEventQueue();
          await app.container.read(modelsProvider.notifier).refresh();
          await pumpEventQueue();
          check(selected(app)?.id).equals(localId);
          await refused(app);

          startNewChat(app.container);
          await pumpEventQueue();
          check(selected(app)?.id)
              .equals(signedIn ? _accountDefault.id : cloud.id);
        },
      );

      // #1970
      test('a list that does not hold a just added model leaves the pick of '
          'it alone', () async {
        final app = await start(signedIn: signedIn);
        final cloud = mint(app, 'cloud');
        app.discovery.list([cloud]);
        await pumpEventQueue();
        final added = mint(app, 'local');
        final loading = app.container.read(modelsProvider.notifier).refresh();
        pick(app, added);
        await loading;
        app.discovery.list([mint(app, 'cloud')]);
        await pumpEventQueue();

        check(selected(app)).identicalTo(added);
        check(app.container.read(isManualModelSelectionProvider)).isTrue();
        await prepareChatTurnBackend(app.container);
      });

      test(
        'a model picked by hand in the chat sends in place of the lost one',
        () async {
          final app = await start(signedIn: signedIn);
          final cloud = mint(app, 'cloud');
          app.discovery.list([cloud]);
          await pumpEventQueue();
          open(app, _chat(localId));
          await pumpEventQueue();
          pick(app, cloud);
          await prepareChatTurnBackend(app.container);
          check(selected(app)).identicalTo(cloud);
        },
      );

      test('a chat opened next, whose own model is known to be none, gets the '
          'default again', () async {
        final app = await start(signedIn: signedIn);
        final cloud = mint(app, 'cloud');
        app.discovery.list([cloud]);
        await pumpEventQueue();
        open(app, _chat(localId));
        await pumpEventQueue();
        check(selected(app)).isNull();
        open(app, _chat(null, id: 'older'));
        await pumpEventQueue();
        check(selected(app)?.id)
            .equals(signedIn ? _accountDefault.id : cloud.id);
      });
    });
  }

  test(
    'a chat on its Direct model takes what its connection now says of it',
    () async {
      final app = await start(signedIn: false);
      app.discovery.list([mint(app, 'cloud'), mint(app, 'local')]);
      await pumpEventQueue();
      open(app, _chat(localId));
      await pumpEventQueue();
      // Read again, unchanged but that it now takes pictures: the same binding.
      final seeing = app.registry.replaceProfileModels(_profile('local'), [
        DirectRemoteModel(id: 'sample', isMultimodal: true),
      ]).single;
      app.discovery.list([mint(app, 'cloud'), seeing]);
      await pumpEventQueue();
      check(selected(app)).identicalTo(seeing);
    },
  );

  test('a chat whose Hermes gateway takes its model away goes to another of '
      'the gateway\'s', () async {
    final kept = hermesDesktopModel(modelId: 'a', name: 'A', provider: 'p');
    final taken = hermesDesktopModel(modelId: 'b', name: 'B', provider: 'p');
    final offered = StateProvider<List<Model>>((ref) => [kept, taken]);
    final app = await start(
      signedIn: false,
      primary: PreferredBackend.hermes,
      overrides: [
        hermesDesktopModelsProvider.overrideWith(
          (ref) async => ref.watch(offered),
        ),
      ],
    );
    app.discovery.list([mint(app, 'cloud')]);
    await pumpEventQueue();
    app.container.read(selectedModelProvider.notifier).set(taken);
    open(app, markNativeHermesConversation(_chat(taken.id, id: 'local:h')));
    await pumpEventQueue();
    check(selected(app)).identicalTo(taken);

    app.container.read(offered.notifier).state = [kept];
    await pumpEventQueue();
    check(selected(app)).isNotNull()
      ..has(isHermesModel, 'is Hermes').isTrue()
      ..has((model) => model.id, 'id').not((it) => it.equals(taken.id));
  });

  test('a file attached before the Direct connections are read stays on this '
      'device', () async {
    var askedServer = false;
    final uploads = Provider(
      (ref) => MediaUploadCoordinator(
        ref,
        convertImage: (_) async => null,
        encodeImage: (_) async => null,
        imageSize: (_) async => null,
        cacheImage: (_, _, _, _) {},
      ),
    );
    final app = await start(
      signedIn: true,
      overrides: [
        attachmentUploadQueueProvider.overrideWith((ref) {
          askedServer = true;
          return null;
        }),
      ],
    );
    await pumpEventQueue();
    check(selected(app)?.id).equals(_accountDefault.id);
    final folder = Directory.systemTemp.createTempSync('lost-direct-model');
    addTearDown(() => folder.deleteSync(recursive: true));
    final note = File('${folder.path}/note.txt')..writeAsStringSync('Hello');
    open(app, _chat(localId));
    app.container.read(attachedFilesProvider.notifier).addFiles([
      LocalAttachment(file: note, displayName: 'note.txt'),
    ]);
    final upload = app.container
        .read(uploads)
        .upload(filePath: note.path, fileName: 'note.txt')
        .then((_) => true, onError: (_) => false);
    await pumpEventQueue();
    check(askedServer).isFalse();
    app.discovery.list([mint(app, 'local')]);
    check(await upload).isTrue();
    check(askedServer).isFalse();
  });

  test('regenerating and editing in a chat whose Direct model is gone are '
      'refused before the transcript changes', () async {
    final app = await start(signedIn: false);
    app.discovery.list([mint(app, 'cloud')]);
    await pumpEventQueue();
    final at = DateTime.utc(2026);
    final messages = [
      ChatMessage(id: 'q', role: 'user', content: 'Hi', timestamp: at),
      ChatMessage(id: 'a', role: 'assistant', content: 'Yes', timestamp: at),
    ];
    open(
      app,
      withChatStorageProvenance(
        _chat(localId).copyWith(messages: messages),
        ChatStorageKind.directLocal,
      ),
    );
    await pumpEventQueue();
    for (final turn in [
      () => regenerateHistoricalMessageById(app.container, 'a'),
      () => resendEditedUserMessage(
        app.container,
        messageId: 'q',
        newText: 'Hello',
      ),
    ]) {
      await check(turn()).throws<ChatBackendNotReadyException>();
      check(app.container.read(chatMessagesProvider)).deepEquals(messages);
    }
  });

  test('a model whose connection is still being read is waited for, not taken '
      'for gone', () async {
    final app = await start(signedIn: true);
    open(app, _chat(localId));
    await pumpEventQueue();
    var ready = false;
    final preparing = Future<void>.sync(
      () => prepareChatTurnBackend(app.container),
    ).then((_) => ready = true);
    await pumpEventQueue();
    check(ready).isFalse();
    final local = mint(app, 'local');
    app.discovery.list([local]);
    await preparing;
    check(selected(app)).identicalTo(local);
  });
}
