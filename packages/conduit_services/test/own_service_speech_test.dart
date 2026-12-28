@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:conduit_core/features/chat/read_aloud/text_to_speech_controller.dart'
    show TextToSpeechState, TtsPlaybackStatus, textToSpeechControllerProvider;
import 'package:conduit_core/features/librechat/models/librechat_account.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart'
    show activeLibreChatAccountProvider;
import 'package:conduit_core/database/database_provider.dart'
    show appDatabaseProvider;
import 'package:conduit_core/database/mappers/chat_blob_mapper.dart'
    show ChatBlobMapper;
import 'package:conduit_core/database/chat_database_repository.dart'
    show ChatStorageKind, kChatStorageKindMetadataKey;
import 'package:conduit_core/features/chat/composer/composer_recording_store.dart'
    show pcm16Wav;
import 'package:conduit_core/features/chat/read_aloud/tts_manager.dart'
    show TtsManager;
import 'package:conduit_core/features/chat/server_speech/direct_voice_provider_settings.dart';
import 'package:conduit_core/features/chat/server_speech/server_speech_providers.dart'
    show libreChatServerSpeechProvider, serverSpeechProviderFor;
import 'package:conduit_core/features/direct_connections/services/direct_model_registry.dart'
    show DirectModelId;
import 'package:conduit_core/features/chat/server_speech/own_speech.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart'
    show hermesActiveConnectionIdProvider, hermesApiServiceProvider;
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';
import 'package:conduit_core/features/librechat/models/librechat_model.dart'
    show libreChatCatalog;
import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/features/librechat/services/librechat_api_service.dart';
import 'package:conduit_core/features/librechat/services/librechat_http_client.dart';
import 'package:conduit_core/features/librechat/services/librechat_server_speech.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/shared_link_chat.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart'
    show PrimaryAccountKind, primaryAccountKindProvider;
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:conduit_services/src/chat_speech.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import '../../conduit_core/test/support/listening_service.dart';
import 'support/call_window.dart';
import 'support/core.dart';
import 'support/fake_owui_auth_server.dart';

