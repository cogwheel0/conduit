import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/app_cache_dao.dart'
    show kChatConnectionKeyPrefix;
import 'package:conduit_core/features/chat/providers/chat_connection_notes.dart';
import 'package:conduit_core/auth/api_auth_interceptor.dart';
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/database/local_conversation_loader.dart';
import 'package:conduit_core/database/mappers/chat_blob_mapper.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/attached_files_provider.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/providers/temporary_chat_save.dart';
import 'package:conduit_core/features/chat/services/chat_backend_readiness.dart';
import 'package:conduit_core/features/chat/services/chat_message_actions.dart';
import 'package:conduit_core/features/chat/services/historical_message_regeneration.dart';
import 'package:conduit_core/features/chat/realtime_call/realtime_call_availability.dart';
import 'package:conduit_core/features/direct_connections/direct_connections.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart';
import 'package:conduit_core/features/librechat/models/librechat_model.dart';
import 'package:conduit_core/features/librechat/models/librechat_session.dart';
import 'package:conduit_core/features/librechat/providers/librechat_model_providers.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/features/librechat/services/librechat_session_handle.dart';
import 'package:conduit_core/features/librechat/services/librechat_session_store.dart';
import 'package:conduit_core/features/tools/providers/tools_providers.dart'
    show selectedTerminalIdProvider;
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/ports/database_opener.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/services/direct_replay_output.dart'
    show kSavedOnDirectConnectionMetadataKey;
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/media_upload.dart';
import 'package:conduit_core/services/optimized_storage_service.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/testing/openwebui_storage_overrides.dart';
import 'package:dio/dio.dart';
import 'package:drift/drift.dart' show QueryExecutor;
import 'package:drift/native.dart';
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
  }) async => [_accountDefault, ...more, if (includeHidden) ...hidden];

  /// What the server offers beside its default.
  static List<Model> more = const [];
  static List<Model> hidden = const [];

  @override
  Future<String?> getDefaultModel({List<Model>? listed}) async =>
      _accountDefault.id;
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
  void turnOff() => state = state.copyWith(enabled: false);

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

final class _MemoryDatabaseOpener implements DatabaseOpenerPort {
  @override
  QueryExecutor open(String serverId) => NativeDatabase.memory();

  @override
  Future<Directory> databaseDirectory() async => Directory.systemTemp;
}

