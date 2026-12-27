@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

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
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart'
    show hermesApiServiceProvider;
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
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:test/test.dart';

import 'support/call_window.dart';
import 'support/core.dart';
import 'support/fake_owui_auth_server.dart';

/// Sound and words go to the service of the note, chat or answer they belong
/// to, or to none, whatever model is selected in the app. Every service there
/// is has a stand-in that can write down and speak, and says what it was asked.
void main() {
  late CoreRuntime runtime;
  late FakeOwuiAuthServer owui;
  late DictationService dictation;
  late TemporaryChats temporary;
  late ChatsService chats;
  late SpeechService speech;
  late CallsService calls;
  late CallWindow window;

  /// The model selected in the app, by the service it is of.
  late Map<String, Model> selectable;
  final others = <String, _Listener>{};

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
      others[name] = await _Listener.start();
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
    final voice = VoiceService(container, events: events);
    dictation = DictationService(container, voice: voice);
    temporary = TemporaryChats();
    chats = ChatsService(container, temporary: temporary);
    speech = SpeechService(
      container,
      events: events,
      voice: voice,
      answerFor: chats.answerFor,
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
    // The Voice Provider's: only Open WebUI's offers its voices.
    expect(
      (
        TtsManager.instance.serverAvailable,
        TtsManager.instance.serverOffersVoiceChoice,
      ),
      (true, false),
    );
    await calls.end();
  });

  test('what is read aloud during a call, and its answers from then on, are '
      'said by this Mac', () async {
    select('openWebUi');
    await calls.start(CallStart(model: selectable['direct']!.id));
    await window.reaches(() => window.listens.isNotEmpty);
    expect(TtsManager.instance.serverAvailable, isTrue);
    asked();
    window.spoken.clear();
    await speech.preview(const SpeechPreview(text: 'This is how I sound.'));
    await window.reaches(() => window.spoken.isNotEmpty);
    expect(asked(), isEmpty);
    // The call's own service again, as when its model changes.
    speech.sayCallBy(
      serverSpeechProviderFor(runtime.container.read, selectable['openWebUi']),
    );
    expect(TtsManager.instance.serverAvailable, isFalse);

    await calls.end();
    await speech.stop();
    await calls.start(CallStart(model: selectable['direct']!.id));
    await window.reaches(() => window.listens.length == 2);
    expect(TtsManager.instance.serverAvailable, isTrue);
    await calls.end();
  });

  // An answer that names no model is its chat's own service's.
  for (final (service, chatId, kept, spokenBy) in [
    ('an Open WebUI chat', 'local:a', ChatStorageKind.openWebUi, 'openWebUi'),
    ('a Direct chat', 'local:b', ChatStorageKind.directLocal, null),
    ('a LibreChat chat', 'local:c', ChatStorageKind.libreChat, null),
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
        final speech = await speechOfAnswer(
          runtime.container,
          chatId,
          await chats.answerFor(chatId, 'answer'),
        );
        expect(speech?.source.name, spokenBy);
      });
    }
  }

  test('an answer of a shared link that names no model is read aloud by the '
      'server it came from', () async {
    final speech = await speechOfAnswer(
      runtime.container,
      '${kSharedLinkChatIdPrefix}f',
      (content: 'The tide turns at nine.', model: null, chat: null),
    );
    expect(speech?.source.name, 'openWebUi');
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

/// A server that writes down and says whatever it is given, and tells what
/// that was.
final class _Listener {
  _Listener._(this._server);

  final HttpServer _server;
  final asked = <String>[];

  String get url => 'http://127.0.0.1:${_server.port}';

  static Future<_Listener> start() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final listener = _Listener._(server);
    server.listen(listener._answer);
    return listener;
  }

  Future<void> _answer(HttpRequest request) async {
    final path = request.uri.path;
    if (path.contains('/audio/') || path.contains('/speech/')) asked.add(path);
    await request.drain<void>();
    request.response
      ..headers.contentType = ContentType.json
      ..write(
        jsonEncode({
          'ok': true,
          'text': 'Heard.',
          'transcript': 'Heard.',
          'data_url': 'data:audio/mpeg;base64,AQID',
          'data': <Object>[],
          'auth_required': false,
        }),
      );
    await request.response.close();
  }

  Future<void> close() => _server.close(force: true);
}
