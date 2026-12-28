import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/api_auth_interceptor.dart';
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/attached_files_provider.dart';
import 'package:conduit_core/features/chat/providers/chat_model_choice.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/services/chat_backend_readiness.dart';
import 'package:conduit_core/features/chat/services/historical_message_regeneration.dart';
import 'package:conduit_core/features/chat/voice_call/voice_call_eligibility.dart';
import 'package:conduit_core/features/direct_connections/direct_connections.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/settings_pages/chat_model_settings_pages.dart';
import 'package:conduit_core/features/settings_pages/models/settings_page.dart';
import 'package:conduit_core/features/terminal/models/terminal_models.dart';
import 'package:conduit_core/features/terminal/providers/terminal_providers.dart';
import 'package:conduit_core/features/tools/providers/tools_providers.dart'
    show selectedTerminalIdProvider, ToolsList, toolsListProvider;
import 'package:conduit_core/features/terminal/services/terminal_service.dart';
import 'package:conduit_core/models/chat_comparison.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/tool.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/providers/chat_picks_session.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/media_upload.dart';
import 'package:conduit_core/services/optimized_storage_service.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/testing/openwebui_storage_overrides.dart';
import 'package:conduit_core/voice/voice_session.dart' show VoiceCallRefusal;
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
const _chatModel = Model(id: 'chat-model', name: 'The chat\'s');
const _picked = Model(id: 'picked', name: 'Picked');
const _hidden = Model(
  id: 'hidden-model',
  name: 'Hidden',
  metadata: {'hidden': true},
);

final class _Storage implements OptimizedStorageService {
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

  /// The server's models, those hidden from the picker, and what their answer waits for.
  static List<Model> visible = const [_accountDefault, _chatModel, _picked];
  static List<Model> hidden = const [_hidden];
  static Completer<void>? hiddenHeld;
  static int hiddenAsked = 0;

  /// What each question for a terminal's coding agents waits for, in order.
  static List<Completer<List<Model>>> agentsAsked = [];

  @override
  Future<List<Model>> getTerminalAgentModels({
    required String terminalId,
    String? chatId,
    String? cwd,
    String? terminalName,
    bool forAutomation = false,
    String? automationId,
    ApiAuthSnapshot? authSnapshot,
  }) {
    final asked = Completer<List<Model>>();
    agentsAsked.add(asked);
    return asked.future;
  }

  @override
  Future<List<Model>> getModels({
    bool includeHidden = false,
    ApiAuthSnapshot? authSnapshot,
  }) async {
    if (includeHidden) {
      hiddenAsked++;
      await hiddenHeld?.future;
    }
    return [...visible, if (includeHidden) ...hidden];
  }
}

/// The server's own terminals: none.
final class _NoTerminals implements TerminalService {
  @override
  Future<List<TerminalServerInfo>> getSystemTerminalServers() async => const [];

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError(invocation.memberName.toString());
}

/// The model list, which arrives and changes when the test says.
final class _Models extends Models {
  _Models(this.first);
  final Future<List<Model>> first;

  @override
  Future<List<Model>> build() => first;

  /// Set where a test needs the server to have given its list.
  bool answered = false;

  @override
  bool get openWebUiHasAnswered => answered || super.openWebUiHasAnswered;

  void show(List<Model> models) => state = AsyncData(models);
}

final class _Saves extends ChatModelSaveQueue {
  final asked = <String>[];

  @override
  Future<void> save(String chatId, List<String> models) async =>
      asked.add('$chatId ${models.join(' ')}');
}

final class _OpenChat extends ActiveConversationNotifier {
  @override
  Conversation? build() => null;
}

final class _Settings extends AppSettingsNotifier {
  @override
  AppSettings build() => AppSettings(defaultModel: _accountDefault.id);

  void change(String id) => state = state.copyWith(defaultModel: id);

  /// Kept off device storage.
  @override
  Future<void> setDefaultModel(String? modelId) async =>
      state = state.copyWith(defaultModel: modelId);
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

final class _Discovery extends DirectModelDiscoveryController {
  _Discovery(this.models);
  final List<Model> models;

  @override
  Future<DirectModelDiscoveryState> build() async =>
      DirectModelDiscoveryState(models: models);

  void again() => state = AsyncData(DirectModelDiscoveryState(models: models));
}

Conversation _chat(
  String? model, {
  String id = 'saved',
  ChatStorageKind storage = ChatStorageKind.openWebUi,
}) => withChatStorageProvenance(
  Conversation(
    id: id,
    title: 'Saved',
    createdAt: DateTime.utc(2026),
    updatedAt: DateTime.utc(2026),
    model: model,
  ),
  storage,
);

final class _Tools extends ToolsList {
  int reads = 0;

  @override
  Future<List<Tool>> build() async => const [];

