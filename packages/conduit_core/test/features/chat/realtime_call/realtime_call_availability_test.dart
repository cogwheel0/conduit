import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart'
    show currentUserProvider2;
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/providers/queued_completion_provider.dart'
    show AnswerState;
import 'package:conduit_core/features/chat/realtime_call/bridge_call_host.dart';
import 'package:conduit_core/features/chat/realtime_call/chat_bridge_call_host.dart';
import 'package:conduit_core/features/chat/realtime_call/realtime_bridge_transport.dart';
import 'package:conduit_core/features/chat/realtime_call/realtime_call_availability.dart';
import 'package:conduit_core/features/chat/server_speech/direct_voice_provider_settings.dart';
import 'package:conduit_core/features/chat/server_speech/server_speech_providers.dart';
import 'package:conduit_core/features/direct_connections/models/direct_connection_profile.dart';
import 'package:conduit_core/features/direct_connections/models/direct_remote_model.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart';
import 'package:conduit_core/features/direct_connections/services/direct_chat_bridge.dart'
    show kDirectTransport;
import 'package:conduit_core/features/direct_connections/services/direct_model_registry.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_connection_profile.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_dashboard_bridge.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_local_document_trust_store.dart';
import 'package:conduit_core/features/hermes/services/hermes_run_transport.dart';
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart';
import 'package:conduit_core/models/backend_config.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/message_voice.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/streaming_response_controller.dart';
import 'package:conduit_core/services/connectivity_service.dart'
    show isOnlineProvider;
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/testing.dart' show openWebUiStorageOpenOverrides;
import 'package:conduit_core/voice/voice_session.dart';
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

final class _Config extends BackendConfigNotifier {
  _Config(this.config);

  final BackendConfig? config;

  @override
  Future<BackendConfig?> build() async => config;
}

final class _Active extends ActiveConversationNotifier {
  _Active(this.conversation);

  final Conversation? conversation;

  @override
  Conversation? build() => conversation;
}

final class _Answering extends Notifier<bool> {
  @override
  bool build() => true;

  void finish() => state = false;
}

final _answeringProvider = NotifierProvider<_Answering, bool>(_Answering.new);

final class _Discovery extends DirectModelDiscoveryController {
  @override
  Future<DirectModelDiscoveryState> build() async =>
      DirectModelDiscoveryState();
}

final _openAi = DirectConnectionProfile(
  id: 'voice',
  name: 'OpenAI',
  adapterKey: kOpenAiCompatibleAdapterKey,
  baseUrl: 'https://api.openai.com/v1',
  apiKey: 'sk-test',
);

const _owuiModel = Model(id: 'llama3', name: 'Llama 3');

Conversation _chat(String id) => Conversation(
  id: id,
  title: 'Chat',
  createdAt: DateTime.utc(2026),
  updatedAt: DateTime.utc(2026),
);

