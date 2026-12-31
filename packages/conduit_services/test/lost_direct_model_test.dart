@TestOn('vm')
library;

import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart' show AppDatabase;
import 'package:conduit_core/database/chat_database_repository.dart'
    show ChatStorageKind;
import 'package:conduit_core/database/daos/app_cache_dao.dart'
    show kChatConnectionKeyPrefix;
import 'package:conduit_core/database/database_provider.dart'
    show appDatabaseProvider;
import 'package:conduit_core/features/chat/providers/chat_connection_notes.dart'
    show ChatConnectionNote, chatConnectionNotesProvider, encodeChatNotes;
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show
        answererToNote,
        chatMessagesProvider,
        openWebUiChatSettingsAccessProvider;
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart'
    show isAuthenticatedProvider2;
import 'package:conduit_core/features/direct_connections/direct_connections.dart';
import 'package:conduit_core/features/hermes/models/hermes_bot.dart'
    show kHermesBotTitleMetadataKey;
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_connection_profile.dart'
    show HermesConnectionProfile;

import 'package:conduit_core/features/hermes/models/hermes_model.dart'
    show hermesSyntheticModel, kHermesModelIdPrefix;
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_local_document_trust_store.dart'
    show kHermesConnectionIdentityMetadataKey;
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart'
    show kHermesSessionConversationIdPrefix, markNativeHermesConversation;
import 'package:conduit_core/features/librechat/models/librechat_model.dart'
    show libreChatCatalog;
import 'package:conduit_core/features/librechat/models/librechat_session.dart';
import 'package:conduit_core/features/librechat/providers/librechat_model_providers.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/features/librechat/services/librechat_session_handle.dart';
import 'package:conduit_core/features/librechat/services/librechat_session_store.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart'
    show primaryAccountKindProvider;
import 'package:conduit_core/providers/primary_account_providers.dart'
    show PrimaryAccountKind;
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart' as core;
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/auth/api_auth_interceptor.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/models/openwebui_chat_settings.dart'
    show OpenWebUiChatSettingsAccess;
import 'package:conduit_core/services/settings_service.dart'
    show AppSettings, appSettingsProvider;
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/features/terminal/models/terminal_models.dart';
import 'package:conduit_core/features/terminal/providers/terminal_providers.dart';
import 'package:conduit_core/features/tools/providers/tools_providers.dart'
    show selectedTerminalIdProvider;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:drift/native.dart' show NativeDatabase;
import 'package:fake_async/fake_async.dart';
import 'package:riverpod/misc.dart' show Override;
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import 'support/core.dart';

final class _Listed extends Models {
  _Listed(this.models);
  List<core.Model> models;

  @override
  Future<List<core.Model>> build() async => models;

  void show(List<core.Model> next) => state = AsyncData(next);
}

/// An account's list that takes three seconds to fail, and again without end.
final class _NeverRead extends Models {
  @override
  Future<List<core.Model>> build() async {
    await Future<void>.delayed(const Duration(seconds: 3));
    return const [];
  }

  @override
  bool get openWebUiHasAnswered => false;

  @override
  Future<void> readAgain({bool asked = false}) => Completer<void>().future;
}

final class _Discovery extends DirectModelDiscoveryController {
  _Discovery([this.models = const []]);
  final List<core.Model> models;

  @override
  Future<DirectModelDiscoveryState> build() async =>
      DirectModelDiscoveryState(models: models);
}

const _agent = core.Model(id: 'agent:north:codex:gpt', name: 'Codex');

final _north = TerminalServerInfo(
  kind: TerminalServerKind.system,
  selectionId: 'north',
  systemServerId: 'north',
  name: 'North bench',
  baseUrl: Uri.parse('http://127.0.0.1:9/north'),
);

final class _AgentApi extends ApiService {
  _AgentApi({this.refuses = false})
    : super(
        serverConfig: const ServerConfig(
          id: 'server',
          name: 'Home server',
          url: 'https://home.invalid',
        ),
        workerManager: WorkerManager(),
      );

  /// Whether its models can't be read.
  final bool refuses;

  @override
  Future<List<core.Model>> getTerminalAgentModels({
    required String terminalId,
    String? chatId,
    String? cwd,
    String? terminalName,
    bool forAutomation = false,
    String? automationId,
    ApiAuthSnapshot? authSnapshot,
  }) async => [_agent];

  @override
  Future<List<core.Model>> getModels({
    bool includeHidden = false,
    ApiAuthSnapshot? authSnapshot,
  }) async => refuses ? throw StateError('refused') : const [];
}

LibreChatSessionHandle _signedIn() {
  final handle = LibreChatSessionHandle(
    session: const LibreChatSession(
      accessToken: 'synthetic-access',
      user: LibreChatUser(id: 'lc-user'),
    ),
    store: InMemoryLibreChatSessionStore(),
    renew: (current) async => current,
  );
  addTearDown(handle.dispose);
  return handle;
}

final class _HermesOff extends HermesConfigController {
  @override
  HermesConfig build() => const HermesConfig(
    baseUrl: 'https://hermes.example',
    apiKey: 'synthetic',
  );
}

/// Set up, at an address where nothing answers.
final class _HermesOn extends HermesConfigController {
  @override
  HermesConfig build() => const HermesConfig(
    enabled: true,
    baseUrl: 'http://127.0.0.1:9',
    apiKey: 'synthetic',
  );
}

/// On Harbour, with Skerry saved beside it.
final class _TwoAgents extends HermesConfigController {
  @override
  HermesConfig build() => const HermesConfig(
    enabled: true,
    baseUrl: 'https://harbour.example',
    apiKey: 'synthetic',
    connectionId: 'harbour',
    name: 'Harbour',
  );

  Map<String, String> _names = {'harbour': 'Harbour', 'skerry': 'Skerry'};

  @override
  List<HermesConnectionProfile> get connections => [
    for (final MapEntry(key: id, value: name) in _names.entries)
      HermesConnectionProfile(
        id: id,
        name: name,
        baseUrl: 'https://$id.example',
        documentTrustPrincipalId: id,
      ),
  ];

  void save(Map<String, String> names) {
    _names = names;
    ref.read(hermesConnectionsRevisionProvider.notifier).bump();
  }

  void use(String id) => state = state.copyWith(connectionId: id);
}

final class _OpenChat extends ActiveConversationNotifier {
  @override
  Conversation? build() => null;
}

