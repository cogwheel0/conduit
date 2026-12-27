@TestOn('vm')
library;

import 'dart:typed_data';

import 'package:conduit_core/database/chat_database_repository.dart'
    show ChatStorageKind, kChatStorageKindMetadataKey;
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/server_speech/direct_voice_provider_settings.dart';
import 'package:conduit_core/features/chat/server_speech/own_speech.dart';
import 'package:conduit_core/features/chat/server_speech/server_speech.dart';
import 'package:conduit_core/features/chat/server_speech/server_speech_providers.dart';
import 'package:conduit_core/features/direct_connections/models/direct_connection_profile.dart';
import 'package:conduit_core/features/direct_connections/models/direct_remote_model.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart';
import 'package:conduit_core/features/direct_connections/services/direct_http_client.dart';
import 'package:conduit_core/features/direct_connections/services/direct_model_registry.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';
import 'package:conduit_core/features/librechat/models/librechat_model.dart';
import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/features/librechat/services/librechat_api_service.dart';
import 'package:conduit_core/features/librechat/services/librechat_http_client.dart';
import 'package:conduit_core/features/librechat/services/librechat_server_speech.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import '../../../support/listening_service.dart';

/// What is said and read aloud on the phones goes to the service of the chat,
/// note or answer it belongs to, or to none, whatever model is selected. Each
/// service has a stand-in that says what it was given.
void main() {
  final services = <String, ListeningService>{};
  late HermesDesktopApiService hermes;
  late LibreChatHttpClient libreChat;
  late ApiService openWebUi;
  late DirectModelRegistry registry;
  late DirectConnectionProfile voice;
  late DirectHttpClientPool pool;

  /// A model each service offers.
  late Map<String, Model> offered;

  setUpAll(() async {
    for (final name in ['openWebUi', 'hermes', 'libreChat', 'direct']) {
      services[name] = await ListeningService.start();
    }
    hermes = HermesDesktopApiService(
      config: HermesConfig(
        enabled: true,
        baseUrl: services['hermes']!.url,
        mode: HermesBackendMode.desktopGateway,
        desktopAuthKind: HermesDesktopAuthKind.legacyToken,
        desktopProfile: 'work',
        desktopCredentials: HermesDesktopCredentials(legacyToken: 'synthetic'),
      ),
    );
    libreChat = LibreChatHttpClient(
      server: LibreChatServer(baseUrl: services['libreChat']!.url),
    );
    openWebUi = ApiService(
      serverConfig: ServerConfig(
        id: 'lab',
        name: 'Lab',
        url: services['openWebUi']!.url,
      ),
      workerManager: WorkerManager(),
      authToken: 'synthetic',
    );
    voice = DirectConnectionProfile(
      id: 'voice',
      name: 'Provider',
      adapterKey: kOpenAiCompatibleAdapterKey,
      baseUrl: '${services['direct']!.url}/v1',
      apiKey: 'synthetic',
    );
    pool = DirectHttpClientPool();
    registry = DirectModelRegistry();
    offered = {
      'openWebUi': const Model(id: 'harbor', name: 'Harbor'),
      'hermes': hermesSyntheticModel(),
      'libreChat': libreChatCatalog(
        startupConfig: const {},
        endpoints: const {
          'openAI': {'userProvide': false},
        },
        models: const {
          'openAI': ['heron'],
        },
      ).first,
      'direct': registry.replaceProfileModels(voice, [
        DirectRemoteModel(id: 'tide'),
      ]).single,
    };
  });

  tearDownAll(() async {
    hermes.close();
    libreChat.close();
    pool.dispose();
    for (final service in services.values) {
      await service.close();
    }
  });

  ProviderContainer app({
    Conversation? chat,
    String? selected,
    List<ChatMessage> messages = const [],
    bool defaults = false,
  }) {
    final container = ProviderContainer(
      overrides: [
        reviewerModeProvider.overrideWithValue(false),
        activeConversationProvider.overrideWith(() => _Open(chat)),
        chatMessagesProvider.overrideWith(() => _Messages(messages)),
        selectedModelProvider.overrideWith(() => _Selected(offered[selected])),
        modelsProvider.overrideWith(() => _Models([...offered.values])),
        defaultModelProvider.overrideWith(
          (ref) async => defaults ? offered['openWebUi'] : null,
        ),
        apiServiceProvider.overrideWithValue(openWebUi),
        openWebUiDictationSwitchedOnProvider.overrideWithValue(true),
        directModelRegistryProvider.overrideWithValue(registry),
        directModelDiscoveryProvider.overrideWith(_Discovery.new),
        directHttpClientPoolProvider.overrideWithValue(pool),
        directVoiceProviderProvider.overrideWithValue((
          profile: voice,
          settings: const DirectVoiceProviderSettings(
            profileId: 'voice',
            transcriptionModel: 'whisper-1',
            speechModel: 'tts-1',
            speechVoice: 'alloy',
          ),
        )),
        hermesApiServiceProvider.overrideWithValue(hermes),
        libreChatServerSpeechProvider.overrideWith(
          (ref) async => LibreChatServerSpeech(
            LibreChatApiService(libreChat),
            canTranscribe: true,
            canSynthesize: true,
          ),
        ),
      ],
    );
    addTearDown(container.dispose);
    return container;
  }

  /// Which services [speech] gave something to write down.
  Future<Set<String>> heardBy(ServerSpeechProvider? speech) async {
    for (final service in services.values) {
      service.asked.clear();
    }
    try {
      await speech?.transcribe(
        Uint8List(320),
        fileName: 'memo.wav',
        mimeType: 'audio/wav',
      );
    } finally {
      // What was given counts, not what came back.
    }
    return {
      for (final MapEntry(:key, :value) in services.entries)
        if (value.asked.isNotEmpty) key,
    };
  }

  /// What a call names for its replies, once the LibreChat server has said how
  /// it speaks.
  Future<ServerSpeechProvider?> callSpeech(ProviderContainer container) async {
    warmOpenChatSpeech(container);
    await container.read(libreChatServerSpeechProvider.future);
    return openChatSpeech(container.read);
  }

  Conversation chat(String id, {String? model, ChatStorageKind? kept}) =>
      Conversation(
        id: id,
        title: 'Harbor',
        createdAt: DateTime.utc(2026),
        updatedAt: DateTime.utc(2026),
        model: model,
        metadata: {kChatStorageKindMetadataKey: ?kept?.name},
      );

  final goneDirect = DirectModelId.encode('gone', 'tide');
  final chats = {
    'an Open WebUI chat': (
      chat('a', model: 'gone-model', kept: ChatStorageKind.openWebUi),
      {'openWebUi'},
    ),
    'a Direct chat': (
      chat(
        'direct-local:b',
        model: goneDirect,
        kept: ChatStorageKind.directLocal,
      ),
      <String>{},
    ),
    'a Direct chat on a model of no connection': (
      chat('direct-local:b', model: 'tide', kept: ChatStorageKind.directLocal),
      <String>{},
    ),
    'a LibreChat chat': (
      chat(
        'c',
        model: 'librechat:model:openAI/gone',
        kept: ChatStorageKind.libreChat,
      ),
      {'libreChat'},
    ),
    'a LibreChat chat on a model it names its own way': (
      chat('c', model: 'gpt-harbor', kept: ChatStorageKind.libreChat),
      {'libreChat'},
    ),
    'a Hermes session': (chat('local:hermes_d'), {'hermes'}),
    'a temporary chat on a Direct model': (
      chat('local:e', model: goneDirect),
      <String>{},
    ),
  };

  for (final selected in ['openWebUi', 'hermes', 'libreChat', 'direct']) {
    test('with a model of $selected selected, a note\'s and a channel\'s words '
        'go to the account\'s server', () async {
      final speech = accountSpeech(app(selected: selected).read);
      expect(await heardBy(speech), {'openWebUi'});
    });

    test('a new chat on a model of $selected is heard by it', () async {
      final container = app(selected: selected);
      expect(await heardBy(await callSpeech(container)), {selected});
      expect(await heardBy(container.read(composerSpeechProvider)()), {
        selected,
      });
    });

    for (final MapEntry(:key, value: (open, service)) in chats.entries) {
      test('$key whose model is gone is not heard by $selected', () async {
        final container = app(chat: open, selected: selected);
        expect(await heardBy(await callSpeech(container)), service);
      });

      test('an answer in $key whose model is gone is not read aloud by '
          '$selected', () async {
        final answer = ChatMessage(
          id: 'answer',
          role: 'assistant',
          content: 'Two herons.',
          timestamp: DateTime.utc(2026),
          model: open.model,
        );
        final container = app(
          chat: open,
          selected: selected,
          messages: [answer],
        );
        final speech = await speechOfShownAnswer(container, 'answer');
        expect(await heardBy(speech), service);
        expect(await speechOfShownAnswer(container, 'elsewhere'), isNull);
      });
    }
  }

  // The default stands in for a model that is gone, where one of its service
  // may. The send refuses it in a chat kept here (directChatOtherModel).
  for (final model in ['tide', goneDirect, null]) {
    test('a chat kept on this device never reaches the default Open WebUI '
        'model\'s server: ${model ?? 'no model'}', () async {
      final kept = chat('a', model: model, kept: ChatStorageKind.directLocal);
      final container = app(
        chat: kept,
        defaults: true,
        messages: [
          ChatMessage(
            id: 'answer',
            role: 'assistant',
            content: 'Two herons.',
            timestamp: DateTime.utc(2026),
            model: model,
          ),
        ],
      );
      await container.read(modelsProvider.future);
      await container.read(defaultModelProvider.future);
      // The saved name is asked about first, which is over by the next turn.
      final find = chatModelNow(container.read, kept);
      if (find is FindingModel) await find.find().catchError((Object _) {});
      expect(await heardBy(container.read(composerSpeechProvider)()), isEmpty);
      expect(await heardBy(await callSpeech(container)), isEmpty);
      expect(
        await heardBy(await speechOfShownAnswer(container, 'answer')),
        isEmpty,
      );
    });
  }

  test('an older version is read aloud by the service that wrote it, not by '
      'that of the answer in its place', () async {
    final answer = ChatMessage(
      id: 'answer',
      role: 'assistant',
      content: 'Three herons.',
      timestamp: DateTime.utc(2026),
      model: offered['openWebUi']!.id,
      versions: [
        ChatMessageVersion(
          id: 'older',
          content: 'Two herons.',
          timestamp: DateTime.utc(2026),
          model: offered['direct']!.id,
        ),
      ],
    );
    final container = app(
      chat: chat('a', model: 'harbor'),
      messages: [answer],
    );
    for (final (id, service) in [
      ('answer', 'openWebUi'),
      ('older', 'direct'),
    ]) {
      final speech = await speechOfShownAnswer(container, id);
      expect(await heardBy(speech), {service});
    }
  });

  for (final (kept, service) in [
    (ChatStorageKind.openWebUi, {'openWebUi'}),
    (ChatStorageKind.libreChat, {'libreChat'}),
    (ChatStorageKind.directLocal, <String>{}),
  ]) {
    test('in a chat kept by ${kept.name} with no model anywhere, only its own '
        'service hears it', () async {
      final container = app(chat: chat('a', kept: kept));
      expect(await heardBy(await callSpeech(container)), service);
    });
  }

  test('with no model in a new chat, nobody hears it', () async {
    expect(await heardBy(await callSpeech(app())), isEmpty);
  });

  test('words said for an account that is no longer in charge go nowhere, '
      'and say so', () async {
    final container = app(selected: 'openWebUi');
    final speech = accountSpeech(container.read);
    container.invalidate(openWebUiAuthSessionEpochProvider);
    await expectLater(
      heardBy(speech),
      throwsA(isA<SpeechAccountChangedException>()),
    );
    expect(services['openWebUi']!.asked, isEmpty);
  });
}

class _Open extends ActiveConversationNotifier {
  _Open(this._chat);
  final Conversation? _chat;
  @override
  Conversation? build() => _chat;
}

class _Messages extends ChatMessagesNotifier {
  _Messages(this._messages);
  final List<ChatMessage> _messages;
  @override
  List<ChatMessage> build() => _messages;
}

class _Selected extends SelectedModel {
  _Selected(this._model);
  final Model? _model;
  @override
  Model? build() => _model;
}

class _Models extends Models {
  _Models(this._models);
  final List<Model> _models;
  @override
  Future<List<Model>> build() async => _models;
}

class _Discovery extends DirectModelDiscoveryController {
  @override
  Future<DirectModelDiscoveryState> build() async =>
      DirectModelDiscoveryState();
}