void main() {
  Future<RealtimeCallRoute> route(
    Model model, {
    VoiceCallMode mode = VoiceCallMode.auto,
    bool? realtimeOn = true,
    bool? permitted = true,
    String token = 'eyJhbGciOiJIUzI1NiJ9.e30.sig',
    Conversation? active,
    bool newChat = false,
    bool? temporaryEnforced,
    DirectModelRegistry? registry,
    DirectVoiceProvider? voice,
  }) async {
    final api = ApiService(
      serverConfig: const ServerConfig(
        id: 'server',
        name: 'Home',
        url: 'https://owui.example',
      ),
      workerManager: WorkerManager(),
    )..updateAuthToken(token);
    final container = ProviderContainer(
      overrides: [
        appSettingsProvider.overrideWithValue(AppSettings(voiceCallMode: mode)),
        activeConversationProvider.overrideWith(() => _Active(active)),
        apiServiceProvider.overrideWithValue(api),
        backendConfigProvider.overrideWith(
          () => _Config(
            BackendConfig(serverId: 'server', enableRealtimeCall: realtimeOn),
          ),
        ),
        chatCallPermittedProvider.overrideWith((ref) async => permitted),
        directModelRegistryProvider.overrideWithValue(
          registry ?? DirectModelRegistry(),
        ),
        directModelDiscoveryProvider.overrideWith(_Discovery.new),
        directVoiceProviderProvider.overrideWithValue(voice),
        if (temporaryEnforced != null)
          temporaryChatEnforcedProvider.overrideWithValue(temporaryEnforced),
      ],
    );
    addTearDown(container.dispose);
    await container.read(backendConfigProvider.future);
    return container.read(realtimeCallRouteResolverProvider)(
      model,
      newChat: newChat,
    );
  }

  test('the user can always choose Standard calls', () async {
    check((await route(_owuiModel, mode: VoiceCallMode.standard)).block)
        .equals(RealtimeCallBlock.standardChosen);
  });

  test('Hermes on its Responses API server stays Standard', () async {
    check((await route(hermesSyntheticModel())).block)
        .equals(RealtimeCallBlock.unsupportedBackend);
  });

  group('Hermes Desktop Gateway', () {
    Future<RealtimeCallRoute> hermesRoute(
      String status, {
      Conversation? active,
    }) async {
      final service = HermesDesktopApiService(
        config: HermesConfig(
          enabled: true,
          baseUrl: 'https://hermes.example',
          mode: HermesBackendMode.desktopGateway,
          desktopAuthKind: HermesDesktopAuthKind.dashboardCookie,
        ),
        dashboardBridgeFactory: ({required root, required accessHeaders}) =>
            _StatusBridge(status),
      );
      addTearDown(service.close);
      final container = ProviderContainer(
        overrides: [
          appSettingsProvider.overrideWithValue(const AppSettings()),
          activeConversationProvider.overrideWith(() => _Active(active)),
          temporaryChatEnforcedProvider.overrideWithValue(false),
          hermesApiServiceProvider.overrideWithValue(service),
          hermesConfigProvider.overrideWithBuild((_, _) => service.config),
        ],
      );
      addTearDown(container.dispose);
      return container.read(realtimeCallRouteResolverProvider)(
        hermesSyntheticModel(),
      );
    }

    test('a profile in GPT-Live mode opens its calls through Hermes', () async {
      final result = await hermesRoute('{"mode":"gpt-live","available":true}');
      check(result.hermes).isNotNull();
      check(result.block).isNull();
    });

    test('a call in a Hermes session goes through GPT-Live too', () async {
      // Hermes keeps the session; its chat here has a `local:` id of its own.
      final result = await hermesRoute(
        '{"mode":"gpt-live","available":true}',
        active: _chat('local:hermes_20261111_harbour'),
      );
      check(result.hermes).isNotNull();
      check(result.block).isNull();
    });

    test('a temporary chat with a Hermes model stays Standard', () async {
      final result = await hermesRoute(
        '{"mode":"gpt-live","available":true}',
        active: _chat('local:temporary-1'),
      );
      check(result.block).equals(RealtimeCallBlock.temporaryChat);
    });

    test('a chained profile, or one without a key, stays Standard', () async {
      check((await hermesRoute('{"mode":"chained","available":true}')).block)
          .equals(RealtimeCallBlock.hermesVoiceLiveOff);
      check((await hermesRoute('{"mode":"gpt-live","available":false}')).block)
          .equals(RealtimeCallBlock.hermesVoiceLiveOff);
    });
  });

  // Both offer the same model: its id does not say whose it is.
  group('two saved Hermes connections', () {
    /// The route of a call in [chat] while Orchard is the connection in use.
    Future<RealtimeCallRoute> routeIn(
      Conversation? chat, {
      bool newChat = false,
      void Function(ProviderContainer)? whileAsked,
    }) async {
      late final ProviderContainer container;
      HermesDesktopApiService serviceOf(HermesConnectionProfile profile) {
        final service = HermesDesktopApiService(
          config: _hermesConfigOf(profile),
          dashboardBridgeFactory: ({required root, required accessHeaders}) =>
              _StatusBridge(
                '{"mode":"gpt-live","available":true}',
                asked: () => whileAsked?.call(container),
              ),
        );
        addTearDown(service.close);
        return service;
      }

      container = ProviderContainer(
        overrides: [
          appSettingsProvider.overrideWithValue(const AppSettings()),
          activeConversationProvider.overrideWith(() => _Active(chat)),
          temporaryChatEnforcedProvider.overrideWithValue(false),
          reviewerModeProvider.overrideWithValue(false),
          apiServiceProvider.overrideWithValue(null),
          socketServiceProvider.overrideWithValue(null),
          openWebUiDatabaseAccessProvider.overrideWith(_OpenDatabase.new),
          appDatabaseProvider.overrideWith((ref) {
            final database = AppDatabase(NativeDatabase.memory());
            ref.onDispose(() => unawaited(database.close()));
            return database;
          }),
          selectedModelProvider.overrideWith(_HermesSelected.new),
          hermesConfigProvider.overrideWith(_TwoConnections.new),
          hermesApiServiceProvider.overrideWith(
            (ref) => serviceOf(
              ref.watch(hermesConfigProvider).connectionId == _harbour.id
                  ? _harbour
                  : _orchard,
            ),
          ),
        ],
      );
      addTearDown(container.dispose);
      if (chat != null && chat.messages.isNotEmpty) {
        await rememberMixedHermesMessageProvenanceForTest(
          container,
          conversation: chat,
          assistantMessage: chat.messages.last,
        );
        container
            .read(chatMessagesProvider.notifier)
            .setMessages(chat.messages);
      }
      return container.read(realtimeCallRouteResolverProvider)(
        hermesSyntheticModel(),
        newChat: newChat,
      );
    }

    test('a chat whose session is on the other one has no realtime call '
        'through the one in use', () async {
      final result = await routeIn(_mixedChatOn(_harbour));
      check(result.hermes).isNull();
      check(result.block).isNotNull();
    });

    test('nor has a session of the other one still open', () async {
      final result = await routeIn(
        markNativeHermesConversation(
          _chat('local:hermes_20261111_harbour').copyWith(
            metadata: {
              kHermesConnectionIdentityMetadataKey:
                  HermesConfigController.connectionIdentityFor(_harbour),
            },
          ),
        ),
      );
      check(result.hermes).isNull();
      check(result.block).isNotNull();
    });

    for (final draft in [false, true]) {
      test(
        draft
            ? 'a Hermes chat that is only a draft can start one'
            : 'nor has a session whose connection is not known',
        () async {
          final result = await routeIn(
            markNativeHermesConversation(
              _chat('local:hermes_20261111_harbour').copyWith(
                metadata: {
                  if (!draft) 'hermesSessionId': '20261111_harbour',
                },
              ),
            ),
          );
          draft
              ? check(result.hermes).isNotNull()
              : check(result.hermes).isNull();
        },
      );
    }

    test('nor when the one in use changes while Hermes is asked', () async {
      final result = await routeIn(
        _mixedChatOn(_orchard),
        whileAsked: (container) =>
            (container.read(hermesConfigProvider.notifier) as _TwoConnections)
                .use(_harbour),
      );
      check(result.hermes).isNull();
    });

    test('a chat of the one in use, a new chat, and one with no session yet '
        'have it', () async {
      check((await routeIn(_mixedChatOn(_orchard))).hermes).isNotNull();
      check((await routeIn(_mixedChatOn(_harbour), newChat: true)).hermes)
          .isNotNull();
      check((await routeIn(null)).hermes).isNotNull();
      check((await routeIn(_chat('plain-chat'))).hermes).isNotNull();
    });
  });

  group('Open WebUI', () {
    test('a server with realtime calls gets its own bridge', () async {
      final result = await route(
        _owuiModel,
        active: Conversation(
          id: 'chat-1',
          title: 'Chat',
          createdAt: DateTime.utc(2026),
          updatedAt: DateTime.utc(2026),
        ),
      );

      final bridge = result.bridge;
      check(bridge).isA<OpenWebUiRealtimeBridge>();
      bridge as OpenWebUiRealtimeBridge;
      check(bridge.modelId).equals('llama3');
      check(bridge.chatId).equals('chat-1');
    });

    test('a call that starts a new chat does not name the open one', () async {
      final result = await route(
        _owuiModel,
        active: _chat('chat-1'),
        newChat: true,
      );

      check((result.bridge! as OpenWebUiRealtimeBridge).chatId).isNull();
    });

    test('a new chat the server keeps temporary stays Standard', () async {
      final result = await route(
        _owuiModel,
        active: _chat('chat-1'),
        newChat: true,
        temporaryEnforced: true,
      );

      check(result.block).equals(RealtimeCallBlock.temporaryChat);
    });

    test('a chat the server does not have yet is not named', () async {
      final result = await route(
        _owuiModel,
        active: Conversation(
          id: 'local:abc',
          title: 'Chat',
          createdAt: DateTime.utc(2026),
          updatedAt: DateTime.utc(2026),
        ),
      );

      // A `local:` chat is a temporary one here; nothing new is named either.
      check(result.block).equals(RealtimeCallBlock.temporaryChat);
    });

    test('a server without realtime calls keeps them Standard', () async {
      check((await route(_owuiModel, realtimeOn: null)).block)
          .equals(RealtimeCallBlock.serverRealtimeOff);
      check((await route(_owuiModel, realtimeOn: false)).block)
          .equals(RealtimeCallBlock.serverRealtimeOff);
    });

    test(
      'an account that may not call, or is unknown, stays Standard',
      () async {
        check((await route(_owuiModel, permitted: false)).block)
            .equals(RealtimeCallBlock.callNotPermitted);
        check((await route(_owuiModel, permitted: null)).block)
            .equals(RealtimeCallBlock.callNotPermitted);
      },
    );

    test('an API key cannot open a realtime call', () async {
      check((await route(_owuiModel, token: 'sk-1234567890')).block)
          .equals(RealtimeCallBlock.noSessionToken);
    });
  });

  group('Direct', () {
    test('a Direct chat speaks through the Voice provider', () async {
      final registry = DirectModelRegistry();
      final model = registry.replaceProfileModels(_openAi, [
        DirectRemoteModel(id: 'gpt-5'),
      ]).single;

      final incomplete = await route(
        model,
        registry: registry,
        voice: (
          profile: _openAi,
          settings: const DirectVoiceProviderSettings(profileId: 'voice'),
        ),
      );
      check(incomplete.block).equals(RealtimeCallBlock.voiceProviderIncomplete);

      final ready = await route(
        model,
        registry: registry,
        voice: (
          profile: _openAi,
          settings: DirectVoiceProviderSettings.forConnection(_openAi),
        ),
      );
      final bridge = ready.bridge;
      check(bridge).isA<DirectRealtimeBridge>();
      check(
        (bridge! as DirectRealtimeBridge).uri.toString(),
      ).equals('wss://api.openai.com/v1/realtime?model=gpt-realtime-2.1-mini');
    });
  });

  test('a Hermes answer waiting for the user is an approval', () {
    ChatMessage hermes(String id, Map<String, Object?> waiting) => ChatMessage(
      id: id,
      role: 'assistant',
      content: '',
      timestamp: DateTime.utc(2026),
      isStreaming: true,
      metadata: {'transport': kHermesTransport, ...waiting},
    );

    final snapshot = realtimeChatSnapshot([
      hermes('a1', {
        kHermesApprovalMeta: {'state': 'pending', 'approvalId': 'x'},
      }),
      hermes('a2', {
        kHermesDecisionMeta: {'state': 'pending', 'requestId': 'y'},
      }),
      hermes('a3', {
        kHermesApprovalMeta: {'state': 'approved', 'approvalId': 'x'},
      }),
    ]);

    check(snapshot.map((entry) => entry['content'])).deepEquals([
      '[Chat model answer; message a1; approval]',
      '[Chat model answer; message a2; approval]',
      '[Chat model answer; message a3; working]',
    ]);
  });

  ChatMessage answer(
    String id, {
    bool runs = true,
    String role = 'assistant',
    Map<String, dynamic>? metadata,
  }) => ChatMessage(
    id: id,
    role: role,
    content: '',
    isStreaming: runs,
    timestamp: DateTime.utc(2026),
    metadata: metadata,
  );
  ChatMessage says(String id) => answer(id, role: 'user', runs: false);

  /// The open chat with [messages], its requests in the outbox at [states].
  Future<(ProviderContainer, DelegatedTurn)> following(
    List<ChatMessage> messages, [
    Map<String, AnswerState> states = const {},
    Future<bool?> Function(String answerId)? stop,
  ]) async {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    final container = ProviderContainer(
      overrides: [
        ...openWebUiStorageOpenOverrides(database: db),
        openChatAnswersProvider.overrideWith((_) => states),
        if (stop != null) stopOneAnswerProvider.overrideWithValue(stop),
        currentUserProvider2.overrideWithValue(
          const User(
            id: 'me',
            username: 'ada',
            email: 'ada@example.test',
            role: 'user',
          ),
        ),
        isOnlineProvider.overrideWith((ref) => true),
        apiServiceProvider.overrideWithValue(null),
      ],
    );
    addTearDown(container.dispose);
    container
      ..listen(chatMessagesProvider, (_, _) {})
      ..listen(openChatAnswersProvider, (_, _) {});
    await pumpEventQueue();
    // The account's set-up closes the chat that was open before it.
    container
        .read(activeConversationProvider.notifier)
        .set(
          withChatStorageProvenance(_chat('chat-1'), ChatStorageKind.openWebUi),
        );
    await pumpEventQueue();
    container.read(chatMessagesProvider.notifier).addMessages(messages);
    return (
      container,
      container
          .read(Provider((ref) => ChatBridgeCallHost(ref, onNotice: (_) {})))
          .follows('ours'),
    );
  }

  Set<String> running(ProviderContainer container) => {
    for (final message in container.read(chatMessagesProvider))
      if (message.isStreaming) message.id,
  };

  test(
    'stopping a request of a call stops its own answer and no other',
    () async {
      const hermes = {
        'transport': kHermesTransport,
        kHermesApprovalMeta: {'state': 'pending'},
      };
      for (final (what, messages, states, stop, state, left) in [
        (
          'it runs',
          [answer('older', runs: false), answer('ours')],
          const <String, AnswerState>{},
          DelegatedStop.stopped,
          DelegatedTurnState.cancelled,
          <String>{},
        ),
        (
          'it waits for the user',
          [answer('ours', runs: false, metadata: hermes)],
          const <String, AnswerState>{},
          DelegatedStop.stopped,
          DelegatedTurnState.cancelled,
          <String>{},
        ),
        (
          'it is over',
          [answer('ours', runs: false), answer('other')],
          const <String, AnswerState>{},
          DelegatedStop.stopped,
          DelegatedTurnState.completed,
          {'other'},
        ),
        (
          'a newer one runs too',
          [answer('ours'), answer('other')],
          const <String, AnswerState>{},
          DelegatedStop.notAsked,
          DelegatedTurnState.working,
          {'ours', 'other'},
        ),
        // The last one that streams is a placeholder nobody writes yet.
        (
          'a newer one only waits to be sent',
          [says('q1'), answer('ours'), says('q2'), answer('other')],
          const {'ours': AnswerState.written, 'other': AnswerState.waiting},
          DelegatedStop.stopped,
          DelegatedTurnState.cancelled,
          {'other'},
        ),
        (
          'it waits to be sent, and an older one is written',
          [says('q1'), answer('other'), says('q2'), answer('ours')],
          const {'other': AnswerState.written, 'ours': AnswerState.waiting},
          DelegatedStop.notAsked,
          DelegatedTurnState.working,
          {'ours', 'other'},
        ),
        // Another device went on in the chat meanwhile.
        (
          'this app runs it, with a finished one behind it',
          [
            says('q1'),
            answer('ours', metadata: {'transport': kDirectTransport}),
            says('q2'),
            answer('other', runs: false),
          ],
          const <String, AnswerState>{},
          DelegatedStop.stopped,
          DelegatedTurnState.cancelled,
          <String>{},
        ),
        (
          'it is gone',
          [answer('other')],
          const <String, AnswerState>{},
          DelegatedStop.notAsked,
          DelegatedTurnState.working,
          {'other'},
        ),
        (
          'the chat is empty',
          <ChatMessage>[],
          const <String, AnswerState>{},
          DelegatedStop.notAsked,
          DelegatedTurnState.working,
          <String>{},
        ),
      ]) {
        final (container, turn) = await following(messages, states);
        final stopped = await turn.cancel();
        check(because: what, stopped).equals(stop);
        check(because: what, turn.state).equals(state);
        check(because: what, running(container)).deepEquals(left);
      }
    },
  );

  test('a stop that is owed is made once no other answer runs behind it, also '
      'after the call let go of the request', () async {
    for (final owed in [true, false]) {
      final (container, turn) = await following([
        answer('ours'),
        answer('other'),
      ]);
      final chat = container.read(chatMessagesProvider.notifier);
      check(await turn.cancel(owed: owed)).equals(DelegatedStop.notAsked);
      turn.close();
      chat.updateMessageById('other', (it) => it.copyWith(content: 'More'));
      await pumpEventQueue();
      check(running(container)).deepEquals({'ours', 'other'});
      // Another one starts before the stop could be asked for.
      chat
        ..updateMessageById('other', (it) => it.copyWith(isStreaming: false))
        ..addMessages([answer('third')]);
      await pumpEventQueue();
      check(running(container)).deepEquals({'ours', 'third'});
      chat.updateMessageById('third', (it) => it.copyWith(isStreaming: false));
      await pumpEventQueue();
      check(running(container)).deepEquals({if (!owed) 'ours'});
    }
  });

  test('a stop that is owed is made when the other answer ends as it is asked '
      'for', () async {
    // As the first ask is out, or as the one after it is.
    for (final during in [1, 2]) {
      final asked = <String>[];
      late final ProviderContainer container;
      final (made, turn) = await following(
        [answer('ours'), answer('other')],
        const {},
        (id) async {
          asked.add(id);
          if (asked.length == during) {
            container
                .read(chatMessagesProvider.notifier)
                .updateMessageById(
                  'other',
                  (it) => it.copyWith(isStreaming: false),
                );
          }
          return asked.length > during ? true : null;
        },
      );
      container = made;
      check(await turn.cancel(owed: true)).equals(DelegatedStop.notAsked);
      await pumpEventQueue();
      check(because: '$during', asked).length.equals(during + 1);
    }
  });

  test('stopping an answer of this app leaves the server\'s newer one its '
      'stream', () async {
    final (container, turn) = await following([
      says('question'),
      answer('ours', metadata: const {'transport': kDirectTransport}),
      says('next question'),
      answer('other'),
    ]);
    var detached = false;
    final words = StreamController<String>(onCancel: () => detached = true);
    addTearDown(words.close);
    container
        .read(chatMessagesProvider.notifier)
        .setMessageStream(
          'other',
          StreamingResponseController(
            stream: words.stream,
            onChunk: (_) {},
            onComplete: () {},
            onError: (_, _) {},
          ),
        );
    check(await turn.cancel()).equals(DelegatedStop.stopped);
    await pumpEventQueue();
    check(running(container)).deepEquals({'other'});
    check(detached).isFalse();
  });

  test('a call writes nothing to a chat it did not start in', () async {
    final container = ProviderContainer(
      overrides: [
        activeConversationProvider.overrideWith(() => _Active(_chat('chat-1'))),
      ],
    );
    addTearDown(container.dispose);
    final host = container.read(
      Provider((ref) => ChatBridgeCallHost(ref, onNotice: (_) {})),
    );
    check(host.chatId).equals('chat-1');

    container.read(activeConversationProvider.notifier).set(_chat('chat-2'));

    // Nor does its voice read the chat open now.
    container.read(chatMessagesProvider.notifier).addMessages([
      ChatMessage(
        id: 'u2',
        role: 'user',
        content: 'Something private',
        timestamp: DateTime.utc(2026),
      ),
    ]);
    check(realtimeChatSnapshot(container.read(chatMessagesProvider)))
        .isNotEmpty();
    check(host.chatSnapshot()).isEmpty();
    await check(
      host.recordExchange(
        const RealtimeVoiceExchange(
          userText: 'Thanks',
          userVoice: {},
          voiceModel: 'gpt-realtime',
          replyText: 'You are welcome.',
          replyVoice: {},
        ),
      ),
    ).throws<StateError>();
    await check(host.delegate('Plan my week', userVoice: const {}))
        .throws<StateError>();
  });

  test(
    'small talk waits while the chat is answering, apart from requests',
    () async {
      final container = ProviderContainer(
        overrides: [
          activeConversationProvider.overrideWith(
            () => _Active(_chat('chat-1')),
          ),
          isChatStreamingProvider.overrideWith(
            (ref) => ref.watch(_answeringProvider),
          ),
        ],
      );
      addTearDown(container.dispose);
      final notices = <ChatVoiceModeNotice>[];
      final host = container.read(
        Provider((ref) => ChatBridgeCallHost(ref, onNotice: notices.add)),
      );

      // A typed answer the call did not start is still running: what was said
      // is held, and the call's writes go on.
      await host.recordExchange(
        const RealtimeVoiceExchange(
          userText: 'Thanks',
          userVoice: {},
          voiceModel: 'gpt-realtime',
          replyText: 'You are welcome.',
          replyVoice: {},
        ),
      );
      await pumpEventQueue();
      check(notices).isEmpty();
      // A request meanwhile hears that the chat is busy.
      final request = await host.delegate('Plan my week', userVoice: const {});
      check(request.state).equals(DelegatedTurnState.deferred);

      container.read(_answeringProvider.notifier).finish();
      await pumpEventQueue();
      // The held words are saved now; this container cannot store them.
      check(notices).deepEquals([ChatVoiceModeNotice.transcriptNotSaved]);
    },
  );

  test('a call without a chat does not adopt one the user opens', () {
    final container = ProviderContainer(
      overrides: [activeConversationProvider.overrideWith(() => _Active(null))],
    );
    addTearDown(container.dispose);
    final host = container.read(
      Provider((ref) => ChatBridgeCallHost(ref, onNotice: (_) {})),
    );

    final opened = _chat('chat-2').copyWith(
      messages: [
        ChatMessage(
          id: 'u1',
          role: 'user',
          content: 'Earlier',
          timestamp: DateTime.utc(2026),
        ),
      ],
    );
    check(host.chatId).isNull();
    check(host.createdChat(opened)).isFalse();
  });

  test('the voice reads the chat with each answer labeled', () {
    final snapshot = realtimeChatSnapshot([
      ChatMessage(
        id: 'u1',
        role: 'user',
        content: 'Plan my trip',
        timestamp: DateTime.utc(2026),
      ),
      ChatMessage(
        id: 'a1',
        role: 'assistant',
        content:
            '<details type="reasoning" done="true">\n<summary>Thought</summary>\n'
            '> hmm\n</details>\nDay 1: Oslo.',
        timestamp: DateTime.utc(2026),
        metadata: const {
          kMessageVoiceMetadataKey: {
            'model': 'gpt-realtime',
            'speech': [
              {'transcript': 'Let me plan that.'},
            ],
          },
        },
      ),
      ChatMessage(
        id: 'a2',
        role: 'assistant',
        content: '',
        timestamp: DateTime.utc(2026),
        isStreaming: true,
      ),
    ]);

    check(snapshot).deepEquals([
      {'role': 'user', 'content': 'Plan my trip'},
      {
        'role': 'assistant',
        'content':
            '[Chat model answer; message a1; completed]\nDay 1: Oslo.\n'
            '${kHistoricalVoiceTranscriptPrefix}Let me plan that.',
      },
      {
        'role': 'assistant',
        'content': '[Chat model answer; message a2; working]',
      },
    ]);
  });
}