/// A server that keeps the chats it is given.
final class _Chats implements HttpClientAdapter {
  final chats = <Map<String, dynamic>>[];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    Object body = const <String, dynamic>{};
    if (options.path == '/api/v1/chats/new') {
      final sent = jsonDecode(jsonEncode(options.data)) as Map<String, dynamic>;
      chats.add({
        'id': 'server-chat',
        'title': 'Birds',
        'chat': sent['chat'],
        'created_at': 1782000000,
        'updated_at': 1782000000,
      });
      body = chats.last;
    }
    return ResponseBody.fromString(
      jsonEncode(body),
      200,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

final class _Connections extends OpenWebUiDirectConnectionsController {
  _Connections(this.profiles);
  final List<DirectConnectionProfile> profiles;

  @override
  Future<OpenWebUiDirectConnectionsSnapshot?> build() async =>
      OpenWebUiDirectConnectionsSnapshot(
        serverId: _server.id,
        accountId: 'user',
        documentRevision: '1',
        ui: const {},
        records: [
          for (final (index, profile) in profiles.indexed)
            OpenWebUiDirectConnectionRecord(
              index: index,
              profile: profile,
              revision: '1',
              contentRevision: '1',
              rawConfig: const {},
              authType: 'bearer',
              compatibility: OpenWebUiDirectConnectionCompatibility.compatible,
            ),
        ],
      );
}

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
    bool gateway = false,
    AppDatabase? database,
    List<Override> overrides = const [],
  }) async {
    _Api.more = const [];
    _Api.hidden = const [];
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
        ...openWebUiStorageOpenOverrides(database: database),
        activeConversationProvider.overrideWith(_OpenChat.new),
        hermesConfigProvider.overrideWith(
          gateway || primary == PreferredBackend.hermes
              ? _Gateway.new
              : _Hermes.new,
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

  void pick(_App app, Model model, {bool selectFirst = false}) {
    final manual = app.container.read(isManualModelSelectionProvider.notifier);
    if (!selectFirst) manual.set(true);
    app.container.read(selectedModelProvider.notifier).set(model);
    if (selectFirst) manual.set(true);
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
          for (final selectFirst in [false, true]) {
            open(app, _chat(localId, id: 'chat-$selectFirst'));
            await pumpEventQueue();
            pick(app, cloud, selectFirst: selectFirst);
            await prepareChatTurnBackend(app.container);
            check(selected(app)).identicalTo(cloud);
          }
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

  test('a Direct model picked by hand is sent as its connection last '
      'described it', () async {
    final app = await start(signedIn: false);
    app.discovery.list([mint(app, 'cloud'), mint(app, 'local')]);
    await pumpEventQueue();
    pick(app, mint(app, 'local'));
    final seeing = app.registry.replaceProfileModels(_profile('local'), [
      DirectRemoteModel(id: 'sample', isMultimodal: true),
    ]).single;
    app.discovery.list([mint(app, 'cloud'), seeing]);
    await pumpEventQueue();
    await prepareChatTurnBackend(app.container);
    check(selected(app)).identicalTo(seeing);
  });

  // An account's chat may be on a server's model named like a Direct one, or
  // on a Direct one that answered there, or that it was saved with.
  final another = DirectModelId.encode('local', 'other');
  for (final (:direct, :savedOn, :fallback, :taken) in [
    (direct: false, savedOn: null, fallback: 'server', taken: true),
    (direct: false, savedOn: null, fallback: 'local', taken: false),
    (direct: true, savedOn: null, fallback: 'server', taken: false),
    (direct: true, savedOn: null, fallback: 'local', taken: true),
    (direct: false, savedOn: localId, fallback: 'server', taken: false),
    (direct: false, savedOn: another, fallback: 'server', taken: true),
  ]) {
    test('an account\'s chat on a gone ${direct ? 'Direct' : 'server'} model '
        'with a Direct id, saved on ${switch (savedOn) {
          null => 'none',
          final id => id == localId ? 'it' : 'another',
        }}, default on $fallback: '
        '${taken ? 'it takes its place' : 'nothing is sent'}', () async {
      final app = await start(signedIn: true);
      final other = app.registry.replaceProfileModels(_profile('local'), [
        DirectRemoteModel(id: 'other'),
      ]).single;
      app.discovery.list([other]);
      await pumpEventQueue();
      final standIn = fallback == 'server' ? _accountDefault : other;
      (app.container.read(appSettingsProvider.notifier) as _Settings).change(
        standIn.id,
      );
      await pumpEventQueue();
      open(
        app,
        withChatStorageProvenance(
          _chat(localId).copyWith(
            metadata: {kSavedOnDirectConnectionMetadataKey: ?savedOn},
            messages: [
              ChatMessage(
                id: 'a',
                role: 'assistant',
                content: 'Yes',
                timestamp: DateTime.utc(2026),
                model: localId,
                metadata: {if (direct) 'transport': kDirectTransport},
              ),
            ],
          ),
          ChatStorageKind.openWebUi,
        ),
      );
      await pumpEventQueue();
      if (!taken) return await refused(app);
      await prepareChatTurnBackend(app.container);
      check(selected(app)?.id).equals(standIn.id);
    });
  }

  // The model picked never answered: no answer in the chat says whose it is.
  for (final (what, source) in [
    ('a Direct model', DirectModelSource.device),
    ('a connection\'s model that the account keeps', DirectModelSource.openWebUi),
    ('another model of the server', null),
  ]) {
    test('a temporary chat saved with $what picked in it is on that one when it '
        'is opened again, also after it was gone', () async {
      final app = await start(
        signedIn: true,
        overrides: [
          temporaryChatEnforcedProvider.overrideWithValue(false),
          databaseOpenerProvider.overrideWithValue(_MemoryDatabaseOpener()),
        ],
      );
      _Api.more = const [Model(id: 'heron', name: 'Heron')];
      Model connection() => app.registry.replaceProfileModels(
        _profile('local'),
        [DirectRemoteModel(id: 'sample')],
        source: source!,
        openWebUiUrlIndex: source == DirectModelSource.openWebUi ? 0 : null,
      ).single;
      final picked = source == null ? _Api.more.single : connection();
      app.discovery.list([if (source != null) picked]);
      await app.container.read(modelsProvider.notifier).refresh();
      await pumpEventQueue();
      final server = _Chats();
      app.container.read(apiServiceProvider)!
        ..updateAuthToken('token')
        ..dio.httpClientAdapter = server;
      ChatMessage said(String id, String role) => ChatMessage(
        id: id,
        role: role,
        content: 'Any herons?',
        timestamp: DateTime.utc(2026),
        model: role == 'assistant' ? _accountDefault.id : null,
      );
      app.container.read(temporaryChatEnabledProvider.notifier).set(true);
      open(
        app,
        Conversation(
          id: 'local:6f1c4b1e-1d7a-4c49-9a8d-6a1f3e2b9c10',
          title: 'Birds',
          createdAt: DateTime.utc(2026),
          updatedAt: DateTime.utc(2026),
          model: _accountDefault.id,
          messages: [said('q', 'user'), said('a', 'assistant')],
        ),
      );
      await pumpEventQueue();
      pick(app, picked, selectFirst: true);
      check(await saveTemporaryChat(app.container))
          .equals(TemporaryChatSaveOutcome.saved);
      check(selected(app)?.id).equals(picked.id);
      await pumpEventQueue();
      final note = (await app.container.read(
        chatConnectionNotesProvider.future,
      ))['server-chat'];
      check(note?.profileId).equals(
        source == DirectModelSource.openWebUi ? 'local' : null,
      );

      // A device's connection is told apart; the account knows its own by the
      // provider's id.
      final sent = server.chats.single['chat'] as Map<String, dynamic>;
      check(sent['models'] as List).deepEquals([
        source == DirectModelSource.openWebUi ? 'sample' : picked.id,
      ]);
      check(sent.containsKey('conduit'))
          .equals(source == DirectModelSource.device);

      // As a pull stores it.
      final db = app.container.read(appDatabaseProvider)!;
      await db.chatsDao.upsertServerChat(
        rows: ChatBlobMapper.blobToRows(
          chatId: 'server-chat',
          title: 'Birds',
          createdAt: 1782000000,
          updatedAt: 1782000000,
          blob: sent,
        ),
      );
      startNewChat(app.container);
      await pumpEventQueue();
      check(selected(app)?.id).equals(_accountDefault.id);
      final stored = await loadLocalConversation(app.container, 'server-chat');
      open(
        app,
        withChatStorageProvenance(stored!, ChatStorageKind.openWebUi),
      );
      await pumpEventQueue();
      check(selected(app)?.id).equals(picked.id);
      await prepareChatTurnBackend(app.container);

      if (source != DirectModelSource.device) return;
      app.registry.removeProfile('local');
      app.discovery.list([mint(app, 'cloud')]);
      await pumpEventQueue();
      await refused(app);
    });
  }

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

  // Where the words would go decides: only the same service may stand in.
  for (final (:chat, :signedIn, :fallback, :taken) in [
    (chat: 'apple', signedIn: true, fallback: 'server', taken: false),
    (chat: 'apple', signedIn: false, fallback: 'cloud', taken: false),
    (chat: 'apple', signedIn: false, fallback: 'applePcc', taken: false),
    (chat: 'applePcc', signedIn: false, fallback: 'apple', taken: false),
    (chat: 'server', signedIn: true, fallback: 'server', taken: true),
    (chat: 'server', signedIn: true, fallback: 'cloud', taken: false),
    (chat: 'server', signedIn: true, fallback: 'apple', taken: false),
    (chat: 'server', signedIn: true, fallback: 'hermes', taken: false),
    (chat: 'hermes', signedIn: true, fallback: 'server', taken: false),
    (chat: 'hermes', signedIn: true, fallback: 'cloud', taken: false),
    (chat: 'hermes', signedIn: true, fallback: 'hermes', taken: true),
    (chat: 'hermes', signedIn: false, fallback: 'hermes', taken: true),
    (chat: 'libreChat', signedIn: false, fallback: 'libreChat', taken: true),
    (chat: 'libreChat', signedIn: false, fallback: 'cloud', taken: false),
  ]) {
    for (final whileOpen in [true, false]) {
      test(
        '$chat chat, its model gone ${whileOpen ? 'while open' : 'before'}, '
        '${signedIn ? 'signed in' : 'no account'}, default on $fallback: '
        '${taken ? 'the default takes its place' : 'nothing is sent'}',
        () async {
          final libre = libreChatCatalog(
            startupConfig: const {},
            endpoints: const {
              'Sample': {'order': 0},
            },
            models: const {
              'Sample': ['kept', 'dropped'],
            },
          );
          final gatewayModels = [
            for (final id in ['kept', 'dropped'])
              hermesDesktopModel(modelId: id, name: id, provider: 'p'),
          ];
          final listed = StateProvider<List<Model>>((ref) => const []);
          final app = await start(
            signedIn: signedIn,
            gateway: chat == 'hermes' || fallback == 'hermes',
            primary: signedIn
                ? null
                : switch (chat) {
                    'hermes' => PreferredBackend.hermes,
                    'libreChat' => PreferredBackend.libreChat,
                    _ => null,
                  },
            overrides: [
              hermesDesktopModelsProvider.overrideWith(
                (ref) async => ref.watch(listed).where(isHermesModel).toList(),
              ),
              libreChatModelCatalogProvider.overrideWith(
                (ref) async =>
                    ref.watch(listed).where(isLibreChatModel).toList(),
              ),
            ],
          );
          Model direct(DirectConnectionProfile profile) => app.registry
              .replaceProfileModels(profile, [DirectRemoteModel(id: 'sample')])
              .single;
          Model offered(String service, {required bool own}) =>
              switch (service) {
                'apple' => direct(DirectConnectionProfile.appleOnDevice()),
                'applePcc' => direct(
                  DirectConnectionProfile.applePrivateCloudCompute(),
                ),
                'cloud' => direct(_profile('cloud')),
                'hermes' => gatewayModels[own ? 1 : 0],
                'libreChat' => libre[own ? 1 : 0],
                _ =>
                  own ? const Model(id: 'dropped', name: 'x') : _accountDefault,
              };
          final fallbackModel = offered(fallback, own: false);
          final ownModel = offered(chat, own: true);

          Future<void> offer({required bool ownToo}) async {
            final models = [fallbackModel, if (ownToo) ownModel];
            if (!ownToo && isLocallyMintedDirectModel(ownModel)) {
              app.registry.removeProfile(
                DirectModelId.decode(ownModel.id)!.profileId,
              );
            }
            _Api.more = [if (ownToo && chat == 'server') ownModel];
            app.container.read(listed.notifier).state = models;
            app.discovery.list(
              models.where(isLocallyMintedDirectModel).toList(),
            );
            await pumpEventQueue();
            await app.container.read(modelsProvider.notifier).refresh();
            await pumpEventQueue();
          }

          await offer(ownToo: whileOpen);
          (app.container.read(appSettingsProvider.notifier) as _Settings)
              .change(fallbackModel.id);
          await pumpEventQueue();
          final opened = _chat(
            ownModel.id,
            id: chat == 'hermes' ? 'local:hermes_x' : 'saved',
          );
          open(app, switch (chat) {
            'hermes' => markNativeHermesConversation(opened),
            'server' => withChatStorageProvenance(
              opened,
              ChatStorageKind.openWebUi,
            ),
            'libreChat' => withChatStorageProvenance(
              opened,
              ChatStorageKind.libreChat,
            ),
            _ => opened,
          });
          await pumpEventQueue();
          if (whileOpen) {
            check(selected(app)?.id).equals(ownModel.id);
            await offer(ownToo: false);
          }

          if (taken) {
            if (chat == 'hermes' && !signedIn) {
              // The gateway's own default, where Hermes is all there is.
              check(selected(app)).isNotNull()
                ..has(isHermesModel, 'is Hermes').isTrue()
                ..has((m) => m.id, 'id').not((it) => it.equals(ownModel.id));
            } else {
              check(selected(app)?.id).equals(fallbackModel.id);
            }
            check(
              chatModelNow(
                app.container.read,
                app.container.read(activeConversationProvider),
              ),
            ).isA<UsesModel>();
            return;
          }
          // Its own name at most, never another's.
          check(selected(app)?.id)
              .anyOf([(it) => it.isNull(), (it) => it.equals(ownModel.id)]);
          await check(durableSend(app.container, 'Hello', null))
              .throws<ChatBackendNotReadyException>();
          check(app.container.read(chatMessagesProvider)).isEmpty();

          // The user's own choice goes anywhere.
          pick(app, fallbackModel);
          check(
            chatModelNow(
              app.container.read,
              app.container.read(activeConversationProvider),
            ),
          ).isA<UsesModel>();
        },
      );
    }
  }

  test('a model of the gateway picked in an account\'s chat, once gone, does '
      'not give way to the chat\'s own on the server', () async {
    final gatewayModel = hermesDesktopModel(
      modelId: 'a',
      name: 'A',
      provider: 'p',
    );
    final offered = StateProvider<List<Model>>((ref) => [gatewayModel]);
    final app = await start(
      signedIn: true,
      gateway: true,
      overrides: [
        hermesDesktopModelsProvider.overrideWith(
          (ref) async => ref.watch(offered),
        ),
      ],
    );
    app.discovery.list(const []);
    await pumpEventQueue();
    open(
      app,
      withChatStorageProvenance(
        _chat(_accountDefault.id),
        ChatStorageKind.openWebUi,
      ),
    );
    await pumpEventQueue();
    pick(app, gatewayModel);
    app.container.read(offered.notifier).state = const [];
    await pumpEventQueue();
    check(selected(app)?.id).not((it) => it.equals(_accountDefault.id));
    await check(durableSend(app.container, 'Hello', null))
        .throws<ChatBackendNotReadyException>();

    app.container.read(offered.notifier).state = [gatewayModel];
    await pumpEventQueue();
    check(selected(app)).identicalTo(gatewayModel);
  });

  test('a Hermes chat says Hermes is off, once it is turned off', () async {
    final app = await start(
      signedIn: true,
      gateway: true,
      overrides: [
        hermesDesktopModelsProvider.overrideWith((ref) async => const []),
      ],
    );
    app.discovery.list(const []);
    await pumpEventQueue();
    open(
      app,
      markNativeHermesConversation(
        Conversation(
          id: 'local:hermes_x',
          title: 'Saved',
          createdAt: DateTime.utc(2026),
          updatedAt: DateTime.utc(2026),
          model: kHermesDefaultModelId,
        ),
      ),
    );
    await pumpEventQueue();
    check(selected(app)?.id).equals(kHermesDefaultModelId);
    (app.container.read(hermesConfigProvider.notifier) as _Gateway).turnOff();
    await pumpEventQueue();
    check(selected(app)?.id).not((it) => it.equals(_accountDefault.id));
    await check(Future<void>.sync(() => prepareChatTurnBackend(app.container)))
        .throws<ChatBackendNotReadyException>(
          (it) => it
              .has((error) => error.reason, 'reason')
              .equals(ChatBackendNotReady.hermesTurnedOff),
        );
  });

  test(
    'a call in the open chat has no realtime voice but its own model\'s',
    () async {
      final app = await start(signedIn: false);
      final cloud = mint(app, 'cloud');
      app.discovery.list([cloud, mint(app, 'local')]);
      await pumpEventQueue();
      Future<RealtimeCallBlock?> block([Model? model]) async =>
          (await app.container.read(realtimeCallRouteResolverProvider)(
            model ?? cloud,
          )).block;
      open(app, _chat(cloud.id));
      await pumpEventQueue();
      // Its own: only the voice is not set up here.
      check(await block()).equals(RealtimeCallBlock.voiceProviderIncomplete);
      // A server's model of the same id is another service's.
      check(await block(Model(id: cloud.id, name: 'Look-alike')))
          .equals(RealtimeCallBlock.unsupportedBackend);
      open(app, _chat(localId, id: 'other'));
      await pumpEventQueue();
      check(await block()).equals(RealtimeCallBlock.unsupportedBackend);
    },
  );

  test('a LibreChat chat whose model is gone takes the configured default, '
      'not the first model listed', () async {
    final libre = libreChatCatalog(
      startupConfig: const {},
      endpoints: const {
        'Sample': {'order': 0},
      },
      models: const {
        'Sample': ['first', 'configured', 'gone'],
      },
    );
    Model named(String name) => libre.firstWhere((m) => m.id.contains(name));
    final app = await start(
      signedIn: false,
      primary: PreferredBackend.libreChat,
      overrides: [
        libreChatModelCatalogProvider.overrideWith(
          (ref) async => [named('first'), named('configured')],
        ),
      ],
    );
    app.discovery.list(const []);
    (app.container.read(appSettingsProvider.notifier) as _Settings).change(
      named('configured').id,
    );
    await pumpEventQueue();
    open(
      app,
      withChatStorageProvenance(
        _chat(named('gone').id),
        ChatStorageKind.libreChat,
      ),
    );
    await app.container.read(modelsProvider.notifier).refresh();
    await pumpEventQueue();
    final model = await chatTurnModel(
      app.container,
      app.container.read(activeConversationProvider),
    );
    check(model?.id).equals(named('configured').id);
  });

  test('a turn asked for in a chat the app then leaves takes another model of '
      'the same connection, never the new open chat\'s', () async {
    final app = await start(signedIn: false);
    final cloud = mint(app, 'cloud');
    final local = mint(app, 'local');
    app.discovery.list([cloud, local]);
    (app.container.read(appSettingsProvider.notifier) as _Settings).change(
      cloud.id,
    );
    await pumpEventQueue();
    final chat = _chat(DirectModelId.encode('cloud', 'retired'));
    open(app, chat);
    await pumpEventQueue();
    final model = chatModelOnceLeft(app.container, chat);
    open(app, _chat(localId, id: 'other'));
    await pumpEventQueue();
    check(selected(app)?.id).equals(localId);
    check((await model())?.id).equals(cloud.id);
    check(selected(app)?.id).equals(localId);
  });

  for (final loading in [false, true]) {
    test('a turn asked for in a chat whose coding agent was left does not go '
        'back to the agent once the app leaves the chat'
        '${loading ? ', though the default is being restored' : ''}', () async {
      const agent = 'agent:north:codex:gpt';
      final restored = Completer<Model?>();
      var reads = 0;
      final app = await start(
        signedIn: true,
        overrides: [
          defaultModelProvider.overrideWith(
            (ref) =>
                reads++ == 0 ? Future.value(_accountDefault) : restored.future,
          ),
        ],
      );
      app.discovery.list(const []);
      await pumpEventQueue();
      final chat = _chat(agent);
      open(app, chat);
      agentTerminalLeft(app.container.read);
      await pumpEventQueue();
      if (loading) {
        unawaited(restoreDefaultModel(app.container));
        check(app.container.read(defaultModelProvider).isLoading).isTrue();
      }
      final model = chatModelOnceLeft(app.container, chat);
      open(app, _chat(null, id: 'other'));
      // Its terminal selected again, for the other chat, brings nothing back.
      app.container.read(selectedTerminalIdProvider.notifier).set('north');
      await pumpEventQueue();
      final answer = Future.sync(model);
      restored.complete(_accountDefault);
      check((await answer)?.id).equals(_accountDefault.id);
    });
  }

  for (final (signedIn, shown) in [
    (true, false),
    (true, true),
    (false, false),
  ]) {
    test('a LibreChat chat whose model list could not be read is not told '
        'that its model is gone${signedIn ? '' : ', but to sign in'}'
        '${shown ? ', and sends to none the app still shows' : ''}', () async {
      final session = LibreChatSessionHandle(
        session: const LibreChatSession(
          accessToken: 'synthetic-access',
          user: LibreChatUser(id: 'lc-user'),
        ),
        store: InMemoryLibreChatSessionStore(),
        renew: (current) async => current,
      );
      addTearDown(session.dispose);
      final app = await start(
        signedIn: false,
        primary: PreferredBackend.libreChat,
        overrides: [
          libreChatSessionHandleProvider.overrideWithValue(
            signedIn ? session : null,
          ),
          libreChatModelCatalogProvider.overrideWith(
            (ref) async => throw StateError('the server is away'),
          ),
        ],
      );
      app.discovery.list(const []);
      await pumpEventQueue();
      open(
        app,
        withChatStorageProvenance(
          _chat('librechat:Sample:kept'),
          ChatStorageKind.libreChat,
        ),
      );
      await pumpEventQueue();
      if (shown) {
        app.container
            .read(selectedModelProvider.notifier)
            .show(const Model(id: 'librechat:Sample:kept', name: 'Kept'));
      }
      await check(
        Future<void>.sync(() => prepareChatTurnBackend(app.container)),
      ).throws<ChatBackendNotReadyException>(
        (it) => it
            .has((error) => error.reason, 'reason')
            .equals(
              signedIn
                  ? ChatBackendNotReady.modelsUnread
                  : ChatBackendNotReady.libreChatSignedOut,
            ),
      );
    });
  }

  test(
    'a server\'s model of the same id does not take a Direct chat\'s place',
    () async {
      final app = await start(signedIn: true);
      app.discovery.list([mint(app, 'local')]);
      await pumpEventQueue();
      open(app, _chat(localId));
      await pumpEventQueue();
      check(selected(app)?.id).equals(localId);

      app.registry.removeProfile('local');
      _Api.more = [Model(id: localId, name: 'Look-alike')];
      app.discovery.list(const []);
      await app.container.read(modelsProvider.notifier).refresh();
      await pumpEventQueue();
      check(app.container.read(modelsProvider).value!.map((m) => m.id))
          .contains(localId);
      await refused(app);
    },
  );

  test('a connection whose model is named like a gone Direct one does not '
      'take its chat', () async {
    final app = await start(signedIn: true);
    final other = app.registry
        .replaceProfileModels(
          _profile('other'),
          [DirectRemoteModel(id: localId)],
          source: DirectModelSource.openWebUi,
          openWebUiUrlIndex: 0,
        )
        .single;
    app.discovery.list([other]);
    await pumpEventQueue();
    open(app, _chat(localId));
    await pumpEventQueue();
    await refused(app);
  });

  test('a chat of a connection kept in the account stays on it, though '
      'another connection offers the same id', () async {
    final app = await start(signedIn: true);
    Model kept(String profile, int index) => app.registry
        .replaceProfileModels(
          _profile(profile),
          [DirectRemoteModel(id: 'shared')],
          source: DirectModelSource.openWebUi,
          openWebUiUrlIndex: index,
        )
        .single;
    final first = kept('first', 0);
    app.discovery.list([first]);
    await pumpEventQueue();
    open(
      app,
      withChatStorageProvenance(_chat('shared'), ChatStorageKind.openWebUi),
    );
    await pumpEventQueue();
    check(selected(app)).identicalTo(first);

    // Both offer it, whichever is listed last, in a list read again.
    for (final firstLast in [false, true]) {
      final both = [kept('first', 0), kept('second', 1)];
      app.discovery.list(firstLast ? both.reversed.toList() : both);
      await app.container.read(modelsProvider.notifier).refresh();
      await pumpEventQueue();
      await prepareChatTurnBackend(app.container);
      check(selected(app)).identicalTo(both.first);
    }

    app.registry.removeProfile('first');
    app.discovery.list([kept('second', 1)]);
    await pumpEventQueue();
    check(selected(app)?.id).equals(first.id);
    await refused(app);
  });

  test(
    'a hidden server model named like a Direct one is still the chat\'s',
    () async {
      final app = await start(signedIn: true);
      app.discovery.list(const []);
      _Api.hidden = [
        Model(id: localId, name: 'Hidden', metadata: const {'hidden': true}),
      ];
      await pumpEventQueue();
      open(
        app,
        withChatStorageProvenance(_chat(localId), ChatStorageKind.openWebUi),
      );
      await prepareChatTurnBackend(app.container);
      check(selected(app)).identicalTo(_Api.hidden.single);
    },
  );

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

  group('with the note of its connection,', () {
    /// [profile]'s models, kept in Open WebUI.
    List<Model> kept(
      _App app,
      String profile, {
      List<String> ids = const ['shared'],
    }) => app.registry.replaceProfileModels(
      _profile(profile),
      [for (final id in ids) DirectRemoteModel(id: id)],
      source: DirectModelSource.openWebUi,
      openWebUiUrlIndex: 0,
    );

    Conversation account(String model) =>
        withChatStorageProvenance(_chat(model), ChatStorageKind.openWebUi);

    String address(String profile) =>
        ChatConnectionNote.hashAddress(_profile(profile).baseUrl);

    /// An account whose database already holds [note] for the chat, as after a
    /// restart.
    Future<_App> noted(
      ChatConnectionNote note, {
      List<String> connections = const [],
    }) async {
      final database = AppDatabase(NativeDatabase.memory());
      addTearDown(database.close);
      await database.appCacheDao.setValue(
        '${kChatConnectionKeyPrefix}saved',
        note.encode(),
      );
      final app = await start(
        signedIn: true,
        database: database,
        overrides: [
          openWebUiDirectConnectionsProvider.overrideWith(
            () => _Connections([for (final id in connections) _profile(id)]),
          ),
        ],
      );
      await app.container.read(openWebUiDirectConnectionsProvider.future);
      return app;
    }

    ChatConnectionNote on(String profile, {String model = 'shared'}) =>
        ChatConnectionNote(
          modelId: model,
          profileId: profile,
          address: address(profile),
        );

    test('of two connections that offer the model, the one that answered is '
        'taken, whichever is listed last', () async {
      for (final reversed in [false, true]) {
        final app = await noted(on('first'), connections: ['first', 'second']);
        final both = [...kept(app, 'first'), ...kept(app, 'second')];
        app.discovery.list(reversed ? both.reversed.toList() : both);
        await pumpEventQueue();
        open(app, account('shared'));
        await prepareChatTurnBackend(app.container);
        check(selected(app)).identicalTo(both.first);
      }
    });

    test('a chat whose connection is gone is not answered by the default, by '
        'the server\'s model of that id, or by another connection', () async {
      for (final (:others, :servers) in [
        (others: <String>[], servers: const <Model>[]),
        (others: <String>[], servers: const [Model(id: 'shared', name: 'S')]),
        (others: ['second'], servers: const <Model>[]),
      ]) {
        final app = await noted(on('first'), connections: others);
        _Api.more = servers;
        app.discovery.list([for (final other in others) ...kept(app, other)]);
        await app.container.read(modelsProvider.notifier).refresh();
        await pumpEventQueue();
        open(app, account('shared'));
        await pumpEventQueue();
        await refused(app);
      }
    });

    test('a stand-in of the same connection goes on answering', () async {
      final app = await noted(on('first'), connections: ['first']);
      final other = kept(app, 'first', ids: ['other']).single;
      app.discovery.list([other]);
      await pumpEventQueue();
      (app.container.read(appSettingsProvider.notifier) as _Settings).change(
        other.id,
      );
      await pumpEventQueue();
      open(app, account('shared'));
      for (var send = 0; send < 2; send++) {
        await prepareChatTurnBackend(app.container);
        check(selected(app)).identicalTo(other);
        await pumpEventQueue();
      }
    });

    test('the model shown before, of another connection with the same id, is '
        'not taken for the chat\'s', () async {
      final app = await noted(on('first'), connections: ['first', 'second']);
      final [first, second] = [...kept(app, 'first'), ...kept(app, 'second')];
      app.discovery.list([first, second]);
      await pumpEventQueue();
      pick(app, second);
      open(app, account('shared'));
      await prepareChatTurnBackend(app.container);
      check(selected(app)).identicalTo(first);
    });

    test(
      'a connection whose key was edited is found by its address, unless two '
      'have it',
      () async {
        for (final twice in [false, true]) {
          final note = ChatConnectionNote(
            modelId: 'shared',
            profileId: 'before',
            address: address('after'),
          );
          final app = await noted(
            note,
            connections: ['after', if (twice) 'after'],
          );
          final now = kept(app, 'after');
          app.discovery.list(now);
          await pumpEventQueue();
          open(app, account('shared'));
          await pumpEventQueue();
          if (twice) {
            await refused(app);
          } else {
            await prepareChatTurnBackend(app.container);
            check(selected(app)).identicalTo(now.single);
          }
        }
      },
    );

    test('a note counts only while the chat is saved with its model, and ends '
        'when the account\'s own is picked', () async {
      final app = await noted(on('first'));
      _Api.more = const [Model(id: 'shared', name: 'Server\'s')];
      app.discovery.list(const []);
      await app.container.read(modelsProvider.notifier).refresh();
      await pumpEventQueue();
      // Went on with another model on another device.
      open(app, account(_accountDefault.id));
      await prepareChatTurnBackend(app.container);
      check(selected(app)?.id).equals(_accountDefault.id);

      app.container.read(activeConversationProvider.notifier).set(null);
      open(app, account('shared'));
      await pumpEventQueue();
      await refused(app);
      await app.container
          .read(chatConnectionNotesProvider.notifier)
          .put('saved', null);
      await prepareChatTurnBackend(app.container);
      check(selected(app)?.id).equals('shared');
      check(selected(app))
          .isNotNull()
          .has(isLocallyMintedDirectModel, 'Direct')
          .isFalse();
    });

    test('notes put while they are still being read are all kept, and one goes '
        'with its chat', () async {
      final app = await noted(on('first'));
      final notes = app.container.read(chatConnectionNotesProvider.notifier);
      app.container.invalidate(chatConnectionNotesProvider);
      await Future.wait([
        notes.put('one', on('first')),
        notes.put('two', on('second')),
      ]);
      check(app.container.read(chatConnectionNotesProvider).value!.keys)
          .unorderedEquals(['saved', 'one', 'two']);

      final database = app.container.read(appDatabaseProvider)!;
      await database.chatsDao.hardDelete('one');
      check([
        for (final row in await database.appCacheDao.entriesWithPrefix(
          kChatConnectionKeyPrefix,
        ))
          row.key.substring(kChatConnectionKeyPrefix.length),
      ]).unorderedEquals(['saved', 'two']);
    });

    test('a note that cannot be read is none', () {
      for (final value in ['', '{', '[]', '{"model":1}', 'null']) {
        check(ChatConnectionNote.decode(value)).isNull();
      }
    });
  });
}
