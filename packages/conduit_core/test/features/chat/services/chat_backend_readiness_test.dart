import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/database/account_storage_isolation.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_connection_notes.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/providers/context_attachments_provider.dart';
import 'package:conduit_core/features/chat/services/chat_backend_readiness.dart';
import 'package:conduit_core/features/chat/services/chat_message_actions.dart';
import 'package:conduit_core/features/chat/services/historical_message_regeneration.dart';
import 'package:conduit_core/features/chat/voice_mode/chat_voice_send.dart';
import 'package:conduit_core/features/direct_connections/models/direct_connection_profile.dart';
import 'package:conduit_core/features/direct_connections/models/direct_remote_model.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart';
import 'package:conduit_core/features/direct_connections/services/direct_model_registry.dart';
import 'package:conduit_core/features/direct_connections/services/direct_provider_adapter.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart';
import 'package:conduit_core/features/librechat/models/librechat_session.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/features/librechat/services/librechat_session_handle.dart';
import 'package:conduit_core/features/librechat/services/librechat_session_store.dart';
import 'package:conduit_core/features/librechat/models/librechat_model.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_route_refused.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/openwebui_chat_settings.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:dio/dio.dart';
import 'package:drift/drift.dart' show Value;
import 'package:drift/native.dart';
import 'package:riverpod/misc.dart' show Override;
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import '../../../support/on_fake_time.dart';

final class _OpenDatabaseAccess extends OpenWebUiDatabaseAccessNotifier {
  @override
  OpenWebUiDatabaseAccessPhase build() => OpenWebUiDatabaseAccessPhase.open;
}

/// The account's store: closed until a sign-in opened it.
final _storeProvider = NotifierProvider<_Store, AppDatabase?>(_Store.new);

final class _Store extends Notifier<AppDatabase?> {
  @override
  AppDatabase? build() => _failed ? throw StateError('not a database') : null;

  bool _failed = false;

  void open(AppDatabase store) => state = store;

  void fail() {
    _failed = true;
    ref.invalidateSelf();
  }
}

/// The client for the account's address, a new one for another address.
final _clientProvider = NotifierProvider<_Client, ApiService>(_Client.new);

final class _Client extends Notifier<ApiService> {
  @override
  ApiService build() => _api();

  void readdress() => state = _api();
}

/// Whether the account's server keeps no chat, which it says late.
final _enforcedProvider = NotifierProvider<_Enforced, bool>(_Enforced.new);

final class _Enforced extends Notifier<bool> {
  @override
  bool build() => false;

  void enforce() => state = true;
}

final class _Isolation extends OpenWebUiAccountStorageIsolation {
  @override
  void build() {}
}

final class _Hermes extends HermesConfigController {
  /// Its connection is being changed: nothing new is admitted on it.
  bool changing = false;

  /// Runs as a turn finds its connection being changed.
  void Function()? onRefused;

  @override
  int? captureSessionActionAdmission() {
    if (!changing) return super.captureSessionActionAdmission();
    onRefused?.call();
    return null;
  }

  _Hermes(this.config, {this.hydration});

  final HermesConfig config;

  /// The saved secrets' read, still out until it completes.
  final Completer<void>? hydration;

  @override
  HermesConfig build() => config;

  @override
  Future<void> waitForSecretsHydration() =>
      hydration?.future ?? Future<void>.value();

  @override
  Future<String> ensureSessionKey() async => 'memory';
}

final class _NoDrainSync extends SyncEngine {
  @override
  SyncStatus build() => const SyncStatus();

  @override
  Future<void> drainNowForDatabase(AppDatabase expectedDatabase) async {}
}

final class _Auth extends AuthStateManager {
  _Auth(this.settled);

  final AuthState settled;

  @override
  Future<AuthState> build() async => settled;
}

final class _Active extends ActiveConversationNotifier {
  _Active(this.conversation);

  final Conversation conversation;

  @override
  Conversation? build() => conversation;
}

final class _Transcript extends ChatMessagesNotifier {
  _Transcript(this.initial);

  final List<ChatMessage> initial;

  @override
  List<ChatMessage> build() => initial;
}

final class _Selected extends SelectedModel {
  _Selected(this.model);

  final Model? model;

  @override
  Model? build() => model;
}

const _apiKeyHermes = HermesConfig(
  enabled: true,
  baseUrl: 'https://agent.example.test',
  apiKey: 'synthetic-key',
  sessionKey: 'memory',
);

final _gatewayAwaitingSignIn = HermesConfig(
  enabled: true,
  baseUrl: 'https://agent.example.test',
  mode: HermesBackendMode.desktopGateway,
  desktopAuthKind: HermesDesktopAuthKind.nativePkce,
  desktopCredentials: HermesDesktopCredentials(),
);

HermesApiService _hermesService() =>
    HermesApiService(config: _apiKeyHermes, dio: Dio());

ApiService _api() => ApiService(
  serverConfig: const ServerConfig(
    id: 'server',
    name: 'Server',
    url: 'https://server.example.test',
  ),
  workerManager: WorkerManager(),
);

const _signedIn = AuthState(
  status: AuthStatus.authenticated,
  token: 'synthetic-token',
  user: User(
    id: 'user-1',
    username: 'river',
    email: 'river@example.test',
    role: 'user',
  ),
);

const _signedOut = AuthState(status: AuthStatus.unauthenticated);

