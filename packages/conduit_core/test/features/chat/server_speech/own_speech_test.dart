@TestOn('vm')
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:conduit_core/database/chat_database_repository.dart'
    show ChatStorageKind, kChatStorageKindMetadataKey;
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/read_aloud/text_to_speech_controller.dart'
    show shownAnswerWriter;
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
import 'package:conduit_core/features/librechat/models/librechat_account.dart';
import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart'
    show activeLibreChatAccountProvider;
import 'package:conduit_core/features/librechat/services/librechat_api_service.dart';
import 'package:conduit_core/features/librechat/services/librechat_http_client.dart';
import 'package:conduit_core/features/librechat/services/librechat_server_speech.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:fake_async/fake_async.dart';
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
    Future<List<Model>>? listed,
    Future<List<Model>>? discovered,
  }) {
    final container = ProviderContainer(
      overrides: [
        reviewerModeProvider.overrideWithValue(false),
        activeConversationProvider.overrideWith(() => _Open(chat)),
        chatMessagesProvider.overrideWith(() => _Messages(messages)),
        selectedModelProvider.overrideWith(() => _Selected(offered[selected])),
        modelsProvider.overrideWith(
          () => _Models(listed ?? Future.value([...offered.values])),
        ),
        defaultModelProvider.overrideWith(
          (ref) async => defaults ? offered['openWebUi'] : null,
        ),
        apiServiceProvider.overrideWithValue(openWebUi),
        openWebUiDictationSwitchedOnProvider.overrideWithValue(true),
        directModelRegistryProvider.overrideWithValue(registry),
        directModelDiscoveryProvider.overrideWith(
          () => _Discovery(discovered ?? Future.value([offered['direct']!])),
        ),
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
        primaryAccountKindProvider.overrideWith((ref) => ref.watch(_kind)!),
        activeLibreChatAccountProvider.overrideWith(
          (ref) => ref.watch(_libreChat),
        ),
        hermesActiveConnectionIdProvider.overrideWith(
          (ref) => ref.watch(_hermes),
        ),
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

  Future<ServerSpeechProvider?> readFor(
    ProviderContainer container,
    AnswerWriter writer,
  ) => AnswerOwner.open(container.read, writer: writer).speech(container);

  /// Who reads an answer [model] wrote in the open chat, which says no more.
  Future<ServerSpeechProvider?> readBy(
    ProviderContainer container,
    String? model,
  ) => readFor(container, (model: model, transport: null));

  /// What a call names for its replies, once the LibreChat server has said how
  /// it speaks.
  Future<ServerSpeechProvider?> callSpeech(ProviderContainer container) async {
    warmOpenChatSpeech(container);
    await container.read(libreChatServerSpeechProvider.future);
    return openChatSpeech(container.read);
  }

  Conversation chat(
    String id, {
    String? model,
    ChatStorageKind? kept,
    List<ChatMessage> messages = const [],
  }) => Conversation(
    id: id,
    title: 'Harbor',
    createdAt: DateTime.utc(2026),
    updatedAt: DateTime.utc(2026),
    model: model,
    metadata: {kChatStorageKindMetadataKey: ?kept?.name},
    messages: messages,
  );

  final goneDirect = DirectModelId.encode('gone', 'tide');
  final chats = {
    'an Open WebUI chat': (
      chat('a', model: 'gone-model', kept: ChatStorageKind.openWebUi),
      {'openWebUi'},
    ),
    // A server may name a model of its own like a Direct one.
    'an Open WebUI chat on a model named like a Direct one': (
      chat('a', model: goneDirect, kept: ChatStorageKind.openWebUi),
      {'openWebUi'},
    ),
    'an Open WebUI chat a Direct connection answered in': (
      chat(
        'a',
        model: goneDirect,
        kept: ChatStorageKind.openWebUi,
        messages: [
          ChatMessage(
            id: 'earlier',
            role: 'assistant',
            content: 'One heron.',
            timestamp: DateTime.utc(2026),
            model: goneDirect,
            metadata: const {'transport': 'direct'},
          ),
        ],
      ),
      <String>{},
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
        expect(await heardBy(await readBy(container, open.model)), service);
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
      expect(await heardBy(await readBy(container, model)), isEmpty);
    });
  }

  // Its chat kept by Open WebUI, one was asked of the server and the other of a
  // connection saved here.
  for (final order in [
    ['direct', 'openWebUi'],
    ['openWebUi', 'direct'],
  ]) {
    for (final seen in ['stored', 'live', 'a version', 'a window']) {
      test('in a chat answered by $order each answer is read aloud by the one '
          'that wrote it: $seen', () async {
        ChatMessage by(String service, String id) => ChatMessage(
          id: id,
          role: 'assistant',
          content: 'Two herons.',
          timestamp: DateTime.utc(2026),
          model: offered[service]!.id,
          metadata: {if (service == 'direct') 'transport': 'direct'},
        );
        final answers = [for (final service in order) by(service, service)];
        final shown = seen != 'a version'
            ? answers
            : [
                answers.last.copyWith(
                  versions: [
                    ChatMessageVersion(
                      id: 'older',
                      content: 'One heron.',
                      timestamp: DateTime.utc(2026),
                      model: offered[order.first]!.id,
                      transport: order.first == 'direct' ? 'direct' : null,
                    ),
                  ],
                ),
              ];
        final container = app(
          chat: chat(
            'a',
            model: offered[order.last]!.id,
            kept: ChatStorageKind.openWebUi,
            messages: switch (seen) {
              'live' => const [],
              'a window' => [answers.last],
              _ => shown,
            },
          ),
          messages: seen == 'a window' ? answers : shown,
        );
        await container.read(modelsProvider.future);
        for (final (index, service) in order.indexed) {
          final model = offered[service]!.id;
          final writer = seen != 'a version'
              ? writerOf(answers[index])
              : shownAnswerWriter(
                  shown,
                  shown.single.id,
                  index == 0 ? 0 : null,
                );
          expect(await heardBy(await readFor(container, writer)), {
            service,
          }, reason: 'read aloud');
          expect(await heardBy(speechOfReply(container.read, model)), {
            service,
          }, reason: 'in a call');
        }
      });
    }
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
          id: 'answer',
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
    // Written again, an answer keeps its id.
    for (final (version, service) in [(null, 'openWebUi'), (0, 'direct')]) {
      final writer = shownAnswerWriter([answer], 'answer', version);
      expect(await heardBy(await readFor(container, writer)), {service});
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

  // Whose an answer was as it was pressed, once each account changes.
  for (final (what, model, kept, theirs) in [
    ('an Open WebUI', 'harbor', ChatStorageKind.openWebUi, 'openWebUi'),
    ('a LibreChat', 'heron', ChatStorageKind.libreChat, 'libreChat'),
    ('a Hermes', kHermesModelIdPrefix, null, 'hermes'),
    ('a Direct', goneDirect, ChatStorageKind.directLocal, null),
  ]) {
    test('$what answer is somebody else\'s once its own account is not in '
        'charge, and only then', () {
      for (final changed in ['openWebUi', 'libreChat', 'hermes']) {
        final container = app(
          chat: chat(what == 'a Hermes' ? 'local:hermes_d' : 'a', kept: kept),
        );
        final owner = AnswerOwner.open(
          container.read,
          writer: (model: model, transport: null),
        );
        expect(owner.isCurrent(container.read), isTrue);
        switch (changed) {
          case 'openWebUi':
            container.invalidate(openWebUiAuthSessionEpochProvider);
          case 'libreChat':
            container.read(_libreChat.notifier).next(_account('bob'));
          case 'hermes':
            container.read(_hermes.notifier).next('home');
        }
        expect(
          owner.isCurrent(container.read),
          changed != theirs,
          reason: changed,
        );
      }
    });
  }

  for (final model in ['openWebUi', 'hermes', 'libreChat', 'direct']) {
    test('a reply $model writes is spoken by it, whatever is chosen by '
        'then', () async {
      final container = app(selected: 'openWebUi');
      await container.read(modelsProvider.future);
      await container.read(libreChatServerSpeechProvider.future);
      final speech = speechOfReply(container.read, offered[model]!.id);
      expect(await heardBy(speech), {model});
    });
  }

  // Hidden from the picker, or not listed yet.
  for (final (whose, model, kept, service) in [
    ('an Open WebUI', 'hidden', null, {'openWebUi'}),
    ('an Open WebUI', 'hidden', ChatStorageKind.openWebUi, {'openWebUi'}),
    ('a Hermes', '${kHermesModelIdPrefix}desktop:gull', null, {'hermes'}),
    ('a Direct', goneDirect, ChatStorageKind.openWebUi, <String>{}),
    ('a chat kept here, an', 'hidden', ChatStorageKind.directLocal, <String>{}),
  ]) {
    test('a reply of $whose model no list has is spoken by its own service or '
        'the device, kept by ${kept?.name}', () async {
      final container = app(
        selected: 'libreChat',
        chat: kept == null ? null : chat('a', kept: kept),
      );
      await container.read(modelsProvider.future);
      expect(await heardBy(speechOfReply(container.read, model)), service);
    });
  }

  test('a reply of a model of a server\'s is spoken by the device in a chat '
      'kept here', () async {
    final container = app(
      selected: 'direct',
      chat: chat('a', kept: ChatStorageKind.directLocal),
    );
    await container.read(modelsProvider.future);
    expect(speechOfReply(container.read, offered['openWebUi']!.id), isNull);
  });

  test('a reply of the chosen model is spoken by it before the list has '
      'it', () async {
    final container = app(selected: 'direct', listed: Future.value(const []));
    await container.read(modelsProvider.future);
    final speech = speechOfReply(container.read, offered['direct']!.id);
    expect(await heardBy(speech), {'direct'});
  });

  // Whose words they are is mostly known without any list. Where it is not,
  // nobody waits for long.
  final account = chat('a', kept: ChatStorageKind.openWebUi);
  final (onDirect, _) =
      chats['an Open WebUI chat a Direct connection answered in']!;
  for (final (what, open, model, direct, speaks, waits) in [
    ('the server\'s model', account, 'harbor', true, 'openWebUi', false),
    // As one of a connection kept in the account is stored.
    ('a model no list has', account, 'tide', true, 'openWebUi', false),
    ('a new chat\'s', null, 'harbor', true, 'openWebUi', false),
    ('a connection\'s model', account, 'direct', true, 'direct', false),
    ('a gone connection\'s', onDirect, goneDirect, true, null, false),
    // It may be a connection's.
    (
      'the server\'s model named like a connection\'s',
      account,
      goneDirect,
      true,
      'openWebUi',
      true,
    ),
    ('a connection not read yet', account, 'direct', false, null, true),
    (
      'a Hermes session\'s',
      chat('local:hermes_d'),
      null,
      true,
      'hermes',
      false,
    ),
    ('a Hermes model\'s in another chat', account, 'hermes', true, null, true),
    (
      'a LibreChat chat\'s',
      chat('c', kept: ChatStorageKind.libreChat),
      'heron',
      true,
      'libreChat',
      false,
    ),
  ]) {
    test('with a list of models that never comes, an answer is read aloud '
        '${waits ? 'after ten seconds' : 'at once'}: $what', () {
      fakeAsync((time) {
        final never = Completer<List<Model>>().future;
        final container = app(
          chat: open,
          listed: never,
          discovered: direct ? null : never,
        );
        ServerSpeechProvider? speech;
        Duration? after;
        final id = offered[model]?.id ?? model;
        final transport = model == 'direct' ? 'direct' : null;
        unawaited(
          readFor(container, (model: id, transport: transport)).then((found) {
            speech = found;
            after = time.elapsed;
          }),
        );
        time.elapse(const Duration(seconds: 10));
        expect(after, waits ? const Duration(seconds: 10) : Duration.zero);
        expect(speech?.source.name, speaks);
      });
    });
  }

  test('with no model in a new chat, nobody hears it', () async {
    expect(await heardBy(await callSpeech(app())), isEmpty);
  });

  // Dictation and calls, Read Aloud, and what the Mac asks for a chat's model.
  final finds =
      <
        String,
        Future<ServerSpeechProvider?> Function(
          ProviderContainer container,
          String model,
        )
      >{
        'an open message box': (container, _) => callSpeech(container),
        'a reply': (container, model) async {
          await callSpeech(container);
          return speechOfReply(container.read, offered[model]!.id);
        },
        'an answer': (container, model) =>
            readBy(container, offered[model]!.id),
        'a model': (container, model) =>
            speechOfModelId(container, offered[model]!.id),
      };
  for (final MapEntry(key: what, value: find) in finds.entries) {
    for (final (model, change) in [
      ('openWebUi', 'the session'),
      ('libreChat', 'the LibreChat account'),
      ('libreChat', 'who has the chats'),
      ('hermes', 'the connection'),
    ]) {
      test('what $what gives to $model\'s speech goes nowhere once $change is '
          'another', () async {
        final container = app(selected: model);
        final speech = await find(container, model);
        expect(await heardBy(speech), {model});
        switch (change) {
          case 'the session':
            container.invalidate(openWebUiAuthSessionEpochProvider);
          case 'the LibreChat account':
            container.read(_libreChat.notifier).next(_account('bob'));
          case 'who has the chats':
            container.read(_kind.notifier).next(PrimaryAccountKind.openWebUi);
          case _:
            container.read(_hermes.notifier).next('home');
        }
        await expectLater(
          heardBy(speech),
          throwsA(isA<SpeechAccountChangedException>()),
        );
        expect(services[model]!.asked, isEmpty);
      });
    }
  }

  test(
    'speech found once another account is in charge takes nothing of the one '
    'it was looked for',
    () async {
      final list = Completer<List<Model>>();
      final container = app(selected: 'libreChat', listed: list.future);
      final looking = speechOfModelId(container, offered['libreChat']!.id);
      container.read(_libreChat.notifier).next(_account('bob'));
      list.complete([...offered.values]);
      await expectLater(
        heardBy(await looking),
        throwsA(isA<SpeechAccountChangedException>()),
      );
      expect(services['libreChat']!.asked, isEmpty);
    },
  );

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

final _kind =
    NotifierProvider<_InCharge<PrimaryAccountKind>, PrimaryAccountKind?>(
      () => _InCharge(PrimaryAccountKind.libreChat),
    );
final _libreChat =
    NotifierProvider<_InCharge<LibreChatAccount>, LibreChatAccount?>(
      () => _InCharge(_account('ada')),
    );
final _hermes = NotifierProvider<_InCharge<String>, String?>(
  () => _InCharge('work'),
);

LibreChatAccount _account(String id) => LibreChatAccount(
  id: id,
  userId: 'user-$id',
  server: const LibreChatServer(baseUrl: 'https://chat.example.com'),
);

class _InCharge<T> extends Notifier<T?> {
  _InCharge(this._first);
  final T _first;
  @override
  T? build() => _first;
  void next(T value) => state = value;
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
  final Future<List<Model>> _models;
  @override
  Future<List<Model>> build() => _models;
}

class _Discovery extends DirectModelDiscoveryController {
  _Discovery(this._models);
  final Future<List<Model>> _models;
  @override
  Future<DirectModelDiscoveryState> build() async =>
      DirectModelDiscoveryState(models: await _models);
}