Conversation _harbour(String id) => withChatStorageProvenance(
  Conversation(
    id: id,
    title: 'Harbour',
    createdAt: DateTime.utc(2026),
    updatedAt: DateTime.utc(2026),
    model: 'shared',
  ),
  ChatStorageKind.openWebUi,
);

void main() {
  test('a default that cannot resolve leaves nothing chosen', () async {
    final container = ProviderContainer(
      overrides: [
        ...signedOut,
        modelsProvider.overrideWith(
          () => _Listed(const [
            core.Model(id: 'first-model', name: 'First model'),
            core.Model(id: 'preferred-model', name: 'Preferred'),
          ]),
        ),
        defaultModelProvider.overrideWith(
          (ref) async => throw StateError('settings unavailable'),
        ),
      ],
      retry: (_, _) => null,
    );
    addTearDown(container.dispose);

    final list = await ModelsService(container).list();

    check(list.models).length.equals(2);
    // The list names what a turn there runs on; nothing is selected by it.
    check(list.selectedId).equals(list.models.first.id);
    check(container.read(selectedModelProvider)).isNull();
  });

  test("while an account's own models can't be read, New Chat shows none and "
      'a turn that names none runs on none, and says why', () async {
    final container = ProviderContainer(
      retry: (_, _) => null,
      overrides: [
        reviewerModeProvider.overrideWithValue(false),
        apiServiceProvider.overrideWithValue(_AgentApi(refuses: true)),
        isAuthenticatedProvider2.overrideWithValue(true),
        appSettingsProvider.overrideWithValue(const AppSettings()),
        modelsProvider.overrideWith(() => _Listed([hermesSyntheticModel()])),
        defaultModelProvider.overrideWith((ref) async => null),
      ],
    );
    addTearDown(container.dispose);
    final list = await ModelsService(container).list();
    check(list.models).length.equals(1);
    check(list.selectedId).isNull();

    final turns = TurnsService(container, EventBus());
    addTearDown(turns.dispose);
    await check(turns.send(const SendTurn(text: 'Tides?'))).throws<RpcError>(
      (it) => it.has((e) => e.args['reason'], 'reason').equals('modelsUnread'),
    );
  });

  for (final what in ['call', 'message']) {
    test('a $what that finds no model waits five seconds in all, the first '
        'wait and that for the list asked for once more', () {
      fakeAsync((async) {
        final container = ProviderContainer(
          retry: (_, _) => null,
          overrides: [
            reviewerModeProvider.overrideWithValue(false),
            apiServiceProvider.overrideWithValue(_AgentApi()),
            isAuthenticatedProvider2.overrideWithValue(true),
            appSettingsProvider.overrideWithValue(const AppSettings()),
            modelsProvider.overrideWith(_NeverRead.new),
            defaultModelProvider.overrideWith((ref) async => null),
          ],
        );
        final turns = TurnsService(container, EventBus());
        Object? refused;
        unawaited(
          (what == 'call'
                  ? ModelsService(container).modelFor(null)
                  : turns.send(const SendTurn(text: 'Tides?')))
              .then<void>((_) {}, onError: (Object error) => refused = error),
        );
        async.elapse(const Duration(milliseconds: 4900));
        check(refused).isNull();
        async.elapse(const Duration(milliseconds: 200));
        check(refused)
            .isA<RpcError>()
            .has((e) => e.args['reason'], 'reason')
            .equals('modelsUnread');
        turns.dispose();
        container.dispose();
        async.flushTimers();
      });
    });
  }

  test("a window's chat whose Direct model is gone names that model for its "
      'turn, never another, until it is back or another is picked', () async {
    final registry = DirectModelRegistry();
    core.Model mint(String profile) => registry.replaceProfileModels(
      DirectConnectionProfile(
        id: profile,
        name: profile,
        adapterKey: kOllamaAdapterKey,
        baseUrl: 'http://$profile.example',
      ),
      [DirectRemoteModel(id: 'sample')],
    ).single;
    final cloud = mint('cloud');
    final localId = DirectModelId.encode('local', 'sample');
    final listed = _Listed([cloud]);
    final container = ProviderContainer(
      overrides: [
        reviewerModeProvider.overrideWithValue(false),
        apiServiceProvider.overrideWithValue(null),
        openWebUiAccountAvailableProvider.overrideWithValue(false),
        modelsProvider.overrideWith(() => listed),
        directModelRegistryProvider.overrideWithValue(registry),
        directModelDiscoveryProvider.overrideWith(() => _Discovery()),
        defaultModelProvider.overrideWith((ref) async => cloud),
        loadConversationProvider.overrideWith(
          (ref, id) async => Conversation(
            id: id,
            title: 'Harbour',
            createdAt: DateTime.utc(2026),
            updatedAt: DateTime.utc(2026),
            model: localId,
          ),
        ),
      ],
      retry: (_, _) => null,
    );
    addTearDown(container.dispose);
    container.listen(modelsProvider, (_, _) {});
    final models = ModelsService(container);
    addTearDown(models.dispose);
    const chat = ModelListQuery(chatId: 'chat');

    check((await models.list(chat)).selectedId).isNull();
    await check(models.modelFor('chat')).throws<RpcError>(
      (it) => it
        ..has((e) => e.code, 'code').equals(ConduitErrorCodes.notFound)
        ..has((e) => e.args['model'], 'model').equals(localId),
    );

    // Nor is the reason lost with nothing else to pick.
    listed.show([]);
    await check(models.modelFor('chat')).throws<RpcError>(
      (it) => it
        ..has((e) => e.code, 'code').equals(ConduitErrorCodes.notFound)
        ..has((e) => e.args, 'args').deepEquals({'model': localId}),
    );

    listed.show([cloud, mint('local')]);
    check((await models.list(chat)).selectedId).equals(localId);
    check(await models.modelFor('chat')).equals(localId);

    registry.removeProfile('local');
    listed.show([cloud]);
    await models.select(cloud.id, chatId: 'chat');
    check(await models.modelFor('chat')).equals(cloud.id);
  });

  for (final (name, fallback, refused) in [
    ('the server\'s', const core.Model(id: 'harbor', name: 'Harbor'), false),
    ('a Direct connection\'s', null, true),
  ]) {
    test('a window\'s Open WebUI chat whose model is gone, with $name model as '
        'the default, ${refused ? 'refuses its turn' : 'takes it'}', () async {
      final registry = DirectModelRegistry();
      final direct = registry.replaceProfileModels(
        DirectConnectionProfile(
          id: 'cloud',
          name: 'cloud',
          adapterKey: kOllamaAdapterKey,
          baseUrl: 'http://cloud.example',
        ),
        [DirectRemoteModel(id: 'sample')],
      ).single;
      final standIn = fallback ?? direct;
      final container = ProviderContainer(
        overrides: [
          reviewerModeProvider.overrideWithValue(false),
          apiServiceProvider.overrideWithValue(_AgentApi()),
          isAuthenticatedProvider2.overrideWithValue(true),
          openWebUiAccountAvailableProvider.overrideWithValue(false),
          modelsProvider.overrideWith(() => _Listed([standIn])),
          directModelRegistryProvider.overrideWithValue(registry),
          directModelDiscoveryProvider.overrideWith(() => _Discovery()),
          defaultModelProvider.overrideWith((ref) async => standIn),
          loadConversationProvider.overrideWith(
            (ref, id) async => Conversation(
              id: id,
              title: 'Harbour',
              createdAt: DateTime.utc(2026),
              updatedAt: DateTime.utc(2026),
              model: 'retired',
            ),
          ),
        ],
        retry: (_, _) => null,
      );
      addTearDown(container.dispose);
      container.listen(modelsProvider, (_, _) {});
      final models = ModelsService(container);
      addTearDown(models.dispose);
      const chat = ModelListQuery(chatId: 'chat');
      if (refused) {
        check((await models.list(chat)).selectedId).isNull();
        await check(models.modelFor('chat')).throws<RpcError>(
          (it) =>
              it.has((e) => e.code, 'code').equals(ConduitErrorCodes.notFound),
        );
      } else {
        check((await models.list(chat)).selectedId).equals(standIn.id);
        check(await models.modelFor('chat')).equals(standIn.id);
      }
      // A new chat has no service to keep to.
      check(await models.modelFor(null)).equals(standIn.id);
    });
  }

  test('a window\'s chat is asked of nobody while its notes cannot be read, '
      'and of whom they name once they are', () async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    await db.appCacheDao.setValue(
      '${kChatConnectionKeyPrefix}chat',
      encodeChatNotes({'shared': const ChatConnectionNote.account('shared')}),
      updatedAt: DateTime.now().millisecondsSinceEpoch,
    );
    await db.customStatement('ALTER TABLE app_cache RENAME TO away');
    final registry = DirectModelRegistry();
    final kept = registry
        .replaceProfileModels(
          DirectConnectionProfile(
            id: 'second',
            name: 'second',
            adapterKey: kOpenAiCompatibleAdapterKey,
            baseUrl: 'https://second.example/v1',
          ),
          [DirectRemoteModel(id: 'shared')],
          source: DirectModelSource.openWebUi,
          openWebUiUrlIndex: 0,
        )
        .single;
    const own = core.Model(id: 'shared', name: 'Shared');
    final container = ProviderContainer(
      overrides: [
        reviewerModeProvider.overrideWithValue(false),
        apiServiceProvider.overrideWithValue(_AgentApi()),
        isAuthenticatedProvider2.overrideWithValue(true),
        appDatabaseProvider.overrideWithValue(db),
        openWebUiAccountAvailableProvider.overrideWithValue(true),
        modelsProvider.overrideWith(() => _Listed([own, kept])),
        directModelRegistryProvider.overrideWithValue(registry),
        directModelDiscoveryProvider.overrideWith(() => _Discovery([kept])),
        defaultModelProvider.overrideWith((ref) async => null),
        loadConversationProvider.overrideWith(
          (ref, id) async => withChatStorageProvenance(
            Conversation(
              id: id,
              title: 'Harbour',
              createdAt: DateTime.utc(2026),
              updatedAt: DateTime.utc(2026),
              model: 'shared',
            ),
            ChatStorageKind.openWebUi,
          ),
        ),
      ],
      retry: (_, _) => null,
    );
    addTearDown(container.dispose);
    container.listen(modelsProvider, (_, _) {});
    final models = ModelsService(container);
    addTearDown(models.dispose);

    const chat = ModelListQuery(chatId: 'chat');
    check((await models.list(chat)).selectedId).isNull();
    await check(models.modelFor('chat')).throws<RpcError>(
      (it) => it
        ..has((e) => e.args['reason'], 'reason').equals('modelsUnread')
        ..has((e) => e.retryable, 'retryable').equals(true),
    );

    await db.customStatement('ALTER TABLE away RENAME TO app_cache');
    check(await models.modelFor('chat')).equals('shared');
  });

  test('a window\'s chat that is on another Hermes connection than the one in '
      'use says its own name, until it is on that one', () async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    const own = core.Model(id: 'shared', name: 'Shared');
    final agent = hermesSyntheticModel(name: 'Harbour');
    final container = ProviderContainer(
      overrides: [
        reviewerModeProvider.overrideWithValue(false),
        apiServiceProvider.overrideWithValue(_AgentApi()),
        isAuthenticatedProvider2.overrideWithValue(true),
        appDatabaseProvider.overrideWithValue(db),
        openWebUiAccountAvailableProvider.overrideWithValue(true),
        hermesConfigProvider.overrideWith(_TwoAgents.new),
        modelsProvider.overrideWith(() => _Listed([own, agent])),
        directModelDiscoveryProvider.overrideWith(() => _Discovery()),
        defaultModelProvider.overrideWith((ref) async => own),
        loadConversationProvider.overrideWith((ref, id) async => _harbour(id)),
      ],
      retry: (_, _) => null,
    );
    addTearDown(container.dispose);
    container.listen(modelsProvider, (_, _) {});
    final events = EventBus();
    var told = 0;
    events.tap((event, _, _) {
      if (event == ConduitEvents.modelsChanged) told++;
    });
    const ofHermes = '${kHermesSessionConversationIdPrefix}tides';
    final models = ModelsService(
      container,
      events: events,
      hermesElsewhere: (session) => session == 'tides'
          ? HermesConfigController.connectionIdentityFor(
              container.read(hermesConnectionsProvider).last,
            )
          : null,
    );
    addTearDown(models.dispose);
    Future<void> put(String connection) =>
        container.read(chatConnectionNotesProvider.notifier).put(db, 'chat', [
          ChatConnectionNote.onDevice(agent.id, connection: connection),
        ]);
    Future<(String?, String?)> shown(String chat) async {
      final list = await models.list(ModelListQuery(chatId: chat));
      return (list.selectedId, list.selectedName);
    }

    await container.read(chatConnectionNotesProvider.future);
    await put('skerry');
    check(await shown('chat')).equals((agent.id, 'Skerry'));
    check(await shown('other')).equals(('shared', null));

    // Its message box says the same, a bot's own title before it.
    final composer = ComposerService(
      container,
      readChat: (id) async => id == 'bot' || id == ofHermes
          ? markNativeHermesConversation(
              _harbour(id).copyWith(
                metadata: {
                  if (id == 'bot') kHermesBotTitleMetadataKey: 'Field Guide',
                  kHermesConnectionIdentityMetadataKey:
                      HermesConfigController.connectionIdentityFor(
                        container.read(hermesConnectionsProvider).last,
                      ),
                },
              ),
            )
          : _harbour(id),
    );
    Future<String?> boxOf(String chat) async => (await composer.options(
      ComposerOptionsQuery(chatId: chat, modelId: agent.id),
    )).placeholderName;
    check(await boxOf('chat')).equals('Skerry');
    check(await boxOf('unnoted')).equals('Harbour');
    check(await boxOf('bot')).equals('Field Guide');

    // So does a chat of Hermes's own, until the one in use is picked there.
    check(await shown(ofHermes)).equals((agent.id, 'Skerry'));
    check(await shown('${kHermesSessionConversationIdPrefix}here')).equals((
      agent.id,
      null,
    ));
    check(await boxOf(ofHermes)).equals('Skerry');
    final open = container.read(activeConversationProvider.notifier);
    open.set(_harbour('unnoted'));
    await models.select(agent.id, chatId: ofHermes);
    check(await shown(ofHermes)).equals((agent.id, null));
    check(await boxOf(ofHermes)).equals('Harbour');
    open.set(null);

    // Picked while its own was in use, though, it stays on that one: the agents
    // of both have the same id.
    final hermes =
        container.read(hermesConfigProvider.notifier) as _TwoAgents;
    hermes.use('skerry');
    await models.select(agent.id, chatId: ofHermes);
    hermes.use('harbour');
    check(await shown(ofHermes)).equals((agent.id, 'Skerry'));
    check(await boxOf(ofHermes)).equals('Skerry');

    // It gets another name, is in use, and is removed.
    Future<bool> tells(void Function() change) async {
      await pumpEventQueue();
      final before = told;
      change();
      await pumpEventQueue();
      return told > before;
    }

    const renamed = {'harbour': 'Harbour', 'skerry': 'Lighthouse'};
    check(await tells(() => hermes.save(renamed))).isTrue();
    check(await shown('chat')).equals((agent.id, 'Lighthouse'));
    check(await boxOf('chat')).equals('Lighthouse');
    check(await tells(() => hermes.save(renamed))).isFalse();
    check(await tells(() => hermes.use('skerry'))).isTrue();
    check(await shown('chat')).equals((agent.id, null));
    check(await tells(() => hermes.use('harbour'))).isTrue();
    check(await tells(() => hermes.save({'harbour': 'Harbour'}))).isTrue();
    check((await shown('chat')).$2).isNull();
    hermes.save({'harbour': 'Harbour', 'skerry': 'Skerry'});

    // A message was sent on the one in use: the windows are told.
    await pumpEventQueue();
    final before = told;
    await put('harbour');
    await pumpEventQueue();
    check(told).isGreaterThan(before);
    check(await shown('chat')).equals((agent.id, null));
  });

  test('a Direct model picked in a window\'s chat of the account is its model '
      'after a restart, until the server\'s is picked there', () async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    const own = core.Model(id: 'shared', name: 'Shared');
    final profile = DirectConnectionProfile(
      id: 'local',
      name: 'local',
      adapterKey: kOllamaAdapterKey,
      baseUrl: 'http://local.example',
    );
    Future<(ModelsService, String, ProviderContainer)> start() async {
      final registry = DirectModelRegistry();
      final direct = registry.replaceProfileModels(profile, [
        DirectRemoteModel(id: 'shared'),
      ]).single;
      final container = ProviderContainer(
        overrides: [
          reviewerModeProvider.overrideWithValue(false),
          apiServiceProvider.overrideWithValue(_AgentApi()),
          isAuthenticatedProvider2.overrideWithValue(true),
          appDatabaseProvider.overrideWithValue(db),
          openWebUiAccountAvailableProvider.overrideWithValue(true),
          modelsProvider.overrideWith(() => _Listed([own, direct])),
          directModelRegistryProvider.overrideWithValue(registry),
          directModelDiscoveryProvider.overrideWith(() => _Discovery([direct])),
          directConnectionProfilesProvider.overrideWithBuild(
            (_, _) => [profile],
          ),
          defaultModelProvider.overrideWith((ref) async => own),
          loadConversationProvider.overrideWith(
            (ref, id) async => _harbour(id),
          ),
        ],
        retry: (_, _) => null,
      );
      container.listen(modelsProvider, (_, _) {});
      final models = ModelsService(container);
      addTearDown(container.dispose);
      addTearDown(models.dispose);
      return (models, direct.id, container);
    }

    final (first, direct, app) = await start();
    check(await first.modelFor('chat')).equals('shared');
    await first.select(direct, chatId: 'chat');
    // The first message of the chat it is picked for names another model. The
    // core notes that one, before or after the pick has landed.
    for (final (chat, late) in [('made', false), ('late', true)]) {
      await first.select(direct);
      final sending = await first.sending(null, picked: direct);
      void taken() => answererToNote(app, const [own])(_harbour(chat), db);
      if (!late) taken();
      first.sent(sending, toChat: chat, model: 'shared');
      await pumpEventQueue();
      if (late) taken();
    }
    // So does a message of a chat that has one.
    answererToNote(app, const [own])(_harbour('chat'), db);
    await pumpEventQueue();

    final (second, _, _) = await start();
    check(await second.modelFor('chat')).equals(direct);
    check(await second.modelFor('made')).equals(direct);
    check(await second.modelFor('late')).equals(direct);
    check(await second.modelFor('other')).equals('shared');
    await second.select('shared', chatId: 'chat');
    await pumpEventQueue();

    final (third, _, _) = await start();
    check(await third.modelFor('chat')).equals('shared');
  });

  test(
    'a Direct model picked in one window\'s chat and gone since stands in no '
    'other chat\'s way',
    () async {
      final registry = DirectModelRegistry();
      final gone = registry.replaceProfileModels(
        DirectConnectionProfile(
          id: 'local',
          name: 'local',
          adapterKey: kOllamaAdapterKey,
          baseUrl: 'http://local.example',
        ),
        [DirectRemoteModel(id: 'sample')],
      ).single;
      const harbor = core.Model(id: 'harbor', name: 'Harbor');
      const agent = 'agent:north:codex:gpt';
      final listed = _Listed([harbor, gone]);
      final container = ProviderContainer(
        overrides: [
          reviewerModeProvider.overrideWithValue(false),
          apiServiceProvider.overrideWithValue(null),
          openWebUiAccountAvailableProvider.overrideWithValue(false),
          modelsProvider.overrideWith(() => listed),
          directModelRegistryProvider.overrideWithValue(registry),
          directModelDiscoveryProvider.overrideWith(() => _Discovery()),
          defaultModelProvider.overrideWith((ref) async => harbor),
          loadConversationProvider.overrideWith(
            (ref, id) async => Conversation(
              id: id,
              title: 'Harbour',
              createdAt: DateTime.utc(2026),
              updatedAt: DateTime.utc(2026),
              model: id == 'agent-chat' ? agent : null,
            ),
          ),
        ],
        retry: (_, _) => null,
      );
      addTearDown(container.dispose);
      container.listen(modelsProvider, (_, _) {});
      final models = ModelsService(container);
      addTearDown(models.dispose);
      await models.select(gone.id, chatId: 'picked-chat');
      container.read(selectedModelProvider.notifier).set(harbor);
      registry.removeProfile('local');
      listed.show([harbor]);

      await check(models.modelFor('picked-chat')).throws<RpcError>();
      check(await models.modelFor('plain-chat')).equals(harbor.id);
      check(await models.modelFor(null)).equals(harbor.id);
      check(await models.modelFor('agent-chat')).equals(agent);
    },
  );

  for (final temporary in [false, true]) {
    test('a Direct model picked in ${temporary ? 'a temporary' : 'New'} Chat '
        'and gone since: no other service takes the message', () async {
      final registry = DirectModelRegistry();
      final gone = registry.replaceProfileModels(
        DirectConnectionProfile(
          id: 'local',
          name: 'local',
          adapterKey: kOllamaAdapterKey,
          baseUrl: 'http://local.example',
        ),
        [DirectRemoteModel(id: 'sample')],
      ).single;
      const harbor = core.Model(id: 'harbor', name: 'Harbor');
      final listed = _Listed([harbor, gone]);
      final container = ProviderContainer(
        overrides: [
          reviewerModeProvider.overrideWithValue(false),
          apiServiceProvider.overrideWithValue(null),
          openWebUiAccountAvailableProvider.overrideWithValue(false),
          modelsProvider.overrideWith(() => listed),
          directModelRegistryProvider.overrideWithValue(registry),
          directModelDiscoveryProvider.overrideWith(() => _Discovery()),
          defaultModelProvider.overrideWith((ref) async => harbor),
        ],
        retry: (_, _) => null,
      );
      addTearDown(container.dispose);
      container.listen(modelsProvider, (_, _) {});
      final models = ModelsService(container);
      addTearDown(models.dispose);
      await models.select(gone.id, temporary: temporary);
      container.read(selectedModelProvider.notifier).set(harbor);
      registry.removeProfile('local');
      listed.show([harbor]);

      await check(models.modelFor(null, temporary: temporary)).throws<RpcError>(
        (it) => it
          ..has((e) => e.code, 'code').equals(ConduitErrorCodes.notFound)
          ..has((e) => e.args, 'args').deepEquals({'model': gone.id}),
      );
      final list = await models.list(ModelListQuery(temporary: temporary));
      check(list.selectedId).isNull();
      // What tells the window apart from a chat with nothing picked.
      check(list.revision).isGreaterThan(0);

      await models.select(harbor.id, temporary: temporary);
      check(await models.modelFor(null, temporary: temporary))
          .equals(harbor.id);
    });
  }

  for (final (what, temporary, taken) in [
    ('New Chat whose pick a send took', false, true),
    ('a temporary chat whose pick a send took', true, true),
    ('New Chat whose picked model the server dropped', false, false),
    ('a temporary chat whose picked model the server dropped', true, false),
  ]) {
    test('$what names the model its next turn runs on, with none selected and '
        'no default', () async {
      const harbor = core.Model(id: 'harbor', name: 'Harbor');
      const kiln = core.Model(id: 'kiln', name: 'Kiln');
      final listed = _Listed([harbor, kiln]);
      final container = ProviderContainer(
        overrides: [
          reviewerModeProvider.overrideWithValue(false),
          apiServiceProvider.overrideWithValue(null),
          openWebUiAccountAvailableProvider.overrideWithValue(false),
          modelsProvider.overrideWith(() => listed),
          directModelDiscoveryProvider.overrideWith(() => _Discovery()),
          defaultModelProvider.overrideWith((ref) async => null),
        ],
        retry: (_, _) => null,
      );
      addTearDown(container.dispose);
      container.listen(modelsProvider, (_, _) {});
      final models = ModelsService(container);
      addTearDown(models.dispose);
      await models.select(kiln.id, temporary: temporary);
      if (taken) {
        final sending = await models.sending(null, temporary: temporary);
        models.sent(sending, toChat: 'made', model: kiln.id);
      } else {
        listed.show([harbor]);
      }
      container.read(selectedModelProvider.notifier).clear();

      final list = await models.list(ModelListQuery(temporary: temporary));
      // By which the window leaves the model to the list.
      check(list.revision).isGreaterThan(0);
      check(await models.modelFor(null, temporary: temporary))
          .equals(harbor.id);
      check(list.selectedId).equals(harbor.id);
    });
  }

  for (final (name, session, catalog, code, args) in [
    (
      'could not be read: refused for now',
      true,
      false,
      ConduitErrorCodes.serverError,
      {'reason': 'modelsUnread'},
    ),
    (
      'was read without it: refused as gone',
      true,
      true,
      ConduitErrorCodes.notFound,
      {'model': 'librechat:Sample:retired'},
    ),
    (
      'is of an account signed out: asked to sign in there',
      false,
      true,
      ConduitErrorCodes.unauthenticated,
      {'backend': 'libreChat', 'reason': 'libreChatSignedOut'},
    ),
  ]) {
    test('a LibreChat chat whose model is not listed, with no default to '
        'stand in, where the catalog $name', () async {
      const saved = 'librechat:Sample:retired';
      final registry = DirectModelRegistry();
      final cloud = registry.replaceProfileModels(
        DirectConnectionProfile(
          id: 'cloud',
          name: 'cloud',
          adapterKey: kOllamaAdapterKey,
          baseUrl: 'http://cloud.example',
        ),
        [DirectRemoteModel(id: 'sample')],
      ).single;
      final container = ProviderContainer(
        overrides: [
          reviewerModeProvider.overrideWithValue(false),
          apiServiceProvider.overrideWithValue(null),
          openWebUiAccountAvailableProvider.overrideWithValue(false),
          primaryAccountKindProvider.overrideWithValue(
            PrimaryAccountKind.libreChat,
          ),
          libreChatSessionHandleProvider.overrideWithValue(
            session ? _signedIn() : null,
          ),
          libreChatModelCatalogProvider.overrideWith(
            (ref) async =>
                catalog ? const [] : throw StateError('the server is away'),
          ),
          modelsProvider.overrideWith(() => _Listed([cloud])),
          directModelRegistryProvider.overrideWithValue(registry),
          directModelDiscoveryProvider.overrideWith(() => _Discovery()),
          defaultModelProvider.overrideWith((ref) async => null),
          loadConversationProvider.overrideWith(
            (ref, id) async => withChatStorageProvenance(
              Conversation(
                id: id,
                title: 'Harbour',
                createdAt: DateTime.utc(2026),
                updatedAt: DateTime.utc(2026),
                model: saved,
              ),
              ChatStorageKind.libreChat,
            ),
          ),
        ],
        retry: (_, _) => null,
      );
      addTearDown(container.dispose);
      container.listen(modelsProvider, (_, _) {});
      final models = ModelsService(container);
      addTearDown(models.dispose);
      container.read(selectedModelProvider.notifier).set(cloud);
      // Known by now, however it went.
      await container
          .read(libreChatModelCatalogProvider.future)
          .then((_) {}, onError: (Object _) {});

      await check(models.modelFor('lc-chat')).throws<RpcError>(
        (it) => it
          ..has((e) => e.code, 'code').equals(code)
          ..has((e) => e.args, 'args').deepEquals(args),
      );
    });
  }

  test('the list of a LibreChat chat whose catalog keeps failing does not wait '
      'for its next tries, nor does a turn', () {
    fakeAsync((time) {
      const harbor = core.Model(id: 'harbor', name: 'Harbor');
      final container = ProviderContainer(
        overrides: [
          reviewerModeProvider.overrideWithValue(false),
          apiServiceProvider.overrideWithValue(null),
          openWebUiAccountAvailableProvider.overrideWithValue(false),
          primaryAccountKindProvider.overrideWithValue(
            PrimaryAccountKind.libreChat,
          ),
          libreChatSessionHandleProvider.overrideWithValue(_signedIn()),
          libreChatModelCatalogProvider.overrideWith(
            (ref) async => throw Exception('the server is away'),
          ),
          modelsProvider.overrideWith(() => _Listed([harbor])),
          directModelDiscoveryProvider.overrideWith(() => _Discovery()),
          defaultModelProvider.overrideWith((ref) async => null),
          loadConversationProvider.overrideWith(
            (ref, id) async => withChatStorageProvenance(
              Conversation(
                id: id,
                title: 'Harbour',
                createdAt: DateTime.utc(2026),
                updatedAt: DateTime.utc(2026),
                model: 'librechat:Sample:kept',
              ),
              ChatStorageKind.libreChat,
            ),
          ),
        ],
        // The next try is as good as never.
        retry: (_, error) =>
            '$error'.contains('away') ? const Duration(days: 1) : null,
      );
      addTearDown(container.dispose);
      container
        ..listen(modelsProvider, (_, _) {})
        ..listen(libreChatModelCatalogProvider, (_, _) {});
      final models = ModelsService(container);
      addTearDown(models.dispose);
      time.flushMicrotasks();
      check(container.read(libreChatModelCatalogProvider).hasError).isTrue();

      ModelList? listed;
      Object? refusal;
      unawaited(
        models
            .list(const ModelListQuery(chatId: 'chat'))
            .then((list) => listed = list),
      );
      unawaited(
        models
            .modelFor('chat')
            .then<void>((_) {}, onError: (Object error) => refusal = error),
      );
      time.flushMicrotasks();
      // Harbor is another service's, which this chat never takes.
      check(listed?.models).isNotNull().isEmpty();
      check(refusal)
          .isA<RpcError>()
          .has((e) => e.args['reason'], 'reason')
          .equals('modelsUnread');
    });
  });

  for (final signedIn in [true, false]) {
    test(
      'an Open WebUI chat whose model is not offered, '
      '${signedIn ? 'signed in, is told it is gone' : 'signed out, is asked to sign in'}',
      () async {
        final container = ProviderContainer(
          overrides: [
            reviewerModeProvider.overrideWithValue(false),
            apiServiceProvider.overrideWithValue(_AgentApi()),
            isAuthenticatedProvider2.overrideWithValue(signedIn),
            openWebUiAccountAvailableProvider.overrideWithValue(signedIn),
            modelsProvider.overrideWith(() => _Listed(const [])),
            directModelDiscoveryProvider.overrideWith(() => _Discovery()),
            defaultModelProvider.overrideWith((ref) async => null),
            loadConversationProvider.overrideWith(
              (ref, id) async => Conversation(
                id: id,
                title: 'Harbour',
                createdAt: DateTime.utc(2026),
                updatedAt: DateTime.utc(2026),
                model: 'retired',
              ),
            ),
          ],
          retry: (_, _) => null,
        );
        addTearDown(container.dispose);
        container.listen(modelsProvider, (_, _) {});
        final models = ModelsService(container);
        addTearDown(models.dispose);
        await check(models.modelFor('chat')).throws<RpcError>(
          (it) => it
            ..has((e) => e.code, 'code').equals(
              signedIn
                  ? ConduitErrorCodes.notFound
                  : ConduitErrorCodes.unauthenticated,
            )
            ..has((e) => e.args, 'args').deepEquals(
              signedIn
                  ? {'model': 'retired'}
                  : {'backend': 'openWebUi', 'reason': 'openWebUiSignedOut'},
            ),
        );
      },
    );
  }

  test('a gone model\'s place is taken by a selection that fits without '
      'waiting for the account\'s default', () async {
    const harbor = core.Model(id: 'harbor', name: 'Harbor');
    final container = ProviderContainer(
      overrides: [
        reviewerModeProvider.overrideWithValue(false),
        apiServiceProvider.overrideWithValue(null),
        openWebUiAccountAvailableProvider.overrideWithValue(false),
        modelsProvider.overrideWith(() => _Listed([harbor])),
        directModelDiscoveryProvider.overrideWith(() => _Discovery()),
        defaultModelProvider.overrideWith(
          (ref) => Completer<core.Model?>().future,
        ),
        loadConversationProvider.overrideWith(
          (ref, id) async => Conversation(
            id: id,
            title: 'Harbour',
            createdAt: DateTime.utc(2026),
            updatedAt: DateTime.utc(2026),
            model: 'retired',
          ),
        ),
      ],
      retry: (_, _) => null,
    );
    addTearDown(container.dispose);
    container.listen(modelsProvider, (_, _) {});
    final models = ModelsService(container);
    addTearDown(models.dispose);
    container.read(selectedModelProvider.notifier).set(harbor);
    String? runs;
    unawaited(models.modelFor('chat').then((id) => runs = id));
    await pumpEventQueue(times: 200);
    check(runs).equals('harbor');
  });

  // A server may name a model of its own as this device names a connection's.
  for (final (storage, entry) in [
    (ChatStorageKind.openWebUi, ChatSettingsEntry.editor),
    (ChatStorageKind.directLocal, ChatSettingsEntry.none),
  ]) {
    test('a chat of ${storage.name} saved with an id a Direct connection '
        'offers too has the settings menu of its own service', () async {
      final registry = DirectModelRegistry();
      final local = registry.replaceProfileModels(
        DirectConnectionProfile(
          id: 'local',
          name: 'local',
          adapterKey: kOllamaAdapterKey,
          baseUrl: 'http://local.example',
        ),
        [DirectRemoteModel(id: 'sample')],
      ).single;
      final container = ProviderContainer(
        overrides: [
          reviewerModeProvider.overrideWithValue(false),
          apiServiceProvider.overrideWithValue(_AgentApi()),
          appDatabaseProvider.overrideWithValue(null),
          openWebUiAccountAvailableProvider.overrideWithValue(true),
          openWebUiChatSettingsAccessProvider.overrideWith(
            (ref) async => OpenWebUiChatSettingsAccess.all,
          ),
          appSettingsProvider.overrideWithValue(
            const AppSettings(advancedFeaturesEnabled: true),
          ),
          modelsProvider.overrideWith(() => _Listed([local])),
          directModelRegistryProvider.overrideWithValue(registry),
          directModelDiscoveryProvider.overrideWith(() => _Discovery([local])),
          loadConversationProvider.overrideWith(
            (ref, id) async => withChatStorageProvenance(
              Conversation(
                id: id,
                title: 'Harbour',
                createdAt: DateTime.utc(2026),
                updatedAt: DateTime.utc(2026),
                model: local.id,
              ),
              storage,
            ),
          ),
        ],
        retry: (_, _) => null,
      );
      addTearDown(container.dispose);
      container.listen(modelsProvider, (_, _) {});
      final settings = await ChatSettingsService(container)
          .get(const ChatSettingsQuery(chatId: 'chat'));
      check(settings.entry).equals(entry);
    });
  }

  test('a chat on a Hermes model, with Hermes turned off, says so', () async {
    const harbor = core.Model(id: 'harbor', name: 'Harbor');
    final container = ProviderContainer(
      overrides: [
        reviewerModeProvider.overrideWithValue(false),
        apiServiceProvider.overrideWithValue(null),
        openWebUiAccountAvailableProvider.overrideWithValue(false),
        hermesConfigProvider.overrideWith(_HermesOff.new),
        modelsProvider.overrideWith(() => _Listed([harbor])),
        directModelDiscoveryProvider.overrideWith(() => _Discovery()),
        defaultModelProvider.overrideWith((ref) async => harbor),
        loadConversationProvider.overrideWith(
          (ref, id) async => Conversation(
            id: id,
            title: 'Harbour',
            createdAt: DateTime.utc(2026),
            updatedAt: DateTime.utc(2026),
            model: '${kHermesModelIdPrefix}ferry',
          ),
        ),
      ],
      retry: (_, _) => null,
    );
    addTearDown(container.dispose);
    container.listen(modelsProvider, (_, _) {});
    final models = ModelsService(container);
    addTearDown(models.dispose);
    await check(models.modelFor('chat')).throws<RpcError>(
      (it) => it
        ..has((e) => e.code, 'code').equals(ConduitErrorCodes.unauthenticated)
        ..has(
          (e) => e.args,
          'args',
        ).deepEquals({'backend': 'hermes', 'reason': 'hermesTurnedOff'}),
    );
  });

  for (final inLibreChat in [false, true]) {
    test('another service\'s model cannot answer in a '
        '${inLibreChat ? 'LibreChat' : 'Hermes'} chat: a message and '
        'Regenerate say so, and the chat stays as it was', () async {
      final now = DateTime.utc(2026);
      late final Conversation shown;
      final libreChat = libreChatCatalog(
        endpoints: const {'openAI': <String, dynamic>{}},
        startupConfig: const {},
        models: const {
          'openAI': ['harbor'],
        },
      ).single;
      final registry = DirectModelRegistry();
      final direct = registry.replaceProfileModels(
        DirectConnectionProfile(
          id: 'cloud',
          name: 'cloud',
          adapterKey: kOllamaAdapterKey,
          baseUrl: 'http://cloud.example',
        ),
        [DirectRemoteModel(id: 'sample')],
      ).single;
      final container = ProviderContainer(
        overrides: [
          reviewerModeProvider.overrideWithValue(false),
          apiServiceProvider.overrideWithValue(null),
          openWebUiAccountAvailableProvider.overrideWithValue(false),
          libreChatSessionHandleProvider.overrideWithValue(_signedIn()),
          libreChatModelCatalogProvider.overrideWith(
            (ref) async => [libreChat],
          ),
          modelsProvider.overrideWith(() => _Listed([direct, libreChat])),
          directModelRegistryProvider.overrideWithValue(registry),
          directModelDiscoveryProvider.overrideWith(() => _Discovery([direct])),
          activeConversationProvider.overrideWith(_OpenChat.new),
          defaultModelProvider.overrideWith((ref) async => null),
          hermesConfigProvider.overrideWith(_HermesOn.new),
          loadConversationProvider.overrideWith((ref, _) async => shown),
        ],
        retry: (_, _) => null,
      );
      addTearDown(container.dispose);
      container.listen(modelsProvider, (_, _) {});
      final id = inLibreChat ? 'lc' : '${kHermesSessionConversationIdPrefix}s1';
      final open = Conversation(
        id: id,
        title: 'Harbour',
        createdAt: now,
        updatedAt: now,
        model: inLibreChat ? libreChat.id : null,
        metadata: inLibreChat
            ? const {}
            : const {'backend': 'hermes', 'hermesSessionId': 's1'},
        messages: [
          for (final (id, role) in [('u1', 'user'), ('a1', 'assistant')])
            ChatMessage(id: id, role: role, content: id, timestamp: now),
        ],
      );
      shown = inLibreChat
          ? withChatStorageProvenance(open, ChatStorageKind.libreChat)
          : markNativeHermesConversation(open);
      container.read(activeConversationProvider.notifier).set(shown);
      container.listen(chatMessagesProvider, (_, _) {});
      final turns = TurnsService(container, EventBus(), followsAppChat: true);
      addTearDown(turns.dispose);
      final model = inLibreChat ? direct.id : libreChat.id;
      for (final (what, turn) in [
        (
          'a message',
          () => turns.send(
            SendTurn(
              chatId: id,
              model: model,
              text: 'And you?',
              openChat: true,
            ),
          ),
        ),
        (
          'Regenerate',
          () => turns.regenerate(
            RegenerateTurn(chatId: id, messageId: 'a1', model: model),
          ),
        ),
      ]) {
        await check(because: what, turn()).throws<RpcError>(
          (it) => it
            ..has((e) => e.code, 'code').equals(ConduitErrorCodes.unsupported)
            ..has(
              (e) => e.args,
              'args',
            ).deepEquals({'reason': 'modelCannotAnswer'}),
        );
        check(
          because: what,
          container.read(chatMessagesProvider),
        ).length.equals(2);
      }
      // Nor is it offered there, as it is for a new chat.
      final models = ModelsService(container);
      addTearDown(models.dispose);
      Future<List<String>> offered(String? chatId) async => [
        for (final model in (await models.list(
          ModelListQuery(chatId: chatId),
        )).models)
          model.id,
      ];
      check(await offered(id))
          .deepEquals([inLibreChat ? libreChat.id : direct.id]);
      check(await offered(null)).deepEquals([direct.id, libreChat.id]);
    });
  }

  group('beside the app\'s open chat', () {
    const own = core.Model(id: 'own', name: 'Own');
    const harbor = core.Model(id: 'harbor', name: 'Harbor');
    final registry = DirectModelRegistry();
    final cloud = registry.replaceProfileModels(
      DirectConnectionProfile(
        id: 'cloud',
        name: 'cloud',
        adapterKey: kOllamaAdapterKey,
        baseUrl: 'http://cloud.example',
      ),
      [DirectRemoteModel(id: 'sample')],
    ).single;
    Conversation chat(String id, String? model) => Conversation(
      id: id,
      title: 'Harbour',
      createdAt: DateTime.utc(2026),
      updatedAt: DateTime.utc(2026),
      model: model,
    );

    (ProviderContainer, ModelsService) start([
      List<Override> extra = const [],
    ]) {
      final container = ProviderContainer(
        overrides: [
          reviewerModeProvider.overrideWithValue(false),
          if (extra.isEmpty) apiServiceProvider.overrideWithValue(null),
          ...extra,
          openWebUiAccountAvailableProvider.overrideWithValue(extra.isNotEmpty),
          modelsProvider.overrideWith(() => _Listed([own, harbor, cloud])),
          directModelRegistryProvider.overrideWithValue(registry),
          directModelDiscoveryProvider.overrideWith(() => _Discovery()),
          activeConversationProvider.overrideWith(_OpenChat.new),
          defaultModelProvider.overrideWith((ref) async => harbor),
          loadConversationProvider.overrideWith(
            (ref, id) async => chat(id, switch (id) {
              'gone-chat' => 'retired',
              'agent-chat' => _agent.id,
              _ => null,
            }),
          ),
        ],
        retry: (_, _) => null,
      );
      addTearDown(container.dispose);
      container.listen(modelsProvider, (_, _) {});
      final models = ModelsService(container);
      addTearDown(models.dispose);
      return (container, models);
    }

    test('a new chat and one without a model take the default, not the open '
        'chat\'s', () async {
      final (container, models) = start();
      container
          .read(activeConversationProvider.notifier)
          .set(chat('open', own.id));
      container.read(selectedModelProvider.notifier).show(own);
      check(await models.modelFor(null)).equals(harbor.id);
      check(await models.modelFor('plain-chat')).equals(harbor.id);
    });

    test('a pick for another chat leaves the open chat\'s alone', () async {
      final (container, models) = start();
      container
          .read(activeConversationProvider.notifier)
          .set(chat('open', own.id));
      container.read(selectedModelProvider.notifier).show(own);
      await models.select(cloud.id, chatId: 'plain-chat');
      check(await models.modelFor('plain-chat')).equals(cloud.id);
      check(container.read(selectedModelProvider)).identicalTo(own);
      check(container.read(isManualModelSelectionProvider)).isFalse();
      await models.select(harbor.id, chatId: 'open');
      check(container.read(selectedModelProvider)).identicalTo(harbor);
      check(container.read(isManualModelSelectionProvider)).isTrue();
    });

    test('a coding agent picked for another chat leaves the open chat\'s '
        'model alone', () async {
      final (container, models) = start([
        apiServiceProvider.overrideWithValue(_AgentApi()),
        terminalAgentsSupportedProvider.overrideWithValue(true),
        terminalAvailableServersProvider.overrideWith((ref) async => [_north]),
        terminalSystemServersForChatProvider.overrideWithValue(
          (chatId) async => [_north],
        ),
      ]);
      container
          .read(activeConversationProvider.notifier)
          .set(chat('open', own.id));
      container.read(selectedModelProvider.notifier).show(own);
      container.read(selectedTerminalIdProvider.notifier).set('north');
      await models.select(_agent.id, chatId: 'plain-chat');
      check(await models.modelFor('plain-chat')).equals(_agent.id);
      check(container.read(selectedModelProvider)).identicalTo(own);

      // Switch: an agent on another terminal than the open chat's.
      container.read(selectedTerminalIdProvider.notifier).set('south');
      final list = await models.select(_agent.id, chatId: 'agent-chat');
      check(list.selectedId).equals(_agent.id);
      check(await models.modelFor('agent-chat')).equals(_agent.id);
      check(container.read(selectedTerminalIdProvider)).equals('south');
      check(container.read(selectedModelProvider)).identicalTo(own);
    });

    test('a selection of another service leaves a gone model\'s place to a '
        'default of its own', () async {
      final (container, models) = start();
      container.read(selectedModelProvider.notifier).set(cloud);
      // The account's default, not the first model listed.
      check(await models.modelFor('gone-chat')).equals(harbor.id);
    });
  });
}