  @override
  Future<bool> refresh() async {
    reads++;
    return true;
  }
}

const _agent = Model(id: 'agent:t1:codex:gpt', name: 'Codex');

void main() {
  const listed = [_accountDefault, _chatModel, _picked];

  /// An app signed in to an Open WebUI account whose default is another
  /// model than the chat's, with the default resolver kept alive as the app
  /// keeps it.
  Future<
    ({ProviderContainer container, Completer<List<Model>> list, _Models models})
  >
  signedIn({List<Override> overrides = const []}) async {
    _Api.visible = listed;
    _Api.hidden = const [_hidden];
    _Api.hiddenHeld = null;
    final workers = WorkerManager();
    final api = _Api(workers);
    final list = Completer<List<Model>>();
    final models = _Models(list.future);
    final container = ProviderContainer(
      overrides: [
        reviewerModeProvider.overrideWithValue(false),
        preferredBackendProvider.overrideWith(
          () => _Preferred(PreferredBackend.owui),
        ),
        isAuthenticatedProvider2.overrideWithValue(true),
        isAuthLoadingProvider2.overrideWithValue(false),
        authStatusProvider.overrideWithValue(AuthStatus.authenticated),
        authTokenProvider3.overrideWithValue('token'),
        activeServerProvider.overrideWith((ref) async => _server),
        apiServiceProvider.overrideWithValue(api),
        socketServiceProvider.overrideWithValue(null),
        appSettingsProvider.overrideWith(_Settings.new),
        optimizedStorageServiceProvider.overrideWithValue(_Storage()),
        ...openWebUiStorageOpenOverrides(),
        activeConversationProvider.overrideWith(_OpenChat.new),
        modelsProvider.overrideWith(() => models),
        hermesConfigProvider.overrideWith(_Hermes.new),
        directModelDiscoveryProvider.overrideWith(() => _Discovery(const [])),
        ...overrides,
      ],
    );
    addTearDown(() {
      container.dispose();
      api.dispose();
      workers.dispose();
    });
    await container.read(activeServerProvider.future);
    container
        .read(openWebUiCertifiedDatabaseServerProvider.notifier)
        .set(_server.id);
    container
      ..listen(chatMessagesProvider, (_, _) {})
      ..listen(defaultModelProvider, (_, _) {})
      ..listen(defaultModelSettingSelectionProvider, (_, _) {});
    return (container: container, list: list, models: models);
  }

  void open(ProviderContainer container, Conversation chat) =>
      container.read(activeConversationProvider.notifier).set(chat);

  String? selected(ProviderContainer container) =>
      container.read(selectedModelProvider)?.id;

  // The answer of a new chat's first message can be on its way for a while, and
  // the chat gets its id meanwhile.
  for (final early in [true, false]) {
    test('a model picked in a list that was opened ${early ? 'before' : 'after'} '
        'the first message made the chat is the chat\'s', () async {
      final (:container, :list, models: _) = await signedIn();
      list.complete(listed);
      await container.read(modelsProvider.future);
      container.listen(chatMessagesProvider, (_, _) {});
      final chats = container.read(activeConversationProvider.notifier);
      final turn = [
        for (final role in ['user', 'assistant'])
          ChatMessage(
            id: role,
            role: role,
            content: 'Any herons?',
            timestamp: DateTime(2026),
          ),
      ];

      late ChatSendOwner target;
      if (early) target = captureChatModelPickTarget(container);
      container.read(chatMessagesProvider.notifier).addMessages(turn);
      Conversation chat(String id, List<ChatMessage> messages) => Conversation(
        id: id,
        title: 'Herons',
        createdAt: DateTime(2026),
        updatedAt: DateTime(2026),
        model: _accountDefault.id,
        messages: messages,
      );
      chats.set(chat('local:new', turn));
      if (!early) target = captureChatModelPickTarget(container);
      chats.remapIdInPlace(fromId: 'local:new', toId: 'chat-new');

      check(applyChatModelPick(container, _picked, target: target)).isTrue();
      check(container.read(selectedModelProvider)?.id).equals(_picked.id);

      // Not another chat's, nor another new one's.
      clearSelectedFiltersForConversationBoundary(container);
      chats.set(chat('chat-other', const []));
      check(applyChatModelPick(container, _chatModel, target: target))
          .isFalse();
      chats.clear();
      check(applyChatModelPick(container, _chatModel, target: target))
          .isFalse();
    });
  }

  // Until its server has the chat there is nothing to save the pick to.
  for (final (moment, picked) in [
    ('before its chat was made', true),
    ('before its chat had an id', true),
    ('never', false),
  ]) {
    test('a model picked in a new chat $moment is saved to the chat once it has '
        'an id', () async {
      final saves = _Saves();
      final (:container, :list, models: _) = await signedIn(
        overrides: [chatModelSaveQueueProvider.overrideWith(() => saves)],
      );
      list.complete(listed);
      await container.read(modelsProvider.future);
      container.listen(chatMessagesProvider, (_, _) {});
      final chats = container.read(activeConversationProvider.notifier);
      void pick() => applyChatModelPick(
        container,
        _picked,
        target: captureChatModelPickTarget(container),
      );
      final question = ChatMessage(
        id: 'question',
        role: 'user',
        content: 'Any herons?',
        timestamp: DateTime(2026),
      );
      container.read(chatMessagesProvider.notifier).addMessages([question]);
      if (moment.endsWith('made')) pick();
      chats.set(
        Conversation(
          id: 'local:new',
          title: 'Herons',
          createdAt: DateTime(2026),
          updatedAt: DateTime(2026),
          model: _accountDefault.id,
          messages: [question],
        ),
      );
      if (moment.endsWith('an id')) pick();
      check(saves.asked).isEmpty();
      chats.remapIdInPlace(fromId: 'local:new', toId: 'chat-new');
      await pumpEventQueue();
      check(saves.asked).deepEquals([if (picked) 'chat-new ${_picked.id}']);
    });
  }

  test('a turn does not go to a model hidden from the picker once the server '
      'has it no more', () async {
    final app = await signedIn();
    app.list.complete(listed);
    await app.container.read(modelsProvider.future);
    final chat = _chat(_hidden.id);
    open(app.container, chat);
    TurnModel asked() => TurnModel.chosenNow(app.container, chat);
    Future<Model?> found(TurnModel turn) async => await turn.find(
      app.container,
      askedAs: captureChatMutationOwner(app.container, chat),
    );
    final turn = asked();
    check((await found(turn))?.id).equals(_hidden.id);

    _Api.hidden = const [];
    app.models.show([...listed]);
    await check(found(turn)).throws<ChatBackendNotReadyException>();
    check(turn.now(app.container)).isNull();
  });

  test('a turn takes its model without loading a list for it, and does not go '
      'to one that has left the list it was on', () async {
    var offered = listed;
    var loads = 0;
    final container = ProviderContainer(
      overrides: [
        reviewerModeProvider.overrideWithValue(false),
        apiServiceProvider.overrideWithValue(null),
        selectedModelProvider.overrideWithBuild((_, _) => _picked),
        modelsProvider.overrideWithBuild((_, _) async {
          loads++;
          return offered;
        }),
      ],
    );
    addTearDown(container.dispose);
    check(TurnModel.chosenNow(container, null).now(container)).equals(_picked);
    check(loads).equals(0);

    container.listen(modelsProvider, (_, _) {});
    await container.read(modelsProvider.future);
    final turn = TurnModel.chosenNow(container, null);
    check(turn.now(container)).equals(_picked);
    offered = const [_accountDefault];
    container.invalidate(modelsProvider);
    await container.read(modelsProvider.future);
    check(turn.now(container)).isNull();
  });

  test('a chat opened while the models load runs on its own model, whichever '
      'of it and the default is found first', () async {
    final app = await signedIn();
    await pumpEventQueue();
    open(app.container, _chat(_chatModel.id));
    app.list.complete(listed);
    await pumpEventQueue();
    check(selected(app.container)).equals(_chatModel.id);
  });

  test('a default chosen while a hidden chat model is looked up is replaced '
      'by it', () async {
    final app = await signedIn();
    open(app.container, _chat(_hidden.id));
    app.list.complete(listed);
    app.container.read(selectedModelProvider.notifier).set(_accountDefault);
    await pumpEventQueue();
    check(selected(app.container)).equals(_hidden.id);
  });

  for (final model in [_chatModel, _hidden]) {
    test('${model.id}: a refreshed model list leaves the open chat on its '
        'model', () async {
      final app = await signedIn();
      app.list.complete(listed);
      await pumpEventQueue();
      open(app.container, _chat(model.id));
      await pumpEventQueue();
      check(selected(app.container)).equals(model.id);

      app.models.show([...listed]);
      await pumpEventQueue();
      check(selected(app.container)).equals(model.id);
    });
  }

  test('a changed default model waits for the next new chat', () async {
    final app = await signedIn();
    app.list.complete(listed);
    await pumpEventQueue();
    open(app.container, _chat(_chatModel.id));
    await pumpEventQueue();
    (app.container.read(appSettingsProvider.notifier) as _Settings).change(
      _picked.id,
    );
    await pumpEventQueue();
    check(selected(app.container)).equals(_chatModel.id);

    startNewChat(app.container);
    await pumpEventQueue();
    check(selected(app.container)).equals(_picked.id);
  });

  test('a model picked while the chat\'s is looked up is kept', () async {
    final app = await signedIn();
    open(app.container, _chat(_chatModel.id));
    app.container.read(isManualModelSelectionProvider.notifier).set(true);
    app.container.read(selectedModelProvider.notifier).set(_picked);
    app.list.complete(listed);
    await pumpEventQueue();
    check(selected(app.container)).equals(_picked.id);
    app.models.show([...listed]);
    await pumpEventQueue();
    check(selected(app.container)).equals(_picked.id);
  });

  test('a model picked in another chat is not this one\'s', () async {
    final app = await signedIn();
    app.container.read(isManualModelSelectionProvider.notifier).set(true);
    app.container.read(selectedModelProvider.notifier).set(_picked);
    open(app.container, _chat(_chatModel.id));
    final ready = prepareChatTurnBackend(app.container);
    app.list.complete(listed);
    await ready;
    check(selected(app.container)).equals(_chatModel.id);
  });

  test(
    'a send waits for the model of a chat that is still being looked up',
    () async {
      final app = await signedIn();
      open(app.container, _chat(_chatModel.id));
      app.container.read(selectedModelProvider.notifier).set(_accountDefault);
      var ready = false;
      final preparing = prepareChatTurnBackend(app.container)
          ?.then((_) => ready = true);
      await pumpEventQueue();
      check(ready).isFalse();
      app.list.complete(listed);
      await preparing;
      check(selected(app.container)).equals(_chatModel.id);
    },
  );

  test('a model picked while the chat\'s is looked up in vain is sent with, '
      'and the chat\'s own otherwise', () async {
    for (final pickAnother in [true, false]) {
      final app = await signedIn();
      app.list.complete(listed);
      await pumpEventQueue();
      app.container
          .read(selectedModelProvider.notifier)
          .set(_hidden, allowHidden: true);
      final held = _Api.hiddenHeld = Completer<void>();
      final chat = _chat(_hidden.id);
      open(app.container, chat);
      final asking = Future.value(chatTurnModel(app.container, chat));
      await pumpEventQueue();
      if (pickAnother) {
        app.container.read(isManualModelSelectionProvider.notifier).set(true);
        app.container.read(selectedModelProvider.notifier).set(_picked);
      }
      held.completeError(StateError('offline'));
      check((await asking)?.id).equals(pickAnother ? _picked.id : _hidden.id);
    }
  });

  test('a send whose chat\'s model cannot be read is refused, not sent with '
      'the default', () async {
    final app = await signedIn();
    open(app.container, _chat(_chatModel.id));
    app.container.read(selectedModelProvider.notifier).set(_accountDefault);
    app.list.completeError(StateError('offline'));
    await pumpEventQueue();
    await check(Future<void>.sync(() => prepareChatTurnBackend(app.container)))
        .throws<ChatBackendNotReadyException>();
  });

  test(
    'a send asked for in a chat that was left meanwhile is refused',
    () async {
      final app = await signedIn();
      open(app.container, _chat(_chatModel.id));
      final preparing = Future<void>.sync(
        () => prepareChatTurnBackend(app.container),
      );
      open(app.container, _chat(_picked.id, id: 'other'));
      app.list.complete(listed);
      await check(preparing).throws<ChatSendNotSent>();
      await pumpEventQueue();
      check(selected(app.container)).equals(_picked.id);
    },
  );

  test('a chat whose model is gone keeps the account\'s default', () async {
    final app = await signedIn();
    app.list.complete(listed);
    await pumpEventQueue();
    open(app.container, _chat('retired'));
    await pumpEventQueue();
    app.models.show([...listed]);
    await pumpEventQueue();
    check(selected(app.container)).equals(_accountDefault.id);
    await prepareChatTurnBackend(app.container);
    check(selected(app.container)).equals(_accountDefault.id);

    (app.container.read(appSettingsProvider.notifier) as _Settings).change(
      _picked.id,
    );
    await pumpEventQueue();
    check(selected(app.container)).equals(_picked.id);
  });

  for (final model in [_chatModel, _hidden]) {
    test('${model.id}: a chat whose model the server takes away while it is '
        'open sends with the default', () async {
      final app = await signedIn();
      app.list.complete(listed);
      await pumpEventQueue();
      open(app.container, _chat(model.id));
      await pumpEventQueue();
      check(selected(app.container)).equals(model.id);

      _Api.hidden = const [];
      app.models.show(_Api.visible = const [_accountDefault, _picked]);
      await prepareChatTurnBackend(app.container);
      check(selected(app.container)).equals(_accountDefault.id);
    });
  }

  test('a send waits for the model of the chat as it is open now, though it '
      'was left and opened again meanwhile', () async {
    final app = await signedIn();
    app.list.complete(listed);
    await pumpEventQueue();
    final held = _Api.hiddenHeld = Completer<void>();
    open(app.container, _chat(_hidden.id));
    var ready = false;
    final preparing = prepareChatTurnBackend(app.container)!
        .then((_) => ready = true);
    await pumpEventQueue();
    open(app.container, _chat(_picked.id, id: 'other'));
    await pumpEventQueue();
    open(app.container, _chat(_hidden.id));
    await pumpEventQueue();
    check(ready).isFalse();
    held.complete();
    await preparing;
    check(selected(app.container)).equals(_hidden.id);
  });

  test('a changed default leaves a model picked in the chat, from the settings '
      'page too', () async {
    final app = await signedIn();
    app.list.complete(listed);
    await pumpEventQueue();
    open(app.container, _chat(_chatModel.id));
    await pumpEventQueue();
    app.container.read(isManualModelSelectionProvider.notifier).set(true);
    app.container.read(selectedModelProvider.notifier).set(_picked);
    final page = Provider(
      (ref) =>
          (String row) => actOnChatModelSettingsPage(
            ref,
            settingsDefaultModelPageId,
            settingsDefaultModelPageId,
            SettingsText(row),
          ),
    );
    await app.container.read(page)('model:${_chatModel.id}');
    await pumpEventQueue();
    check(app.container.read(appSettingsProvider).defaultModel)
        .equals(_chatModel.id);
    check(selected(app.container)).equals(_picked.id);
    check(app.container.read(isManualModelSelectionProvider)).isTrue();
  });

  for (final (how, picked) in [
    ('another terminal is selected', false),
    ('no terminal is selected', false),
    ('the server offers its terminal no more', false),
    ('the server offers its terminal no more', true),
  ]) {
    test('a chat ${picked ? 'moved to' : 'saved with'} a coding agent leaves '
        'it for the default once $how', () async {
      const agent = Model(id: 'agent:t1:codex:gpt', name: 'Codex');
      final offered = [
        for (final id in ['t1', 't2'])
          TerminalServerInfo(
            kind: TerminalServerKind.system,
            selectionId: id,
            systemServerId: id,
            baseUrl: Uri.parse('https://owui.example/$id'),
          ),
      ];
      final terminals = StateProvider((ref) => offered);
      final app = await signedIn(
        overrides: [
          terminalAvailableServersProvider.overrideWith(
            (ref) async => ref.watch(terminals),
          ),
          terminalServiceProvider.overrideWithValue(_NoTerminals()),
        ],
      );
      app.list.complete(listed);
      await pumpEventQueue();
      app.container.read(selectedTerminalIdProvider.notifier).set('t1');
      if (picked) open(app.container, _chat(null));
      app.container.read(isManualModelSelectionProvider.notifier).set(picked);
      app.container
          .read(selectedModelProvider.notifier)
          .set(agent, allowHidden: true);
      if (!picked) open(app.container, _chat(agent.id));
      app.container.listen(terminalAgentSelectionGuardProvider, (_, _) {});
      await pumpEventQueue();
      check(selected(app.container)).equals(agent.id);

      if (how.startsWith('the server')) {
        app.container.read(terminals.notifier).state = [offered.last];
      } else {
        app.container
            .read(selectedTerminalIdProvider.notifier)
            .set(how.startsWith('no') ? null : 't2');
      }
      await pumpEventQueue();
      check(selected(app.container)).equals(_accountDefault.id);
      app.models.show([...listed]);
      await prepareChatTurnBackend(app.container);
      check(selected(app.container)).equals(_accountDefault.id);
    });
  }

  test('a coding agent looked up for a chat that was closed and opened again '
      'does not choose the terminal of the later opening', () async {
    const agent = Model(id: 'agent:t1:codex:gpt', name: 'Codex');
    _Api.agentsAsked = [];
    final app = await signedIn(
      overrides: [
        terminalAgentsSupportedProvider.overrideWithValue(true),
        terminalSystemServersForChatProvider.overrideWithValue(
          (_) async => [
            TerminalServerInfo(
              kind: TerminalServerKind.system,
              selectionId: 't1',
              systemServerId: 't1',
              baseUrl: Uri.parse('https://owui.example/t1'),
            ),
          ],
        ),
      ],
    );
    app.list.complete(listed);
    await pumpEventQueue();
    for (var opening = 0; opening < 2; opening++) {
      app.container.read(chatPicksSessionProvider.notifier).newConversation();
      app.container.read(activeConversationProvider.notifier).set(null);
      open(app.container, _chat(agent.id));
      await pumpEventQueue();
    }
    check(_Api.agentsAsked).length.equals(2);
    _Api.agentsAsked.first.complete([agent]);
    await pumpEventQueue();
    check(app.container.read(selectedTerminalIdProvider)).isNull();
    _Api.agentsAsked.last.complete([agent]);
    await pumpEventQueue();
    check(app.container.read(selectedTerminalIdProvider)).equals('t1');
    check(selected(app.container)).equals(agent.id);

    // Shown on its terminal, it is not asked for again, also once left.
    final chat = app.container.read(activeConversationProvider)!;
    final model = chatModelOnceLeft(app.container, chat);
    app.container.read(chatPicksSessionProvider.notifier).newConversation();
    open(app.container, _chat(_chatModel.id, id: 'other'));
    check((await Future.sync(model))?.id).equals(agent.id);
    check(_Api.agentsAsked).length.equals(2);
  });

  // The terminal the default model brings during the lookup, the person's pick
  // after it, and what the chat ends on.
  for (final (meanwhile, brought, picked, terminal, model) in [
    ('another terminal is picked', null, 't3', 't3', _accountDefault),
    ('the default\'s terminal is turned off', 't2', '', null, _accountDefault),
    ('the default model brings its own', 't2', null, 't1', _agent),
  ]) {
    test('while a chat\'s coding agent is looked up $meanwhile', () async {
      _Api.agentsAsked = [];
      final app = await signedIn(
        overrides: [
          terminalAgentsSupportedProvider.overrideWithValue(true),
          terminalSystemServersForChatProvider.overrideWithValue(
            (_) async => [
              TerminalServerInfo(
                kind: TerminalServerKind.system,
                selectionId: 't1',
                systemServerId: 't1',
                baseUrl: Uri.parse('https://owui.example/t1'),
              ),
            ],
          ),
        ],
      );
      app.container.listen(modelTerminalAutoSelectionProvider, (_, _) {});
      app.list.complete(listed);
      await pumpEventQueue();
      final terminals = app.container.read(selectedTerminalIdProvider.notifier);
      app.container.read(chatPicksSessionProvider.notifier).newConversation();
      open(app.container, _chat(_agent.id));
      await pumpEventQueue();
      check(_Api.agentsAsked).length.equals(1);
      if (brought != null) {
        app.container
            .read(selectedModelProvider.notifier)
            .show(
              _accountDefault.copyWith(
                metadata: {
                  'info': {
                    'meta': {'terminalId': brought},
                  },
                },
              ),
            );
        await pumpEventQueue();
        check(app.container.read(selectedTerminalIdProvider)).equals(brought);
      }
      if (picked != null) terminals.set(picked.isEmpty ? null : picked);
      _Api.agentsAsked.single.complete([_agent]);
      await pumpEventQueue();
      check(app.container.read(selectedTerminalIdProvider)).equals(terminal);
      check(selected(app.container)).equals(model.id);
    });
  }

  for (final moment in ['at once', 'by way of a new chat']) {
    test('from one chat\'s coding agent to another\'s on its own terminal, '
        '$moment', () async {
      const second = Model(id: 'agent:t2:codex:gpt', name: 'Codex');
      _Api.agentsAsked = [];
      final app = await signedIn(
        overrides: [
          terminalAgentsSupportedProvider.overrideWithValue(true),
          terminalSystemServersForChatProvider.overrideWithValue(
            (_) async => [
              for (final id in ['t1', 't2'])
                TerminalServerInfo(
                  kind: TerminalServerKind.system,
                  selectionId: id,
                  systemServerId: id,
                  baseUrl: Uri.parse('https://owui.example/$id'),
                ),
            ],
          ),
        ],
      );
      app.container.listen(modelTerminalAutoSelectionProvider, (_, _) {});
      app.list.complete(listed);
      await pumpEventQueue();
      final picks = app.container.read(chatPicksSessionProvider.notifier);
      picks.newConversation();
      open(app.container, _chat(_agent.id));
      await pumpEventQueue();
      _Api.agentsAsked.single.complete([_agent]);
      await pumpEventQueue();
      check(app.container.read(selectedTerminalIdProvider)).equals('t1');
      check(selected(app.container)).equals(_agent.id);

      picks.newConversation();
      if (moment != 'at once') {
        app.container.read(activeConversationProvider.notifier).set(null);
        await pumpEventQueue();
      }
      open(app.container, _chat(second.id, id: 'other'));
      // What the boundary queued runs before the lookup answers.
      await pumpEventQueue();
      _Api.agentsAsked.last.complete([second]);
      await pumpEventQueue();
      check(app.container.read(selectedTerminalIdProvider)).equals('t2');
      check(selected(app.container)).equals(second.id);
    });
  }

  for (final own in [null, 't2']) {
    test(
      'a new chat from a coding agent\'s starts on the default\'s '
      '${own == null ? 'terminal, which is none' : 'own terminal'}',
      () async {
        final fallback = own == null
            ? _accountDefault
            : _accountDefault.copyWith(
                metadata: {
                  'info': {
                    'meta': {'terminalId': own},
                  },
                },
              );
        _Api.agentsAsked = [];
        final app = await signedIn(
          overrides: [
            terminalAgentsSupportedProvider.overrideWithValue(true),
            terminalSystemServersForChatProvider.overrideWithValue(
              (_) async => [
                TerminalServerInfo(
                  kind: TerminalServerKind.system,
                  selectionId: 't1',
                  systemServerId: 't1',
                  baseUrl: Uri.parse('https://owui.example/t1'),
                ),
              ],
            ),
          ],
        );
        app.container.listen(modelTerminalAutoSelectionProvider, (_, _) {});
        app.list.complete([fallback, _chatModel]);
        await pumpEventQueue();
        app.container.read(chatPicksSessionProvider.notifier).newConversation();
        open(app.container, _chat(_agent.id));
        await pumpEventQueue();
        _Api.agentsAsked.single.complete([_agent]);
        await pumpEventQueue();
        check(app.container.read(selectedTerminalIdProvider)).equals('t1');

        startNewChat(app.container);
        await pumpEventQueue();
        check(selected(app.container)).equals(fallback.id);
        check(app.container.read(selectedTerminalIdProvider)).equals(own);

        // Picked there, the agent brings its own.
        app.container.read(isManualModelSelectionProvider.notifier).set(true);
        app.container.read(selectedModelProvider.notifier).set(_agent);
        await pumpEventQueue();
        check(app.container.read(selectedTerminalIdProvider)).equals('t1');

        // As it does where a new chat is started on it.
        startNewChat(app.container, modelForNewConversation: _agent);
        await pumpEventQueue();
        check(app.container.read(selectedTerminalIdProvider)).equals('t1');
      },
    );
  }

  test('a chat\'s coding agent leaves its terminal to no next chat, whose '
      'model is still looked up', () async {
    _Api.agentsAsked = [];
    final app = await signedIn(
      overrides: [
        terminalAgentsSupportedProvider.overrideWithValue(true),
        terminalSystemServersForChatProvider.overrideWithValue(
          (_) async => [
            TerminalServerInfo(
              kind: TerminalServerKind.system,
              selectionId: 't1',
              systemServerId: 't1',
              baseUrl: Uri.parse('https://owui.example/t1'),
            ),
          ],
        ),
      ],
    );
    app.container.listen(modelTerminalAutoSelectionProvider, (_, _) {});
    app.list.complete(listed);
    await pumpEventQueue();
    final picks = app.container.read(chatPicksSessionProvider.notifier);
    picks.newConversation();
    open(app.container, _chat(_agent.id));
    await pumpEventQueue();
    _Api.agentsAsked.single.complete([_agent]);
    await pumpEventQueue();
    check(app.container.read(selectedTerminalIdProvider)).equals('t1');

    _Api.hiddenHeld = Completer();
    picks.newConversation();
    open(app.container, _chat(_hidden.id, id: 'other'));
    await pumpEventQueue();
    _Api.hiddenHeld!.complete();
    await pumpEventQueue();
    check(selected(app.container)).equals(_hidden.id);
    check(app.container.read(selectedTerminalIdProvider)).isNull();
  });

  for (final offered in [true, false]) {
    test('a turn asked for while its chat\'s coding agent is looked up runs on '
        '${offered ? 'the agent' : 'the default, the agent being gone'} once '
        'the app has left the chat, and selects no terminal', () async {
      const agent = Model(id: 'agent:t1:codex:gpt', name: 'Codex');
      _Api.agentsAsked = [];
      final app = await signedIn(
        overrides: [
          terminalAgentsSupportedProvider.overrideWithValue(true),
          terminalSystemServersForChatProvider.overrideWithValue(
            (_) async => [
              TerminalServerInfo(
                kind: TerminalServerKind.system,
                selectionId: 't1',
                systemServerId: 't1',
                baseUrl: Uri.parse('https://owui.example/t1'),
              ),
            ],
          ),
        ],
      );
      app.list.complete(listed);
      await pumpEventQueue();
      final chat = _chat(agent.id);
      open(app.container, chat);
      final model = chatModelOnceLeft(app.container, chat);
      app.container.read(chatPicksSessionProvider.notifier).newConversation();
      open(app.container, _chat(_chatModel.id, id: 'other'));
      final answer = Future.sync(model);
      await pumpEventQueue();
      for (final asked in _Api.agentsAsked) {
        asked.complete([if (offered) agent]);
      }
      check((await answer)?.id).equals(offered ? agent.id : _accountDefault.id);
      check(app.container.read(selectedTerminalIdProvider)).isNull();
      check(selected(app.container)).equals(_chatModel.id);
    });
  }

  test('a new comparison\'s chat is on the first model compared, not the one '
      'the composer had', () async {
    final app = await signedIn();
    app.list.complete(listed);
    await pumpEventQueue();
    check(selected(app.container)).equals(_accountDefault.id);
    durableCompareSend(
      app.container,
      'Hello',
      null,
      models: const [_chatModel, _picked],
    ).ignore();
    await pumpEventQueue();
    check(app.container.read(activeConversationProvider)?.model)
        .equals(_chatModel.id);
  });

  test('regenerating a comparison\'s column does not wait for the composer\'s '
      'model', () async {
    final app = await signedIn();
    app.list.complete(listed);
    await pumpEventQueue();
    _Api.hiddenHeld = Completer<void>()
      ..future.ignore()
      ..completeError(StateError('offline'));
    final at = DateTime.utc(2026);
    ChatMessage answer(String id, Model model, int slot) => ChatMessage(
      id: id,
      role: 'assistant',
      content: id,
      timestamp: at,
      model: model.id,
      metadata: {'parentId': 'q', kMessageModelIdxMetadataKey: slot},
    );
    open(
      app.container,
      withChatStorageProvenance(
        _chat(_hidden.id).copyWith(
          messages: [
            ChatMessage(
              id: 'q',
              role: 'user',
              content: 'q',
              timestamp: at,
              metadata: {
                'models': [_chatModel.id, _picked.id],
              },
            ),
            answer('a', _chatModel, 0),
            answer('b', _picked, 1),
          ],
        ),
        ChatStorageKind.openWebUi,
      ),
    );
    await pumpEventQueue();
    // It goes on to the account's settings, which are not there to read.
    await check(regenerateHistoricalMessageById(app.container, 'b'))
        .throws<ChatSettingsUnread>();
  });

  test('a list that arrives while the model is looked for past the last one '
      'counts, not the older answer', () async {
    final app = await signedIn();
    app.list.complete(listed);
    await pumpEventQueue();
    _Api.hidden = const [];
    final held = _Api.hiddenHeld = Completer<void>();
    const restored = Model(id: 'restored', name: 'Restored');
    open(app.container, _chat(restored.id));
    final preparing = prepareChatTurnBackend(app.container);
    await pumpEventQueue();
    app.models.show([...listed, restored]);
    held.complete();
    await preparing;
    check(selected(app.container)).equals(restored.id);
  });

  test('the answer to an older question about a hidden model does not take '
      'the place of a newer one', () async {
    final app = await signedIn();
    app.list.complete(listed);
    await pumpEventQueue();
    final older = _Api.hiddenHeld = Completer<void>();
    open(app.container, _chat(_hidden.id));
    await pumpEventQueue();
    // The list is read again while the first question is still out.
    final newer = _Api.hiddenHeld = Completer<void>();
    app.models.show([...listed]);
    final preparing = prepareChatTurnBackend(app.container);
    await pumpEventQueue();
    newer.complete();
    await preparing;
    final asked = _Api.hiddenAsked;
    older.complete();
    await pumpEventQueue();
    await prepareChatTurnBackend(app.container);
    check(_Api.hiddenAsked).equals(asked);
    check(selected(app.container)).equals(_hidden.id);
  });

  test('a new call asked for while a chat whose model is gone is open runs on '
      'the account\'s default', () async {
    final app = await signedIn();
    app.container.read(hermesSecretsLoadingProvider.notifier).set(false);
    app.list.complete(listed);
    await pumpEventQueue();
    open(app.container, _chat('hermes:agent:gone'));
    await pumpEventQueue();
    check(selected(app.container)).isNull();
    final call = Provider<Future<VoiceCallEligibility> Function(bool newChat)>(
      (ref) =>
          (newChat) => resolveVoiceCallEligibility(ref, newChat: newChat),
    );
    final eligible = app.container.read(call);
    check((await eligible(true)).model?.id).equals(_accountDefault.id);
    // One in that chat is not taken to another service.
    app.models.answered = true;
    check((await eligible(false)).reason)
        .equals(VoiceCallEligibilityReason.modelRequired);
    check(selected(app.container)).isNull();
  });

  final newCall =
      Provider<Future<VoiceCallEligibility> Function({Duration timeout})>(
        (ref) =>
            ({timeout = const Duration(seconds: 3)}) =>
                resolveVoiceCallEligibility(
                  ref,
                  newChat: true,
                  readinessTimeout: timeout,
                ),
      );

  test('a new call that finds no model says that the server\'s list could not '
      'be read, not that one has to be chosen, until the list is there', () async {
    final app = await signedIn(
      overrides: [
        authNavigationStateProvider.overrideWithValue(
          AuthNavigationState.authenticated,
        ),
        userPermissionsProvider.overrideWith((ref) async => const {}),
      ],
    );
    app.container.read(hermesSecretsLoadingProvider.notifier).set(false);
    final call = app.container.read(newCall);
    check(await call(timeout: Duration.zero))
      ..has((it) => it.canStart, 'canStart').isFalse()
      ..has((it) => it.refusal, 'refusal').equals(VoiceCallRefusal.modelsUnread);
    app.list.complete(listed);
    check((await call()).model?.id).equals(_accountDefault.id);
  });

  test('a new call on the default, the open chat\'s model being gone, waits '
      'for the account\'s permissions', () async {
    final permissions = Completer<Map<String, dynamic>>();
    final app = await signedIn(
      overrides: [
        currentUserProvider2.overrideWithValue(
          const User(
            id: 'm',
            username: 'Member',
            email: 'm@example.test',
            role: 'user',
          ),
        ),
        authNavigationStateProvider.overrideWithValue(
          AuthNavigationState.authenticated,
        ),
        userPermissionsProvider.overrideWith((ref) => permissions.future),
      ],
    );
    app.container.read(hermesSecretsLoadingProvider.notifier).set(false);
    app.list.complete(listed);
    await pumpEventQueue();
    open(app.container, _chat('hermes:agent:gone'));
    await pumpEventQueue();
    check(selected(app.container)).isNull();
    final call = app.container.read(newCall)();
    await pumpEventQueue();
    permissions.complete({
      'chat': {'call': false},
    });
    check((await call).reason).equals(VoiceCallEligibilityReason.notAllowed);
  });

  test('a new call the sign-in did not come in time for says so, the open '
      'chat\'s model being gone', () async {
    final app = await signedIn(
      overrides: [
        authNavigationStateProvider.overrideWithValue(
          AuthNavigationState.loading,
        ),
      ],
    );
    app.container.read(hermesSecretsLoadingProvider.notifier).set(false);
    app.list.complete(listed);
    await pumpEventQueue();
    open(app.container, _chat('hermes:agent:gone'));
    await pumpEventQueue();
    check(selected(app.container)).isNull();
    final call = app.container.read(newCall)(timeout: Duration.zero);
    check((await call).reason)
        .equals(VoiceCallEligibilityReason.authenticationRequired);
  });

  test('a new call runs on the default where the open chat still shows its '
      'gone model', () async {
    final app = await signedIn();
    app.container.read(hermesSecretsLoadingProvider.notifier).set(false);
    app.list.complete(listed);
    await pumpEventQueue();
    final gone = hermesSyntheticModel();
    open(app.container, _chat(gone.id));
    app.container.read(selectedModelProvider.notifier).set(gone);
    await pumpEventQueue();
    app.models.show([...listed]);
    await pumpEventQueue();
    check(selected(app.container)).equals(gone.id);
    check((await app.container.read(newCall)()).model?.id)
        .equals(_accountDefault.id);
    check(selected(app.container)).equals(gone.id);
  });

  test('a chat whose server offers no model at all sends nothing', () async {
    final app = await signedIn();
    app.list.complete(listed);
    await pumpEventQueue();
    open(app.container, _chat(_chatModel.id));
    await pumpEventQueue();
    _Api.hidden = const [];
    app.models.show(_Api.visible = const []);
    await pumpEventQueue();
    await check(Future<void>.sync(() => prepareChatTurnBackend(app.container)))
        .throws<ChatBackendNotReadyException>();
  });

  test('a model picked in one chat is no pick in the next, though it is that '
      'chat\'s own', () async {
    final app = await signedIn();
    app.list.complete(listed);
    await pumpEventQueue();
    open(app.container, _chat(_chatModel.id));
    app.container.read(isManualModelSelectionProvider.notifier).set(true);
    app.container.read(selectedModelProvider.notifier).set(_picked);
    open(app.container, _chat(_picked.id, id: 'other'));
    await pumpEventQueue();
    check(selected(app.container)).equals(_picked.id);

    _Api.hidden = const [];
    app.models.show(_Api.visible = const [_accountDefault, _chatModel]);
    await prepareChatTurnBackend(app.container);
    check(selected(app.container)).equals(_accountDefault.id);
  });

  test('the default is the account\'s, whatever the open chat uses', () async {
    final app = await signedIn();
    app.list.complete(listed);
    await pumpEventQueue();
    open(app.container, _chat(_chatModel.id));
    app.models.show([...listed]);
    await pumpEventQueue();
    check(selected(app.container)).equals(_chatModel.id);
    final found = await app.container.read(defaultModelProvider.future);
    check(found?.id).equals(_accountDefault.id);
  });

  test('a send that waited for the default does not go into a chat opened '
      'meanwhile', () async {
    final fallback = Completer<Model?>();
    final app = await signedIn(
      overrides: [defaultModelProvider.overrideWith((ref) => fallback.future)],
    );
    app.list.complete(listed);
    _Api.hidden = const [];
    open(app.container, _chat('retired'));
    await pumpEventQueue();
    final sending = check(sendMessage(app.container, 'Hello', null))
        .throws<ChatSendNotSent>();
    await pumpEventQueue();
    open(app.container, _chat(_chatModel.id, id: 'other'));
    fallback.complete(_accountDefault);
    await sending;
    check(app.container.read(chatMessagesProvider)).isEmpty();
  });

  test(
    'a coding agent picked in an agent\'s chat goes with its terminal',
    () async {
      const own = Model(id: 'agent:t1:codex:gpt', name: 'Codex');
      const other = Model(id: 'agent:t2:codex:gpt', name: 'Codex');
      final app = await signedIn(
        overrides: [
          terminalAvailableServersProvider.overrideWith(
            (ref) async => [
              for (final id in ['t1', 't2', 't3'])
                TerminalServerInfo(
                  kind: TerminalServerKind.system,
                  selectionId: id,
                  systemServerId: id,
                  baseUrl: Uri.parse('https://owui.example/$id'),
                ),
            ],
          ),
          terminalServiceProvider.overrideWithValue(null),
        ],
      );
      app.list.complete(listed);
      await pumpEventQueue();
      final terminal = app.container.read(selectedTerminalIdProvider.notifier)
        ..set('t1');
      app.container
          .read(selectedModelProvider.notifier)
          .set(own, allowHidden: true);
      open(app.container, _chat(own.id));
      app.container.listen(terminalAgentSelectionGuardProvider, (_, _) {});
      await pumpEventQueue();
      terminal.set('t2');
      app.container.read(isManualModelSelectionProvider.notifier).set(true);
      app.container
          .read(selectedModelProvider.notifier)
          .set(other, allowHidden: true);
      await pumpEventQueue();
      check(selected(app.container)).equals(other.id);

      terminal.set('t3');
      await pumpEventQueue();
      await prepareChatTurnBackend(app.container);
      check(selected(app.container)).equals(_accountDefault.id);
    },
  );

  test('a chat started here keeps the model it was started on before any copy '
      'of it comes back from the server', () async {
    final app = await signedIn();
    app.list.complete(listed);
    await pumpEventQueue();
    // As a project's saved default is selected: not a pick by hand.
    app.container.read(selectedModelProvider.notifier).set(_picked);
    durableSend(app.container, 'Hello', null).ignore();
    await pumpEventQueue();
    check(app.container.read(activeConversationProvider)).isNotNull();

    app.models.show([...listed]);
    await pumpEventQueue();
    check(selected(app.container)).equals(_picked.id);
  });

  test('an answer Open WebUI gave without a tool has the tools read again once, '
      'as it ends or as its chat is opened', () async {
    final app = await signedIn(
      overrides: [toolsListProvider.overrideWith(_Tools.new)],
    );
    int reads() =>
        (app.container.read(toolsListProvider.notifier) as _Tools).reads;
    const line = ChatStatusUpdate(action: 'tool_connection', done: true);
    ChatMessage answer({
      bool streaming = false,
      List<ChatStatusUpdate> statuses = const [],
    }) => ChatMessage(
      id: 'a1',
      role: 'assistant',
      content: 'Hello',
      timestamp: DateTime.utc(2026),
      isStreaming: streaming,
      statusHistory: statuses,
    );
    void show(ChatMessage message, {String chat = 'here'}) => app.container
        .read(activeConversationProvider.notifier)
        .set(_chat(_chatModel.id).copyWith(id: chat, messages: [message]));

    // With the finished answer the server holds, and not before it.
    show(answer(streaming: true));
    await pumpEventQueue();
    check(reads()).equals(0);
    show(answer(statuses: [line]));
    await pumpEventQueue();
    check(reads()).equals(1);
    show(answer(statuses: [line]).copyWith(content: 'Hello again'));
    await pumpEventQueue();
    check(reads()).equals(1);

    // Finished while another chat was open.
    show(answer(statuses: [line]).copyWith(id: 'b1'), chat: 'there');
    await pumpEventQueue();
    check(reads()).equals(2);
  });

  test('a file attached while a Direct model of the chat is looked up stays '
      'on this device', () async {
    final registry = DirectModelRegistry();
    final direct = registry.replaceProfileModels(
      DirectConnectionProfile(
        id: 'local',
        name: 'Local',
        adapterKey: kOllamaAdapterKey,
        baseUrl: 'http://local.example',
      ),
      [DirectRemoteModel(id: 'sample')],
    ).single;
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
    final app = await signedIn(
      overrides: [
        directModelRegistryProvider.overrideWithValue(registry),
        attachmentUploadQueueProvider.overrideWith((ref) {
          askedServer = true;
          return null;
        }),
      ],
    );
    final folder = Directory.systemTemp.createTempSync('saved-chat-model');
    addTearDown(() => folder.deleteSync(recursive: true));
    final note = File('${folder.path}/note.txt')..writeAsStringSync('Hello');
    open(app.container, _chat(direct.id, storage: ChatStorageKind.directLocal));
    app.container.read(selectedModelProvider.notifier).set(_accountDefault);
    app.container.read(attachedFilesProvider.notifier).addFiles([
      LocalAttachment(file: note, displayName: 'note.txt'),
    ]);
    final upload = app.container
        .read(uploads)
        .upload(filePath: note.path, fileName: 'note.txt')
        .then((_) => true, onError: (_) => false);
    await pumpEventQueue();
    app.list.complete([...listed, direct]);
    check(await upload).isTrue();
    check(askedServer).isFalse();
  });

  test('a Direct chat stays on its own connection\'s model when the '
      'connections are read again, though the default is another\'s', () async {
    final registry = DirectModelRegistry();
    Model model(String profile) => registry.replaceProfileModels(
      DirectConnectionProfile(
        id: profile,
        name: profile,
        adapterKey: kOllamaAdapterKey,
        baseUrl: 'http://$profile.example',
      ),
      [DirectRemoteModel(id: 'sample')],
    ).single;
    final cloud = model('cloud');
    final local = model('local');
    final discovery = _Discovery([cloud, local]);
    final container = ProviderContainer(
      overrides: [
        reviewerModeProvider.overrideWithValue(false),
        preferredBackendProvider.overrideWith(
          () => _Preferred(PreferredBackend.direct),
        ),
        isAuthenticatedProvider2.overrideWithValue(false),
        isAuthLoadingProvider2.overrideWithValue(false),
        authStatusProvider.overrideWithValue(AuthStatus.unauthenticated),
        activeServerProvider.overrideWith((ref) async => null),
        apiServiceProvider.overrideWithValue(null),
        socketServiceProvider.overrideWithValue(null),
        appSettingsProvider.overrideWithValue(
          AppSettings(defaultModel: cloud.id),
        ),
        optimizedStorageServiceProvider.overrideWithValue(_Storage()),
        activeConversationProvider.overrideWith(_OpenChat.new),
        hermesConfigProvider.overrideWith(_Hermes.new),
        directModelRegistryProvider.overrideWithValue(registry),
        directModelDiscoveryProvider.overrideWith(() => discovery),
      ],
    );
    addTearDown(container.dispose);
    container
      ..listen(chatMessagesProvider, (_, _) {})
      ..listen(defaultModelProvider, (_, _) {});
    await pumpEventQueue();
    check(selected(container)).equals(cloud.id);

    open(container, _chat(local.id, storage: ChatStorageKind.directLocal));
    await pumpEventQueue();
    check(selected(container)).equals(local.id);
    discovery.again();
    await pumpEventQueue();
    check(selected(container)).equals(local.id);
  });
}