LibreChatSessionHandle _libreChatSession() {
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

final _profile = DirectConnectionProfile(
  id: 'profile',
  name: 'Provider',
  adapterKey: kOpenAiCompatibleAdapterKey,
  baseUrl: 'https://provider.example.test/v1',
  modelIdPrefix: 'pfx',
);

class _OneProfile extends DirectConnectionProfilesController {
  @override
  Future<List<DirectConnectionProfile>> build() async => [_profile];

  void change(DirectConnectionProfile profile) =>
      state = AsyncValue.data([profile]);
}

/// A provider no request gets to.
class _Refused implements DirectProviderAdapter {
  _Refused(this.refusal);

  final TailscaleRouteRefused refusal;

  /// Holds an answer until completed.
  Completer<void>? hold;

  @override
  String get key => kOpenAiCompatibleAdapterKey;

  @override
  Future<List<DirectRemoteModel>> listModels(DirectConnectionProfile _) async {
    await hold?.future;
    throw DioException.connectionError(
      requestOptions: RequestOptions(),
      reason: 'refused',
      error: refusal,
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Model _directModel(DirectModelRegistry registry, DirectModelSource source) =>
    registry
        .replaceProfileModels(
          _profile,
          [DirectRemoteModel(id: 'm', name: 'm')],
          source: source,
          openWebUiUrlIndex: source == DirectModelSource.openWebUi ? 1 : null,
        )
        .single;

final _libreChatModel = libreChatCatalog(
  startupConfig: const {},
  endpoints: const {
    'openAI': {'order': 0},
  },
  models: const {
    'openAI': ['synthetic-model'],
  },
).single;

const _openWebUiModel = Model(id: 'server-model', name: 'Server model');

Conversation _nativeHermesChat() => markNativeHermesConversation(
  Conversation(
    id: 'local:hermes_session-1',
    title: 'Agent chat',
    createdAt: DateTime.utc(2026, 11, 1),
    updatedAt: DateTime.utc(2026, 11, 1),
  ),
);

Conversation _chat(String id, {List<ChatMessage> messages = const []}) =>
    Conversation(
      id: id,
      title: 'Tides',
      createdAt: DateTime.utc(2026),
      updatedAt: DateTime.utc(2026),
      messages: messages,
    );

void main() {
  setUp(() => PreferencesStore.debugOverride(InMemoryKeyValueStore()));
  tearDown(PreferencesStore.debugReset);

  ProviderContainer containerWith({
    HermesConfig hermes = const HermesConfig(),
    HermesApiService? hermesService,
    Completer<void>? hermesHydration,
    LibreChatSessionHandle? libreChat,
    ApiService? api,
    Override? apiOverride,
    AuthState auth = _signedOut,
    DirectModelRegistry? registry,
    bool reviewerMode = false,
    List<Override> extra = const [],
  }) {
    final container = ProviderContainer(
      overrides: [
        hermesConfigProvider.overrideWith(
          () => _Hermes(hermes, hydration: hermesHydration),
        ),
        hermesApiServiceProvider.overrideWithValue(hermesService),
        libreChatSessionHandleProvider.overrideWithValue(libreChat),
        apiOverride ?? apiServiceProvider.overrideWithValue(api),
        authStateManagerProvider.overrideWith(() => _Auth(auth)),
        directModelRegistryProvider.overrideWithValue(
          registry ?? DirectModelRegistry(),
        ),
        reviewerModeProvider.overrideWithValue(reviewerMode),
        ...extra,
      ],
    );
    addTearDown(container.dispose);
    return container;
  }

  group('chatBackendNotReady', () {
    test(
      'Hermes: not set up, turned off, waiting for its sign-in, or ready',
      () {
        check(chatBackendNotReady(containerWith(), hermesSyntheticModel()))
            .equals(ChatBackendNotReady.hermesNotConfigured);
        // A saved connection with Hermes switched off is not one to set up.
        check(
          chatBackendNotReady(
            containerWith(
              hermes: const HermesConfig(
                baseUrl: 'https://agent.example.test',
                apiKey: 'synthetic-key',
              ),
            ),
            hermesSyntheticModel(),
          ),
        ).equals(ChatBackendNotReady.hermesTurnedOff);
        check(
          chatBackendNotReady(
            containerWith(
              hermes: _gatewayAwaitingSignIn,
              hermesService: _hermesService(),
            ),
            hermesSyntheticModel(),
          ),
        ).equals(ChatBackendNotReady.hermesAwaitsSignIn);
        check(
          chatBackendNotReady(
            containerWith(
              hermes: _apiKeyHermes,
              hermesService: _hermesService(),
            ),
            hermesSyntheticModel(),
          ),
        ).isNull();
      },
    );

    // Regenerate and edit answer through the open chat's backend whichever
    // model is picked.
    test('a Hermes chat is asked of Hermes whatever model is picked', () {
      check(
        chatBackendNotReady(
          containerWith(api: _api(), auth: _signedIn),
          _openWebUiModel,
          conversation: _nativeHermesChat(),
        ),
      ).equals(ChatBackendNotReady.hermesNotConfigured);
    });

    test('a chat kept on the device goes on with a connection of the device '
        'alone, whoever is signed in', () {
      final chat = withChatStorageProvenance(
        _chat('direct-local:tides'),
        ChatStorageKind.directLocal,
      );
      final registry = DirectModelRegistry();
      final device = _directModel(registry, DirectModelSource.device);
      final server = DirectModelRegistry();
      final throughServer = _directModel(server, DirectModelSource.openWebUi);
      for (final (model, connections, wanted) in [
        (device, registry, null),
        (_openWebUiModel, registry, ChatBackendNotReady.directChatOtherModel),
        (_libreChatModel, registry, ChatBackendNotReady.directChatOtherModel),
        (
          hermesSyntheticModel(),
          registry,
          ChatBackendNotReady.directChatOtherModel,
        ),
        (throughServer, server, ChatBackendNotReady.directChatOtherModel),
        (device, DirectModelRegistry(), ChatBackendNotReady.modelUnavailable),
      ]) {
        for (final signedIn in [true, false]) {
          for (final openChatDecides in [true, false]) {
            check(
              because: '${model.id}, signed in: $signedIn',
              chatBackendNotReady(
                containerWith(
                  api: signedIn ? _api() : null,
                  auth: signedIn ? _signedIn : _signedOut,
                  registry: connections,
                ),
                model,
                conversation: chat,
                openChatDecides: openChatDecides,
              ),
            ).equals(wanted);
          }
        }
      }
    });

    test('LibreChat: signed out or signed in', () {
      check(chatBackendNotReady(containerWith(), _libreChatModel))
          .equals(ChatBackendNotReady.libreChatSignedOut);
      check(
        chatBackendNotReady(
          containerWith(libreChat: _libreChatSession()),
          _libreChatModel,
        ),
      ).isNull();
    });

    test(
      'Open WebUI: no server, signed out, signed in, or reviewer mode',
      () async {
        check(chatBackendNotReady(containerWith(), _openWebUiModel))
            .equals(ChatBackendNotReady.openWebUiSignedOut);

        final signedOut = containerWith(api: _api());
        await signedOut.read(authStateManagerProvider.future);
        check(chatBackendNotReady(signedOut, _openWebUiModel))
            .equals(ChatBackendNotReady.openWebUiSignedOut);

        final signedIn = containerWith(api: _api(), auth: _signedIn);
        await signedIn.read(authStateManagerProvider.future);
        check(chatBackendNotReady(signedIn, _openWebUiModel)).isNull();

        check(
          chatBackendNotReady(
            containerWith(reviewerMode: true),
            _openWebUiModel,
          ),
        ).isNull();
      },
    );

    test('Direct: a device connection needs no server; one through Open '
        'WebUI does; one whose connection is gone cannot answer', () {
      final device = DirectModelRegistry();
      check(
        chatBackendNotReady(
          containerWith(registry: device),
          _directModel(device, DirectModelSource.device),
        ),
      ).isNull();

      final server = DirectModelRegistry();
      check(
        chatBackendNotReady(
          containerWith(registry: server),
          _directModel(server, DirectModelSource.openWebUi),
        ),
      ).equals(ChatBackendNotReady.openWebUiSignedOut);

      final gone = _directModel(
        DirectModelRegistry(),
        DirectModelSource.device,
      );
      check(
        chatBackendNotReady(containerWith(api: _api(), auth: _signedIn), gone),
      ).equals(ChatBackendNotReady.modelUnavailable);
    });
  });

  test('why a connection was refused is said while it is asked again, and no '
      'more once it was changed', () async {
    for (final (what, changed) in [
      ('the same', _profile),
      (
        'another address',
        _profile.copyWith(baseUrl: 'https://other.example.test/v1'),
      ),
      ('another key', _profile.copyWith(apiKey: 'key-2')),
    ]) {
      final wanted = changed == _profile
          ? ChatBackendNotReady.tailscaleNotConnected
          : ChatBackendNotReady.modelUnavailable;
      final adapter = _Refused(
        const TailscaleRouteRefused(TailscaleRefusalReason.off, always: true),
      );
      final container = containerWith(
        extra: [
          directConnectionProfilesProvider.overrideWith(_OneProfile.new),
          directProviderAdapterRegistryProvider.overrideWithValue(
            DirectProviderAdapterRegistry([adapter]),
          ),
        ],
      );
      final gone = _directModel(DirectModelRegistry(), DirectModelSource.device);
      await container.read(directModelDiscoveryProvider.future);

      final hold = adapter.hold = Completer<void>();
      (container.read(directConnectionProfilesProvider.notifier) as _OneProfile)
          .change(changed);
      final asked = container
          .read(directModelDiscoveryProvider.notifier)
          .refresh();
      await pumpEventQueue();
      check(because: what, chatBackendNotReady(container, gone)).equals(wanted);

      hold.complete();
      await asked;
      check(because: '$what, answered', chatBackendNotReady(container, gone))
          .equals(ChatBackendNotReady.tailscaleNotConnected);
    }
  });

  test('a model whose connection is set to Always use Tailscale, which cannot '
      'reach it, is not said to be gone', () async {
    for (final (refusal, wanted) in [
      (
        const TailscaleRouteRefused(TailscaleRefusalReason.off, always: true),
        ChatBackendNotReady.tailscaleNotConnected,
      ),
      (
        const TailscaleRouteRefused(
          TailscaleRefusalReason.notInBuild,
          always: true,
        ),
        ChatBackendNotReady.tailscaleNotInBuild,
      ),
      (
        const TailscaleRouteRefused(
          TailscaleRefusalReason.noRoute,
          always: true,
        ),
        ChatBackendNotReady.tailscaleNoRoute,
      ),
      (
        const TailscaleRouteRefused(TailscaleRefusalReason.savedServersUnread),
        ChatBackendNotReady.savedServersUnread,
      ),
      // A tailnet address on Automatic keeps the usual words.
      (
        const TailscaleRouteRefused(TailscaleRefusalReason.off),
        ChatBackendNotReady.modelUnavailable,
      ),
    ]) {
      final container = containerWith(
        extra: [
          directConnectionProfilesProvider.overrideWith(_OneProfile.new),
          directProviderAdapterRegistryProvider.overrideWithValue(
            DirectProviderAdapterRegistry([_Refused(refusal)]),
          ),
        ],
      );
      // As it was before the connection was set to Always.
      final gone = _directModel(
        DirectModelRegistry(),
        DirectModelSource.device,
      );
      check(chatBackendNotReady(container, gone))
          .equals(ChatBackendNotReady.modelUnavailable);
      await container.read(directModelDiscoveryProvider.future);
      check(because: '$refusal', chatBackendNotReady(container, gone))
          .equals(wanted);
    }
  });

  // The phone wrote the question and an answer reading "Hermes is not
  // configured" into the chat; the desktop refused and wrote nothing.
  group('a turn whose backend is not ready writes nothing', () {
    late AppDatabase database;

    setUp(() => database = AppDatabase(NativeDatabase.memory()));
    tearDown(() => database.close());

    ProviderContainer composerHolding(Model? model) => containerWith(
      extra: [
        openWebUiDatabaseAccessProvider.overrideWith(_OpenDatabaseAccess.new),
        appDatabaseProvider.overrideWithValue(database),
        socketServiceProvider.overrideWithValue(null),
        selectedModelProvider.overrideWith(() => _Selected(model)),
      ],
    )..listen(chatMessagesProvider, (_, _) {});

    ProviderContainer unconfiguredHermes() =>
        composerHolding(hermesSyntheticModel());

    final question = ChatMessage(
      id: 'q1',
      role: 'user',
      content: 'Plan the week',
      timestamp: DateTime.utc(2026, 11, 2),
    );
    final answer = ChatMessage(
      id: 'a1',
      role: 'assistant',
      content: 'Monday: rest',
      timestamp: DateTime.utc(2026, 11, 2),
      metadata: const {'parentId': 'q1'},
    );

    test('a send', () async {
      final container = unconfiguredHermes();

      await check(durableSend(container, 'Plan the week', null))
          .throws<ChatBackendNotReadyException>(
            (it) => it
                .has((error) => error.reason, 'reason')
                .equals(ChatBackendNotReady.hermesNotConfigured),
          );
      check(container.read(chatMessagesProvider)).isEmpty();
      // A new chat's settings are free again once its send is refused.
      check(container.read(pendingOpenWebUiChatSettingsProvider.notifier).taken)
          .isFalse();
    });

    test('a regenerate', () async {
      final container = unconfiguredHermes();
      container.read(chatMessagesProvider.notifier).setMessages([
        question,
        answer,
      ]);

      await check(regenerateHistoricalMessageById(container, 'a1'))
          .throws<ChatBackendNotReadyException>();
      check(container.read(chatMessagesProvider))
          .deepEquals([question, answer]);
    });

    test('an edit', () async {
      final container = unconfiguredHermes();
      container.read(chatMessagesProvider.notifier).setMessages([
        question,
        answer,
      ]);

      await check(
        resendEditedUserMessage(
          container,
          messageId: 'q1',
          newText: 'Plan the month',
        ),
      ).throws<ChatBackendNotReadyException>();
      check(container.read(chatMessagesProvider))
          .deepEquals([question, answer]);
    });

    // The edit used to cut the transcript first and fail on the model after.
    test('an edit on a model whose connection was removed', () async {
      final container = composerHolding(
        _directModel(DirectModelRegistry(), DirectModelSource.device),
      );
      container.read(chatMessagesProvider.notifier).setMessages([
        question,
        answer,
      ]);

      await check(
        resendEditedUserMessage(
          container,
          messageId: 'q1',
          newText: 'Plan the month',
        ),
      ).throws<ChatBackendNotReadyException>(
        (it) => it
            .has((error) => error.reason, 'reason')
            .equals(ChatBackendNotReady.modelUnavailable),
      );
      check(container.read(chatMessagesProvider))
          .deepEquals([question, answer]);
    });
  });

  // A Compare Models answer regenerates on its own column's model, a model
  // of the chat's server, whatever the composer holds.
  group('a comparison column is asked of its chat\'s server', () {
    final question = ChatMessage(
      id: 'q1',
      role: 'user',
      content: 'Name a river',
      timestamp: DateTime.utc(2026, 11, 2),
      metadata: const {
        'models': ['model-a', 'model-b'],
      },
    );
    final answer = ChatMessage(
      id: 'a1',
      role: 'assistant',
      content: 'The Tay',
      model: 'model-a',
      timestamp: DateTime.utc(2026, 11, 2),
      metadata: const {'parentId': 'q1'},
    );

    ProviderContainer comparison({
      required bool signedIn,
      List<ChatMessage>? transcript,
    }) {
      final shown = transcript ?? [question, answer];
      final chat = withChatStorageProvenance(
        _chat('chat-1', messages: shown),
        ChatStorageKind.openWebUi,
      );
      final container = containerWith(
        api: signedIn ? _api() : null,
        extra: [
          isAuthenticatedProvider2.overrideWithValue(signedIn),
          activeConversationProvider.overrideWith(() => _Active(chat)),
          chatMessagesProvider.overrideWith(() => _Transcript(shown)),
          socketServiceProvider.overrideWithValue(null),
          // Not set up: a send from the composer would be refused.
          selectedModelProvider.overrideWith(
            () => _Selected(hermesSyntheticModel()),
          ),
        ],
      )..listen(chatMessagesProvider, (_, _) {});
      return container;
    }

    test('an unconfigured Hermes in the composer does not refuse it', () async {
      final container = comparison(signedIn: true);
      // A regeneration waits for it before it asks.
      await container.read(chatConnectionNotesProvider.future);
      final chat = container.read(activeConversationProvider);
      final model = regenerationModelFor(
        container,
        question: question,
        turn: TurnModel.chosenNow(container, chat),
        answer: answer,
      );
      check(model).isNotNull().has((it) => it.id, 'id').equals('model-a');
      check(chatBackendNotReady(container, model!, conversation: chat))
          .isNull();
    });

    // As the regenerate itself would find it (no Direct model by its id
    // alone), before anything is archived or cut.
    test('a column whose Direct model is gone is refused', () async {
      final gone = DirectModelId.encode('removed-connection', 'river-model');
      final shown = [
        question.copyWith(
          metadata: {
            'models': [gone, 'model-b'],
          },
        ),
        answer.copyWith(model: gone),
      ];
      final container = comparison(signedIn: true, transcript: shown);

      await check(regenerateHistoricalMessageById(container, 'a1'))
          .throws<ChatBackendNotReadyException>(
            (it) => it
                .has((error) => error.reason, 'reason')
                .equals(ChatBackendNotReady.modelUnavailable),
          );
      check(container.read(chatMessagesProvider)).deepEquals(shown);
    });

    test('a signed-out server does', () async {
      final container = comparison(signedIn: false);
      await check(regenerateHistoricalMessageById(container, 'a1'))
          .throws<ChatBackendNotReadyException>(
            (it) => it
                .has((error) => error.reason, 'reason')
                .equals(ChatBackendNotReady.openWebUiSignedOut),
          );
      check(container.read(chatMessagesProvider))
          .deepEquals([question, answer]);
    });
  });

  void attach(ProviderContainer container) => container
      .read(contextAttachmentsProvider.notifier)
      .addWeb(displayName: 'Tides', content: 'Ebb at six.', url: '');

  // A sign-in clears what another account may have left before it opens the
  // account's store. The models can be there first.
  group('a message sent before the account\'s store is open', () {
    late AppDatabase store;

    setUp(() => store = AppDatabase(NativeDatabase.memory()));
    tearDown(() => store.close());

    Future<ProviderContainer> signingIn({
      Model model = _openWebUiModel,
      DirectModelRegistry? registry,
      DirectHistoryPolicy policy = DirectHistoryPolicy.syncWithOpenWebUI,
    }) async {
      final container = containerWith(
        apiOverride: apiServiceProvider.overrideWith(
          (ref) => ref.watch(_clientProvider),
        ),
        auth: _signedIn,
        registry: registry,
        hermes: _apiKeyHermes,
        hermesService: _hermesService(),
        libreChat: _libreChatSession(),
        extra: [
          openWebUiDatabaseAccessProvider.overrideWith(_OpenDatabaseAccess.new),
          openWebUiAccountStorageIsolationProvider.overrideWith(_Isolation.new),
          appDatabaseProvider.overrideWith((ref) => ref.watch(_storeProvider)),
          directHistoryPolicyProvider.overrideWithBuild((_, _) => policy),
          activeServerProvider.overrideWith((ref) async => _api().serverConfig),
          socketServiceProvider.overrideWithValue(null),
          selectedModelProvider.overrideWith(() => _Selected(model)),
          temporaryChatEnforcedProvider.overrideWith(
            (ref) => ref.watch(_enforcedProvider),
          ),
          syncEngineProvider.overrideWith(_NoDrainSync.new),
        ],
      );
      await container.read(authStateManagerProvider.future);
      container
        ..read(openWebUiAuthSessionEpochProvider)
        ..read(openWebUiAccountStorageIsolationProvider)
        // As the composer does: unheard, the switch falls back.
        ..listen(temporaryChatEnabledProvider, (_, _) {})
        ..listen(chatMessagesProvider, (_, _) {});
      await pumpEventQueue();
      return container;
    }

    // Access is open already, as when the account's database is reopened and
    // what closed it is not done yet.
    void opens(ProviderContainer container) =>
        container.read(_storeProvider.notifier).open(store);

    /// The store is the server's, as a sign-in has it: without that nothing
    /// is sent.
    Future<void> certify(ProviderContainer container) async {
      await container.read(activeServerProvider.future);
      container
          .read(openWebUiCertifiedDatabaseServerProvider.notifier)
          .set('server');
    }

    test('goes into it once it is open, to the model it was sent to', () async {
      final container = await signingIn();
      final owner = captureChatSendOwner(container);
      final sent = durableSend(container, 'Any herons?', null);
      await pumpEventQueue();
      check(container.read(chatMessagesProvider)).isEmpty();

      const other = Model(id: 'other-model', name: 'Other model');
      container.read(selectedModelProvider.notifier).set(other);
      opens(container);
      check(chatSendOwnerIsCurrent(container, owner)).isTrue();
      await sent;
      final ops = await store.select(store.outboxOps).get();
      final asked = ops.singleWhere((op) => op.kind == 'requestCompletion');
      check(asked.payload).contains(_openWebUiModel.id);
      check(asked.payload).not((it) => it.contains(other.id));
      check(container.read(selectedModelProvider)).equals(other);
    });

    test('goes into it, though new chats have got a folder by then', () async {
      final container = await signingIn();
      final sent = durableSend(container, 'Any herons?', null);
      await pumpEventQueue();
      // As the account's folders are read: the message box stays where it is.
      container.read(pendingFolderIdProvider.notifier).fileIn('folder-1');
      opens(container);
      await sent;
      check(await store.select(store.outboxOps).get()).isNotEmpty();
    });

    for (final (what, change) in <(String, void Function(ProviderContainer))>[
      (
        'the account\'s address changes',
        (c) => c.read(_clientProvider.notifier).readdress(),
      ),
      (
        'a folder is opened',
        (c) => c.read(pendingFolderIdProvider.notifier).set('folder-1'),
      ),
      (
        'another chat is opened',
        (c) => c
            .read(activeConversationProvider.notifier)
            .set(_nativeHermesChat()),
      ),
      ('a page is attached', attach),
      ('New Chat is pressed', clearSelectedFiltersForConversationBoundary),
    ]) {
      test('goes nowhere when $what meanwhile', () async {
        final container = await signingIn();
        attach(container);
        final sent = durableSend(container, 'Any herons?', null);
        final refused = check(sent).throws<ChatSendNotSent>();
        await pumpEventQueue();
        change(container);
        final attached = container.read(contextAttachmentsProvider);
        opens(container);
        await refused;
        check(await store.select(store.outboxOps).get()).isEmpty();
        check(container.read(contextAttachmentsProvider)).equals(attached);
      });
    }

    // Every way in but the page's own, which has its tests there.
    for (final (what, wait) in <(
      String,
      Future<void>? Function(ProviderContainer),
    )>[
      // In an open chat: over New Chat it takes nothing of the draft there.
      (
        'a spoken turn',
        (c) {
          c.read(activeConversationProvider.notifier).set(_chat('open-chat'));
          return c.read(chatVoiceSendProvider)(c, 'Hi');
        },
      ),
      (
        'an edit sent again',
        (c) {
          c.read(chatMessagesProvider.notifier).setMessages([
            ChatMessage(
              id: 'q1',
              role: 'user',
              content: 'Any herons?',
              timestamp: DateTime(2026),
            ),
          ]);
          return resendEditedUserMessage(
            c,
            messageId: 'q1',
            newText: 'Any egrets?',
          );
        },
      ),
    ]) {
      test('$what goes nowhere when a page is attached meanwhile', () async {
        final container = await signingIn();
        final refused = check(wait(container)!).throws<ChatSendNotSent>();
        await pumpEventQueue();
        attach(container);
        opens(container);
        await refused;
        check(await store.select(store.outboxOps).get()).isEmpty();
        check(container.read(contextAttachmentsProvider)).length.equals(1);
      });
    }

    for (final temporary in [true, false]) {
      test('is ${temporary ? 'not kept' : 'kept'} as it was asked for, however '
          'Temporary is switched meanwhile', () async {
        final container = await signingIn();
        await certify(container);
        final toggle = container.read(temporaryChatEnabledProvider.notifier);
        toggle.set(temporary);
        final sent = durableSend(container, 'Any herons?', null);
        await pumpEventQueue();
        toggle.set(!temporary);
        opens(container);
        await sent;
        check(await store.select(store.chats).get())
            .length
            .equals(temporary ? 0 : 1);
      });
    }

    test('is not kept once the server is found to keep no chat', () async {
      final container = await signingIn();
      await certify(container);
      final sent = durableSend(
        container,
        'Any herons?',
        null,
        onAdmissionCommitted: (_) {},
      );
      await pumpEventQueue();
      container.read(_enforcedProvider.notifier).enforce();
      opens(container);
      await sent;
      check(await store.select(store.chats).get()).isEmpty();
      check(await store.select(store.outboxOps).get()).isEmpty();
    });

    test('asked for as a temporary one needs no store, though Temporary is off '
        'by then', () async {
      final container = await signingIn();
      await certify(container);
      final toggle = container.read(temporaryChatEnabledProvider.notifier);
      toggle.set(true);
      final asked = captureChatSendOwner(container);
      toggle.set(false);
      // The store is never opened.
      await durableSend(container, 'Any herons?', null, askedBy: asked);
      check(container.read(chatMessagesProvider)).length.equals(2);
      check(isUnstoredChat(container.read(activeConversationProvider)))
          .isTrue();
    });

    for (final during in [false, true]) {
      test('is refused when opening it throws'
          '${during ? ' during the wait' : ''}', () async {
        final container = await signingIn();
        void fail() => container.read(_storeProvider.notifier).fail();
        if (!during) fail();
        final refused = check(durableSend(container, 'Any herons?', null))
            .throws<ChatBackendNotReadyException>();
        await pumpEventQueue();
        if (during) fail();
        await refused;
        check(container.read(chatMessagesProvider)).isEmpty();
      });
    }

    test('is refused when it cannot be opened', () async {
      final container = await signingIn();
      final refused = check(durableSend(container, 'Any herons?', null))
          .throws<ChatBackendNotReadyException>(
            (it) => it
                .has((e) => e.reason, 'reason')
                .equals(ChatBackendNotReady.openWebUiSignedOut),
          );
      container.read(openWebUiDatabaseAccessProvider.notifier).close();
      await refused;
      check(container.read(chatMessagesProvider)).isEmpty();
      check(container.read(activeConversationProvider)).isNull();
    });

    test(
      'is not sent when it takes too long to open, and nobody is told to '
      'sign in',
      () => onFakeTime(() async {
        final container = await signingIn();
        final refused = check(durableSend(container, 'Any herons?', null))
            .throws<ChatSendNotSent>();
        await Future<void>.delayed(const Duration(minutes: 1));
        await refused;
        check(container.read(chatMessagesProvider)).isEmpty();
      }),
    );

    test('waits only where its chat needs it', () async {
      final registry = DirectModelRegistry();
      final device = _directModel(registry, DirectModelSource.device);
      Future<bool> asked(
        Model model, {
        DirectHistoryPolicy policy = DirectHistoryPolicy.syncWithOpenWebUI,
        bool app = false,
        bool? temporary,
        bool certified = false,
        Conversation? open,
      }) async {
        final container = await signingIn(
          model: model,
          registry: registry,
          policy: policy,
        );
        await container.read(activeServerProvider.future);
        container.read(temporaryChatEnabledProvider.notifier).set(app);
        if (certified) {
          container
              .read(openWebUiCertifiedDatabaseServerProvider.notifier)
              .set('server');
        }
        final wait = accountStoreForTurn(
          container,
          model,
          conversation: open,
          temporary: temporary,
        );
        opens(container);
        await wait;
        return wait != null;
      }

      const chat = _openWebUiModel;
      check(await asked(chat)).isTrue();
      check(await asked(chat, certified: true)).isTrue();
      check(await asked(device)).isTrue();
      check(await asked(device, policy: DirectHistoryPolicy.localOnly))
          .isFalse();
      check(await asked(_libreChatModel)).isFalse();
      // A temporary one needs no store, only the account to be certified, and
      // goes by its request before the app's switch.
      check(await asked(chat, app: true)).isTrue();
      check(await asked(chat, app: true, certified: true)).isFalse();
      check(await asked(chat, temporary: true, certified: true)).isFalse();
      check(await asked(chat, app: true, temporary: false, certified: true))
          .isTrue();
      check(await asked(device, temporary: true)).isFalse();
      // An open chat goes by the store it is kept in: one its server has not
      // made yet has a temporary chat's id.
      final unsent = _chat('local:0b6f2c1e-6a53-4f0e-8f55-3c1f6f1f7f10');
      check(await asked(chat, open: unsent, certified: true)).isFalse();
      check(
        await asked(
          chat,
          open: withChatStorageProvenance(unsent, ChatStorageKind.openWebUi),
          certified: true,
        ),
      ).isTrue();
    });
  });

  // A Hermes turn first waits for the saved Hermes secrets. A chat opened
  // meanwhile is not the one the turn was asked for.
  group('a chat opened while the Hermes secrets load', () {
    late AppDatabase database;

    setUp(() => database = AppDatabase(NativeDatabase.memory()));
    tearDown(() => database.close());

    final question = ChatMessage(
      id: 'q1',
      role: 'user',
      content: 'Plan the week',
      timestamp: DateTime.utc(2026, 11, 2),
    );
    final answer = ChatMessage(
      id: 'a1',
      role: 'assistant',
      content: 'Monday: rest',
      timestamp: DateTime.utc(2026, 11, 2),
      metadata: const {'parentId': 'q1'},
    );
    // Another chat whose rows happen to carry the same ids.
    final other = <ChatMessage>[
      question.copyWith(content: 'Plan the garden'),
      answer.copyWith(content: 'Beans first'),
    ];

    ({ProviderContainer container, Completer<void> hydration}) loading() {
      final hydration = Completer<void>();
      final container = containerWith(
        hermes: _apiKeyHermes,
        hermesService: _hermesService(),
        hermesHydration: hydration,
        extra: [
          openWebUiDatabaseAccessProvider.overrideWith(_OpenDatabaseAccess.new),
          appDatabaseProvider.overrideWithValue(database),
          socketServiceProvider.overrideWithValue(null),
          selectedModelProvider.overrideWith(
            () => _Selected(hermesSyntheticModel()),
          ),
          openWebUiChatSettingsAccessProvider.overrideWith(
            (ref) async => OpenWebUiChatSettingsAccess.all,
          ),
          syncEngineProvider.overrideWith(_NoDrainSync.new),
        ],
      )..listen(chatMessagesProvider, (_, _) {});
      container.read(chatMessagesProvider.notifier).setMessages([
        question,
        answer,
      ]);
      return (container: container, hydration: hydration);
    }

    void openOther(ProviderContainer container) {
      container
          .read(activeConversationProvider.notifier)
          .set(
            Conversation(
              id: 'chat-other',
              title: 'Garden',
              createdAt: DateTime.utc(2026, 11, 3),
              updatedAt: DateTime.utc(2026, 11, 3),
              messages: other,
            ),
          );
      container.read(chatMessagesProvider.notifier).setMessages(other);
    }

    test('a send goes nowhere', () async {
      final (:container, :hydration) = loading();
      final pending = container.read(
        pendingOpenWebUiChatSettingsProvider.notifier,
      );
      final sending = durableSend(container, 'Plan the month', null);
      // It took the new chat's settings as it began: a change to them now
      // would not reach it, so it is refused and nothing is kept.
      check(pending.taken).isTrue();
      await check(
        saveOpenWebUiChatSettings(
          container,
          conversation: null,
          set: <String, dynamic>{'seed': 4},
        ),
      ).throws<OpenWebUiChatSettingsException>(
        (it) => it
            .has((error) => error.reason, 'reason')
            .equals(OpenWebUiChatSettingsFailure.ownerChanged),
      );
      check(container.read(pendingOpenWebUiChatSettingsProvider)).isEmpty();
      // The chat that opens instead lets them go, and takes a save.
      openOther(container);
      check(pending.taken).isFalse();
      await database
          .into(database.chats)
          .insert(
            ChatsCompanion.insert(
              id: 'chat-other',
              title: 'Garden',
              createdAt: 1,
              updatedAt: 1,
              bodySynced: const Value(true),
            ),
          );
      check(
        await saveOpenWebUiChatSettings(
          container,
          conversation: container.read(activeConversationProvider),
          set: <String, dynamic>{'seed': 4},
        ),
      ).deepEquals(<String, dynamic>{'seed': 4});
      check(await database.chatsDao.getChatParams('chat-other'))
          .isNotNull()
          .deepEquals(<String, dynamic>{'seed': 4});
      hydration.complete();

      await check(sending).throws<StateError>();
      check(container.read(chatMessagesProvider)).deepEquals(other);
    });

    test('a new chat\'s first send holds its settings as taken while it '
        'waits, and lets them go however it ends', () async {
      PendingOpenWebUiChatSettings pending(ProviderContainer container) =>
          container.read(pendingOpenWebUiChatSettingsProvider.notifier);

      // It goes on once its wait ends.
      var (:container, :hydration) = loading();
      final sending = durableSend(container, 'Plan the month', null);
      check(pending(container).taken).isTrue();
      hydration.complete();
      await sending;
      check(pending(container).taken).isFalse();

      // The account changes while it waits.
      (:container, :hydration) = loading();
      final signedOut = durableSend(container, 'Plan the month', null);
      check(pending(container).taken).isTrue();
      container.invalidate(openWebUiAuthSessionEpochProvider);
      check(pending(container).taken).isFalse();
      hydration.complete();
      await check(signedOut).throws<Object>();
      check(pending(container).taken).isFalse();
    });

    test('a regenerate leaves the other chat alone', () async {
      final (:container, :hydration) = loading();
      final regenerating = regenerateHistoricalMessageById(container, 'a1');
      openOther(container);
      hydration.complete();

      await regenerating;
      check(container.read(chatMessagesProvider)).deepEquals(other);
    });

    // Neither takes a page attached meanwhile, so it gets as far as Hermes.
    test('a regenerate that gives up, as the Hermes connection changes, shows '
        'the chat as it was', () async {
      final (:container, :hydration) = loading();
      final later = ChatMessage(
        id: 'q2',
        role: 'user',
        content: 'And the month?',
        timestamp: DateTime.utc(2026, 11, 2),
      );
      container.read(chatMessagesProvider.notifier).setMessages([
        question,
        answer,
        later,
      ]);
      var asked = false;
      container.read(hermesConfigProvider.notifier) as _Hermes
        ..changing = true
        ..onRefused = () => asked = true;

      final regenerating = regenerateHistoricalMessageById(container, 'a1');
      attach(container);
      hydration.complete();
      await regenerating;
      check(asked).isTrue();
      check(container.read(contextAttachmentsProvider)).length.equals(1);
      check(container.read(chatMessagesProvider))
          .deepEquals([question, answer, later]);
    });

    test('an edit of a Hermes chat that gives up as well shows the chat as it '
        'was, and says so', () async {
      final (:container, :hydration) = loading();
      container
          .read(activeConversationProvider.notifier)
          .set(_nativeHermesChat());
      container.read(chatMessagesProvider.notifier).setMessages([
        question,
        answer,
      ]);
      var asked = false;
      container.read(hermesConfigProvider.notifier) as _Hermes
        ..changing = true
        ..onRefused = () => asked = true;

      final editing = check(
        resendEditedUserMessage(
          container,
          messageId: 'q1',
          newText: 'Plan the month',
        ),
      ).throws<StateError>();
      attach(container);
      hydration.complete();
      await editing;
      check(asked).isTrue();
      check(container.read(chatMessagesProvider))
          .deepEquals([question, answer]);
    });

    // One page attached before the edit, one while it waits where it does.
    // Nothing here answers, so each edit ends in an error of its backend's own.
    for (final (what, storage, model) in <(
      String,
      ChatStorageKind,
      Model Function(DirectModelRegistry),
    )>[
      ('LibreChat', ChatStorageKind.libreChat, (_) => _libreChatModel),
      (
        'a Hermes model',
        ChatStorageKind.openWebUi,
        (_) => hermesSyntheticModel(),
      ),
      (
        'a Direct connection of the device',
        ChatStorageKind.directLocal,
        (registry) => _directModel(registry, DirectModelSource.device),
      ),
    ]) {
      test('an edit answered by $what, which takes no pages, is not refused '
          'for one, and leaves it attached', () async {
        final hydration = Completer<void>();
        final registry = DirectModelRegistry();
        final picked = model(registry);
        final container = containerWith(
          hermes: _apiKeyHermes,
          hermesService: _hermesService(),
          hermesHydration: hydration,
          libreChat: _libreChatSession(),
          registry: registry,
          extra: [
            openWebUiDatabaseAccessProvider.overrideWith(
              _OpenDatabaseAccess.new,
            ),
            appDatabaseProvider.overrideWithValue(database),
            socketServiceProvider.overrideWithValue(null),
            libreChatStreamClientProvider.overrideWithValue(null),
            directConnectionProfilesProvider.overrideWithBuild((_, _) async {
              await hydration.future;
              return [_profile];
            }),
            directProviderAdapterRegistryProvider.overrideWithValue(
              DirectProviderAdapterRegistry(const []),
            ),
            selectedModelProvider.overrideWith(() => _Selected(picked)),
            syncEngineProvider.overrideWith(_NoDrainSync.new),
          ],
        )..listen(chatMessagesProvider, (_, _) {});
        container
            .read(activeConversationProvider.notifier)
            .set(
              withChatStorageProvenance(
                Conversation(
                  id: 'chat-week',
                  title: 'Week',
                  createdAt: DateTime.utc(2026, 11, 2),
                  updatedAt: DateTime.utc(2026, 11, 2),
                  messages: [question, answer],
                ),
                storage,
              ),
            );
        container.read(chatMessagesProvider.notifier).setMessages([
          question,
          answer,
        ]);
        (container.read(hermesConfigProvider.notifier) as _Hermes).changing =
            true;
        attach(container);
        Object? refused;
        final editing = resendEditedUserMessage(
          container,
          messageId: 'q1',
          newText: 'Plan the month',
        ).then<void>((_) {}, onError: (Object error) => refused = error);
        attach(container);
        hydration.complete();
        await editing;

        check(refused).isNotNull()
          ..not((it) => it.isA<ChatSendNotSent>())
          ..not((it) => it.isA<ChatContextNotTakenException>());
        check(container.read(contextAttachmentsProvider)).length.equals(2);
      });
    }

    // Its send ends without an error, as the replays above do.
    for (final (name, id) in [
      ('', 'chat-mixed'),
      (', also when the chat gets its server id meanwhile', 'local:mixed'),
    ]) {
      test('an edit in a chat Hermes only answers in, that gives up as well, '
          'shows the chat as it was, and says so$name', () async {
        final (:container, :hydration) = loading();
        final open = container.read(activeConversationProvider.notifier);
        open.set(
          withChatStorageProvenance(
            Conversation(
              id: id,
              title: 'Week',
              createdAt: DateTime.utc(2026, 11, 2),
              updatedAt: DateTime.utc(2026, 11, 2),
              messages: [question, answer],
            ),
            ChatStorageKind.openWebUi,
          ),
        );
        container.read(chatMessagesProvider.notifier).setMessages([
          question,
          answer,
        ]);
        final atRefusal = <List<ChatMessage>>[];
        container.read(hermesConfigProvider.notifier) as _Hermes
          ..changing = true
          ..onRefused = () {
            atRefusal.add(container.read(chatMessagesProvider));
            open.remapIdInPlace(fromId: 'local:mixed', toId: 'chat-mixed');
          };
        hydration.complete();

        await check(
          resendEditedUserMessage(
            container,
            messageId: 'q1',
            newText: 'Plan the month',
          ),
        ).throws<StateError>();
        // The id changed once the edit had cut the chat.
        check(atRefusal.single).isEmpty();
        check(container.read(activeConversationProvider)?.id)
            .equals('chat-mixed');
        check(container.read(chatMessagesProvider))
            .deepEquals([question, answer]);
      });
    }

    test('an edit leaves the other chat alone', () async {
      final (:container, :hydration) = loading();
      final editing = resendEditedUserMessage(
        container,
        messageId: 'q1',
        newText: 'Plan the month',
      );
      openOther(container);
      hydration.complete();

      await check(editing).throws<StateError>();
      check(container.read(chatMessagesProvider)).deepEquals(other);
    });

    test('an edit whose view closed meanwhile sends nothing', () async {
      final (:container, :hydration) = loading();
      var open = true;
      final editing = resendEditedUserMessage(
        container,
        messageId: 'q1',
        newText: 'Plan the month',
        isStillCurrent: () => open,
      );
      open = false;
      container.dispose();
      hydration.complete();

      await check(editing).throws<ChatViewClosedException>();
    });
  });
}