/// Sound and words go to the service of the note, chat or answer they belong
/// to, or to none, whatever model is selected in the app. Every service there
/// is has a stand-in that can write down and speak, and says what it was asked.
void main() {
  /// Runs once Read Aloud has its answer.
  void Function()? answered;
  late CoreRuntime runtime;
  late FakeOwuiAuthServer owui;
  late DictationService dictation;
  late VoiceService voice;
  late TemporaryChats temporary;
  late ChatsService chats;
  late SpeechService speech;
  late CallsService calls;
  late CallWindow window;

  /// The model selected in the app, by the service it is of.
  late Map<String, Model> selectable;
  final others = <String, ListeningService>{};

  /// Which services were given something to write down or to say, since the
  /// last look.
  Set<String> asked() {
    final all = {
      if (owui.requests.any((r) => r.contains('/audio/'))) 'openWebUi',
      for (final MapEntry(:key, :value) in others.entries)
        if (value.asked.isNotEmpty) key,
    };
    owui.requests.clear();
    for (final other in others.values) {
      other.asked.clear();
    }
    return all;
  }

  void select(String service) => runtime.container
      .read(selectedModelProvider.notifier)
      .set(selectable[service]!);

  setUpAll(() async {
    final folder = Directory.systemTemp.createTempSync('own-service');
    addTearDown(() => folder.deleteSync(recursive: true));
    for (final name in ['hermes', 'libreChat', 'direct']) {
      others[name] = await ListeningService.start();
    }
    final hermes = HermesDesktopApiService(
      config: HermesConfig(
        enabled: true,
        baseUrl: others['hermes']!.url,
        mode: HermesBackendMode.desktopGateway,
        desktopAuthKind: HermesDesktopAuthKind.legacyToken,
        desktopProfile: 'work',
        desktopCredentials: HermesDesktopCredentials(legacyToken: 'synthetic'),
      ),
    );
    final libreChat = LibreChatHttpClient(
      server: LibreChatServer(baseUrl: others['libreChat']!.url),
    );
    runtime = await startTestCore(
      folder,
      overrides: [
        hermesApiServiceProvider.overrideWithValue(hermes),
        hermesActiveConnectionIdProvider.overrideWith(
          (ref) => ref.watch(_hermes),
        ),
        primaryAccountKindProvider.overrideWith((ref) => ref.watch(_kind)),
        activeLibreChatAccountProvider.overrideWith(
          (ref) => LibreChatAccount(
            id: ref.watch(_libreChat),
            userId: 'user-${ref.watch(_libreChat)}',
            server: LibreChatServer(baseUrl: others['libreChat']!.url),
          ),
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
    final container = runtime.container;
    final events = EventBus();
    owui = await FakeOwuiAuthServer.start(
      users: const {
        'ada@example.com': (id: 'user-ada', name: 'Ada', password: 'pw-ada'),
      },
    );
    owui.models = const ['harbor-model'];
    final direct = await DirectService(container).save(
      DirectConnectionEdit(
        name: 'Provider',
        kind: DirectKind.openai,
        baseUrl: '${others['direct']!.url}/v1',
        manualModelIds: const ['tide-model'],
      ),
    );
    final accounts = AccountsService(container, events: events);
    await accounts.add(
      AddAccount(
        server: ServerDraft(name: 'Lab', url: owui.url),
        force: true,
      ),
    );
    final auth = AuthService(container);
    await auth.loginWithPassword(
      const PasswordLogin(username: 'ada@example.com', password: 'pw-ada'),
    );
    await accountStorageOpen(runtime);
    final models = await readSettled(container, modelsProvider.future);
    selectable = {
      'openWebUi': models.firstWhere((m) => m.id == 'harbor-model'),
      'direct': models.firstWhere((m) => m.name.contains('tide-model')),
      'hermes': hermesDesktopModel(
        modelId: 'gull',
        name: 'Gull',
        provider: 'synthetic',
      ),
      'libreChat': libreChatCatalog(
        startupConfig: const {},
        endpoints: const {
          'openAI': {'userProvide': false},
        },
        models: const {
          'openAI': ['heron'],
        },
      ).first,
    };
    final settings = container.read(appSettingsProvider.notifier);
    await settings.setSttPreference(SttPreference.serverOnly);
    await settings.setTtsEngine(TtsEngine.server);
    await settings.setDirectVoiceProvider(
      DirectVoiceProviderSettings(
        profileId: direct.connections.single.id,
        transcriptionModel: 'whisper-1',
        speechModel: 'tts-1',
        speechVoice: 'alloy',
      ),
    );
    voice = VoiceService(container, events: events)
      ..speechOfChat = (chatId) => speechOfStoredChat(container, chatId);
    dictation = DictationService(container, voice: voice);
    temporary = TemporaryChats();
    chats = ChatsService(container, temporary: temporary);
    speech = SpeechService(
      container,
      events: events,
      voice: voice,
      answerFor: (chatId, messageId) async {
        final answer = await chats.answerFor(chatId, messageId);
        answered?.call();
        return answer;
      },
    );
    final turns = TurnsService(container, events);
    calls = CallsService(
      container,
      events: events,
      turns: turns,
      ports: runtime.calls,
      speech: speech,
    );
    window = CallWindow(events, calls, speech);
    addTearDown(() async {
      await calls.dispose();
      await speech.dispose();
      await turns.dispose();
      chats.dispose();
      auth.dispose();
      accounts.dispose();
      await runtime.dispose();
      hermes.close();
      libreChat.close();
      await owui.close();
      for (final other in others.values) {
        await other.close();
      }
    });
  });

  tearDown(() => speech.stop());

  /// LibreChat has the chats until the test is over.
  void libreChatInCharge() {
    final kind = runtime.container.read(_kind.notifier)
      ..put(PrimaryAccountKind.libreChat);
    addTearDown(() => kind.put(PrimaryAccountKind.openWebUi));
  }

  final sound = pcm16Wav(Uint8List(3200));

  for (final selected in ['openWebUi', 'hermes', 'libreChat', 'direct']) {
    test('with a model of $selected selected, a note is written down by its '
        'Open WebUI server', () async {
      select(selected);
      asked();
      final offered = await dictation.status(const DictationTarget(note: true));
      expect(offered.engine, 'server');
      expect(
        (offered.serverAvailable, offered.serverSource),
        (true, 'openWebUi'),
      );
      await dictation.transcribe(sound, engine: 'server', forNote: true);
      expect(asked(), {'openWebUi'});
    });

    test('with a model of $selected selected, sound that names nothing goes '
        'nowhere', () async {
      select(selected);
      asked();
      final offered = await dictation.status(const DictationTarget());
      expect((offered.serverAvailable, offered.serverSource), (false, null));
      await expectLater(
        dictation.transcribe(sound, engine: 'server'),
        throwsA(
          isA<RpcError>().having(
            (e) => e.code,
            'code',
            ConduitErrorCodes.unsupported,
          ),
        ),
      );
      expect(asked(), isEmpty);
    });
  }

  for (final service in ['openWebUi', 'direct']) {
    test('sound for a model of $service goes to that service', () async {
      select('hermes');
      asked();
      await dictation.transcribe(
        sound,
        engine: 'server',
        modelId: selectable[service]!.id,
      );
      expect(asked(), {service});
    });
  }

  for (final chosen in [false, true]) {
    test(
      'a Direct chat with ${chosen ? 'a Voice Provider that has no '
                'transcription model' : 'no Voice Provider'} says whose speech is missing, and its '
      'sound goes nowhere',
      () async {
        select('openWebUi');
        asked();
        final settings = runtime.container.read(appSettingsProvider.notifier);
        final before = runtime.container
            .read(appSettingsProvider)
            .directVoiceProvider!;
        await settings.setDirectVoiceProvider(
          chosen
              ? DirectVoiceProviderSettings(profileId: before.profileId)
              : null,
        );
        addTearDown(() => settings.setDirectVoiceProvider(before));
        final id = selectable['direct']!.id;
        final offered = await dictation.status(DictationTarget(modelId: id));
        expect(
          (offered.serverAvailable, offered.serverSource),
          (false, 'direct'),
        );
        await expectLater(
          dictation.transcribe(sound, engine: 'server', modelId: id),
          throwsA(isA<RpcError>()),
        );
        expect(asked(), isEmpty);
      },
    );
  }

  for (final gone in [
    '${kHermesModelIdPrefix}desktop:gone',
    'librechat:model:openAI/gone',
    DirectModelId.encode('gone', 'tide-model'),
  ]) {
    test('sound for $gone, which is not offered, goes nowhere', () async {
      select('openWebUi');
      asked();
      final offered = await dictation.status(DictationTarget(modelId: gone));
      expect(offered.serverAvailable, isFalse);
      expect(asked(), isEmpty);
    });
  }

  test('selecting a model names no speaker', () async {
    TtsManager.instance.setServerSpeech(null);
    select('openWebUi');
    await pumpEventQueue();
    select('direct');
    await pumpEventQueue();
    expect(TtsManager.instance.serverAvailable, isFalse);
  });

  test('a call is spoken by the service of its own model', () async {
    select('hermes');
    // As left by an answer read aloud before.
    TtsManager.instance.setServerSpeech(
      serverSpeechProviderFor(runtime.container.read, selectable['openWebUi']),
    );
    await calls.start(CallStart(model: selectable['direct']!.id));
    await window.reaches(() => window.listens.isNotEmpty);
    window.say(window.listens.single.listen, 'When does the tide turn?');
    // The Voice Provider's: only Open WebUI's offers its voices.
    await window.reaches(() => !TtsManager.instance.serverOffersVoiceChoice);
    expect(
      (
        TtsManager.instance.serverAvailable,
        TtsManager.instance.serverOffersVoiceChoice,
      ),
      (true, false),
    );
    // Its turn is over, however it ends, before the core goes.
    await window.reaches(
      () =>
          window.events.contains(ConduitEvents.turnFinished) ||
          window.events.contains(ConduitEvents.turnFailed),
    );
    await calls.end();
  });

  tearDown(() => runtime.container.read(_hermes.notifier).next('kelp'));

  /// Another Hermes connection comes into use, until the test is over.
  void switchHermes() => runtime.container.read(_hermes.notifier).next('reef');

  /// [switchHermes] as [service] answers what it is asked next.
  void switchHermesAsAsked(String service) {
    if (service == 'openWebUi') {
      owui.onRequest = (request) {
        if (request.contains('/audio/')) switchHermes();
      };
      addTearDown(() => owui.onRequest = null);
    } else {
      others[service]!.onAsked = switchHermes;
      addTearDown(() => others[service]!.onAsked = null);
    }
  }

  for (final service in ['hermes', 'openWebUi', 'direct']) {
    final theirs = service == 'hermes';
    Future<VoiceTranscript> transcribe([Object? began]) => dictation.transcribe(
      sound,
      engine: 'server',
      modelId: theirs ? null : selectable[service]!.id,
      chatId: theirs ? 'local:hermes_d' : null,
      session: began,
    );
    Future<void> hears(Future<VoiceTranscript> transcript) => theirs
        ? expectLater(
            transcript,
            throwsA(
              isA<RpcError>().having(
                (e) => e.code,
                'code',
                ConduitErrorCodes.sessionExpired,
              ),
            ),
          )
        : expectLater(transcript, completes);

    test('sound for $service that is on its way as another Hermes '
        'connection comes into use goes '
        '${theirs ? 'nowhere' : 'there all the same'}', () async {
      asked();
      final began = dictation.session();
      switchHermes();
      await hears(transcribe(began));
      expect(asked(), theirs ? isEmpty : {service});
    });

    test('what $service writes down as another Hermes connection comes into '
        'use is ${theirs ? 'given to nobody' : 'given back'}', () async {
      asked();
      switchHermesAsAsked(service);
      await hears(transcribe());
      expect(asked(), {service});
    });
  }

  group('words to say in a Hermes session,', () {
    final refused = throwsA(anyOf(isA<RpcError>(), isA<Exception>()));
    Future<String> speak() async => (await voice.speak(
      const VoiceSpeak(text: 'The tide turns.', chatId: 'local:hermes_d'),
    )).jobId;

    setUp(asked);

    test('are its own connection\'s to say', () async {
      expect((await voice.audio(await speak())).bytes, isNotEmpty);
      expect(asked(), {'hermes'});
    });

    test('are given to no other that comes into use as they arrive', () async {
      final job = speak();
      switchHermes();
      await expectLater(job.then(voice.audio), refused);
      expect(asked(), isEmpty);
    });

    test(
      'are heard by no other that comes into use as they are said',
      () async {
        switchHermesAsAsked('hermes');
        await expectLater(speak().then(voice.audio), refused);
        expect(asked(), {'hermes'});
      },
    );
  });

  test('words Open WebUI says are heard, though another Hermes connection '
      'comes into use', () async {
    final job = await voice.speak(const VoiceSpeak(text: 'The tide turns.'));
    switchHermes();
    expect((await voice.audio(job.jobId)).bytes, isNotEmpty);
  });

  // An answer that names no model is its chat's own service's.
  for (final (service, chatId, kept, spokenBy) in [
    ('an Open WebUI chat', 'local:a', ChatStorageKind.openWebUi, 'openWebUi'),
    ('a Direct chat', 'local:b', ChatStorageKind.directLocal, null),
    ('a LibreChat chat', 'local:c', ChatStorageKind.libreChat, 'libreChat'),
    ('a Hermes session', 'local:hermes_d', null, 'hermes'),
    ('a chat nobody can place', 'local:e', null, null),
  ]) {
    for (final model in [
      null,
      if (kept == ChatStorageKind.directLocal) 'tide',
    ]) {
      test('an answer in $service that names '
          '${model == null ? 'no model' : 'one of no connection'} is read '
          'aloud by ${spokenBy ?? 'this Mac'}', () async {
        final answer = ChatMessage(
          id: 'answer',
          role: 'assistant',
          content: 'The tide turns at nine.',
          timestamp: DateTime.utc(2026),
          model: model,
        );
        temporary.replace(
          chatId,
          [answer],
          chat: Conversation(
            id: chatId,
            title: '',
            createdAt: DateTime.utc(2026),
            updatedAt: DateTime.utc(2026),
            metadata: {kChatStorageKindMetadataKey: ?kept?.name},
          ),
        );
        select('openWebUi');
        final answered = await chats.answerFor(chatId, 'answer');
        final speech = await answered.owner.speech(runtime.container);
        expect(speech?.source.name, spokenBy);
      });
    }
  }

  // Both answers of one question, and a chat that stays with the last.
  for (final order in [
    ['direct', 'openWebUi'],
    ['openWebUi', 'direct'],
  ]) {
    test('in a stored chat answered by $order each answer is read aloud by the '
        'one that wrote it, the earlier version too', () async {
      final id = 'versions-${order.first}';
      Map<String, dynamic> answer(String service, {required int at}) => {
        'id': service,
        'parentId': 'question',
        'childrenIds': const <String>[],
        'role': 'assistant',
        'content': 'The tide turns at nine.',
        'done': true,
        'model': selectable[service]!.id,
        if (service == 'direct') 'metadata': {'transport': 'direct'},
        'timestamp': at,
      };
      await runtime.container
          .read(appDatabaseProvider)!
          .chatsDao
          .upsertServerChat(
            rows: ChatBlobMapper.blobToRows(
              chatId: id,
              title: 'Tides',
              createdAt: 1782000000,
              updatedAt: 1782000000,
              blob: {
                'models': [selectable[order.last]!.id],
                'history': {
                  'currentId': order.last,
                  'messages': {
                    'question': {
                      'id': 'question',
                      'parentId': null,
                      'childrenIds': order,
                      'role': 'user',
                      'content': 'When?',
                      'timestamp': 1782000000,
                    },
                    for (final (index, service) in order.indexed)
                      service: answer(service, at: 1782000001 + index),
                  },
                },
              },
            ),
          );
      for (final service in order) {
        final answered = await chats.answerFor(id, service);
        final speech = await answered.owner.speech(runtime.container);
        expect(speech?.source.name, service, reason: service);
      }
    });
  }

  test('an answer of a shared link that names no model is read aloud by the '
      'server it came from', () async {
    final speech = await AnswerOwner(
      chatId: '${kSharedLinkChatIdPrefix}f',
      chat: null,
      model: null,
      accounts: speechAccounts(runtime.container.read),
    ).speech(runtime.container);
    expect(speech?.source.name, 'openWebUi');
  });

  test('an answer of one LibreChat account is given to no other that takes '
      'charge before it is read, nor by Try Again', () async {
    const chatId = 'local:ada';
    libreChatInCharge();
    temporary.replace(
      chatId,
      [
        ChatMessage(
          id: 'answer',
          role: 'assistant',
          content: 'The tide turns at nine.',
          timestamp: DateTime.utc(2026),
          model: 'librechat:model:openAI/gone',
        ),
      ],
      chat: Conversation(
        id: chatId,
        title: '',
        createdAt: DateTime.utc(2026),
        updatedAt: DateTime.utc(2026),
        metadata: {kChatStorageKindMetadataKey: ChatStorageKind.libreChat.name},
      ),
    );
    final container = runtime.container;
    asked();
    window.spoken.clear();
    answered = () => container.read(_libreChat.notifier).next('bob');
    addTearDown(() {
      answered = null;
      container.read(_libreChat.notifier).next('ada');
    });
    TextToSpeechState reading() =>
        container.read(textToSpeechControllerProvider);
    Future<void> refused(Future<void> Function() read) async {
      final failed = Completer<void>();
      final watch = container.listen(textToSpeechControllerProvider, (_, next) {
        if (next.status == TtsPlaybackStatus.error && !failed.isCompleted) {
          failed.complete();
        }
      });
      await read();
      if (reading().status != TtsPlaybackStatus.error) await failed.future;
      watch.close();
    }

    await refused(
      () => speech.toggle(
        const SpeechToggle(chatId: chatId, messageId: 'answer'),
      ),
    );
    await refused(speech.retry);
    expect(asked(), isEmpty);
    expect(window.spoken, isEmpty);
  });

  test('an answer is its reader\'s, though another session begins while its '
      'chat is read', () async {
    owui.chats.seed('chat-tide', userId: 'user-ada', title: 'Tide');
    final chat = owui.chats.stored['chat-tide']!['chat'] as Map;
    chat['history'] = {
      'currentId': 'answer',
      'messages': {
        'answer': {
          'id': 'answer',
          'parentId': null,
          'childrenIds': <String>[],
          'role': 'assistant',
          'content': 'The tide turns at nine.',
          'model': 'harbor-model',
          'done': true,
          'timestamp': 1764000001,
        },
      },
    };
    final container = runtime.container;
    final asked = chats.answerFor('chat-tide', 'answer');
    container.invalidate(openWebUiAuthSessionEpochProvider);
    final answer = await asked;
    expect(answer.content, 'The tide turns at nine.');
    expect(answer.owner.isCurrent(container.read), isFalse);
  });

  // Its model was removed, or never listed here.
  for (final (service, model, spokenBy) in [
    ('Open WebUI', 'gone-model', {'openWebUi'}),
    ('a Hermes agent', '${kHermesModelIdPrefix}desktop:gone', <String>{}),
    ('LibreChat', 'librechat:model:openAI/gone', <String>{}),
    ('a Direct connection', 'direct', <String>{}),
  ]) {
    test('an answer of $service whose model is gone is read aloud by '
        '${spokenBy.isEmpty ? 'this Mac' : 'its server'}', () async {
      final id = model == 'direct'
          ? DirectModelId.encode(
              DirectModelId.decode(selectable['direct']!.id)!.profileId,
              'gone-model',
            )
          : model;
      final chat = 'local:${service.hashCode}';
      temporary
        ..start(chat)
        ..append(
          chat,
          ChatMessage(
            id: 'answer',
            role: 'assistant',
            content: 'The tide turns at nine.',
            timestamp: DateTime.utc(2026),
            model: id,
            metadata: {if (model == 'direct') 'transport': 'direct'},
          ),
        );
      if (service == 'LibreChat') libreChatInCharge();
      select('openWebUi');
      asked();
      window.spoken.clear();
      final spokenThere = Completer<void>();
      owui.onRequest = (request) {
        if (request.contains('/audio/speech') && !spokenThere.isCompleted) {
          spokenThere.complete();
        }
      };
      addTearDown(() => owui.onRequest = null);
      await speech.toggle(SpeechToggle(chatId: chat, messageId: 'answer'));
      if (spokenBy.isEmpty) {
        await window.reaches(() => window.spoken.isNotEmpty);
      } else {
        await spokenThere.future;
      }
      expect(asked(), spokenBy);
    });
  }
}

/// The Hermes connection in use.
final _hermes = NotifierProvider<_Connection, String>(_Connection.new);

class _Connection extends Notifier<String> {
  @override
  String build() => 'kelp';
  void next(String id) => state = id;
}

/// The LibreChat account in charge.
final _kind = NotifierProvider<_Kind, PrimaryAccountKind>(_Kind.new);

class _Kind extends Notifier<PrimaryAccountKind> {
  @override
  PrimaryAccountKind build() => PrimaryAccountKind.openWebUi;
  void put(PrimaryAccountKind kind) => state = kind;
}

final _libreChat = NotifierProvider<_InCharge, String>(_InCharge.new);

class _InCharge extends Notifier<String> {
  @override
  String build() => 'ada';
  void next(String id) => state = id;
}