final class _StatusBridge implements HermesDashboardBridge {
  _StatusBridge(this.body, {this.asked});

  final String body;
  final void Function()? asked;

  @override
  Future<({int status, String body})> request(
    String method,
    Uri url, {
    String? body,
    bool urgent = false,
    bool Function()? beforeSend,
  }) async {
    asked?.call();
    return (status: 200, body: this.body);
  }

  @override
  Future<void> reload() async {}

  @override
  Future<void> close() async {}
}

const _orchard = HermesConnectionProfile(
  id: 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa',
  name: 'Orchard',
  baseUrl: 'https://orchard.example',
  documentTrustPrincipalId: 'dddddddd-dddd-4ddd-8ddd-dddddddddddd',
);
const _harbour = HermesConnectionProfile(
  id: 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb',
  name: 'Harbour',
  baseUrl: 'https://harbour.example',
  documentTrustPrincipalId: 'cccccccc-cccc-4ccc-8ccc-cccccccccccc',
);

HermesConfig _hermesConfigOf(HermesConnectionProfile profile) => HermesConfig(
  enabled: true,
  connectionId: profile.id,
  baseUrl: profile.baseUrl,
  mode: HermesBackendMode.desktopGateway,
  desktopAuthKind: HermesDesktopAuthKind.dashboardCookie,
);

final class _TwoConnections extends HermesConfigController {
  @override
  HermesConfig build() => _hermesConfigOf(_orchard);

  void use(HermesConnectionProfile profile) => state = _hermesConfigOf(profile);

  @override
  List<HermesConnectionProfile> get connections => const [_orchard, _harbour];

  @override
  HermesConnectionProfile? connectionForIdentity(String connectionIdentity) =>
      connections
          .where(
            (profile) =>
                HermesConfigController.connectionIdentityFor(profile) ==
                connectionIdentity,
          )
          .firstOrNull;

  @override
  String documentTrustPrincipalId() => connections
      .singleWhere((profile) => profile.id == state.connectionId)
      .documentTrustPrincipalId;
}

final class _HermesSelected extends SelectedModel {
  @override
  Model build() => hermesSyntheticModel();
}

final class _OpenDatabase extends OpenWebUiDatabaseAccessNotifier {
  @override
  OpenWebUiDatabaseAccessPhase build() => OpenWebUiDatabaseAccessPhase.open;
}

/// An Open WebUI chat whose last answer came from a session on [profile].
Conversation _mixedChatOn(HermesConnectionProfile profile) =>
    withChatStorageProvenance(
      _chat('chat-1').copyWith(
        messages: [
          ChatMessage(
            id: 'reply-1',
            role: 'assistant',
            content: 'The ferry leaves at nine.',
            timestamp: DateTime.utc(2026),
            metadata: {
              'hermesSessionId': 'ferry-session',
              'hermesRunId': 'ferry-run',
              kHermesConnectionIdentityMetadataKey:
                  HermesConfigController.connectionIdentityFor(profile),
            },
          ),
        ],
      ),
      ChatStorageKind.openWebUi,
    );
