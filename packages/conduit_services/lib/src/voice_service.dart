import 'dart:async';
import 'dart:collection';
import 'dart:math';
import 'dart:typed_data';

import 'package:conduit_core/features/chat/server_speech/server_speech.dart';
import 'package:conduit_core/models/backend_config.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/features/chat/server_speech/own_speech.dart'
    show
        SpeechAccountChangedException,
        SpeechAccounts,
        sameSpeechAccount,
        speechAccounts;
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:dio/dio.dart';
import 'package:riverpod/riverpod.dart';

import 'event_bus.dart';
import 'https_only_args.dart';
import 'local_transcriber.dart';
import 'settled.dart';

/// `voice.*`, `POST /transcribe` and `GET /tts/{jobId}`.
///
/// The window records and plays; this is where the server is asked. A
/// recording comes in as bytes and leaves as the server's transcription; a
/// speech job is text the window names by id, so an `<audio>` element can
/// fetch it with no credential of its own.
final class VoiceService {
  VoiceService(this._container, {EventBus? events, LocalTranscriber? local})
    : _events = events,
      _local = local;

  final ProviderContainer _container;
  final EventBus? _events;
  final Random _random = Random.secure();

  /// Transcription on this device, when the host has an engine.
  final LocalTranscriber? _local;
  String? _failedId;
  String? _failure;

  // The desktop's own keys: the phone's `sttPreference` means the phone's
  // recognizer, and defaults to it; here "local" needs a download first.
  static const String _engineKey = 'desktop_stt_engine_v1';
  static const String _modelKey = 'desktop_whisper_model_v1';

  String get _engine =>
      PreferencesStore.getString(_engineKey) == 'local' ? 'local' : 'server';

  LocalSpeechModel? get _chosenModel =>
      _localModel(PreferencesStore.getString(_modelKey) ?? '');

  LocalSpeechModel? _localModel(String id) {
    for (final model in _local?.models ?? const <LocalSpeechModel>[]) {
      if (model.id == id) return model;
    }
    return null;
  }

  /// The model local transcription would use now, if it can.
  LocalSpeechModel? get _readyModel {
    final local = _local;
    // An engine with nothing to download has one model, always there.
    if (local != null && local.available && !local.needsDownload) {
      return local.models.firstOrNull;
    }
    final model = _chosenModel;
    if (local == null ||
        !local.available ||
        model == null ||
        !local.isDownloaded(model.id)) {
      return null;
    }
    return model;
  }

  /// Speech jobs by id, oldest first. Kept after they are played, so the
  /// element can seek or replay without asking the server again, and
  /// bounded so a long call does not keep every sentence.
  final LinkedHashMap<String, _SpeechJob> _jobs =
      LinkedHashMap<String, _SpeechJob>();
  static const int _maxJobs = 64;

  /// Whether [config]'s server transcribes ([BackendConfig.transcribes]).
  static bool transcribes(BackendConfig config) => config.transcribes;

  /// Whether [config]'s server speaks. Its TTS engine `""` is the
  /// browser's voices, so only a named engine other than `web` is a yes.
  static bool speaks(BackendConfig config) =>
      switch (config.ttsProvider?.trim()) {
        null || '' || 'web' => false,
        _ => true,
      };

  AppSettingsNotifier get _notifier =>
      _container.read(appSettingsProvider.notifier);

  Future<BackendConfig?> _config() async {
    final api = _container.read(apiServiceProvider);
    if (api == null) return null;
    try {
      final cached = await readSettled(
        _container,
        backendConfigProvider.future,
      );
      if (cached != null && cached.serverId == api.serverConfig.id) {
        return cached;
      }
      // The provider answers from a cache and refreshes behind it, and
      // straight after signing in it has neither. Ask the server itself.
      return await _container
          .read(backendConfigProvider.notifier)
          .answerFor(api);
    } on Object {
      // No server, or it will not say: then it offers no voice features.
      return null;
    }
  }

  /// What Settings › Voice shows. Whether the server speaks and transcribes
  /// is asked of the server again, as its admin may have changed it since.
  /// The asking is [BackendConfigNotifier.refresh]'s, which holds the answer
  /// for the rest and drops one that arrives after the session changed; with
  /// no answer, the config held already says.
  Future<BackendConfig?> _freshConfig() async {
    try {
      await _container.read(backendConfigProvider.notifier).refresh();
    } on Object {
      // Offline, or the server will not say.
    }
    return _config();
  }

  Future<VoiceSettings> settings() async => _settings(await _freshConfig());

  /// [settings] over the server config [config].
  VoiceSettings _settings(BackendConfig? config) {
    final stored = _container.read(appSettingsProvider);
    return VoiceSettings(
      serverStt: config != null && transcribes(config),
      localStt: localAvailable,
      sttEngine: _engine,
      localModel: _chosenModel?.id,
      localReady: _readyModel != null,
      serverTts: config != null && speaks(config),
      sttLanguage: stored.sttLanguageCode,
      silenceMs: stored.voiceSilenceDuration,
      holdToTalk: stored.voiceHoldToTalk,
      autoSend: stored.voiceAutoSendFinal,
      bargeIn: stored.voiceBargeInEnabled,
      ttsEngine: stored.ttsEngine.name,
      deviceVoice: stored.ttsVoice,
      serverVoice: stored.ttsServerVoiceId,
      speed: stored.ttsSpeed,
      pitch: stored.ttsPitch,
      volume: stored.ttsVolume,
      splitOn: switch (config?.ttsSplitOn?.trim()) {
        'paragraphs' => 'paragraphs',
        'none' => 'none',
        _ => 'punctuation',
      },
    );
  }

  Future<VoiceSettings> save(VoiceSettingsEdit edit) async {
    final notifier = _notifier;
    if (edit.sttEngine case final engine?) {
      if (engine != 'server' && engine != 'local') {
        throw RpcError(
          code: ConduitErrorCodes.invalidParams,
          debugMessage: 'no engine "$engine"',
        );
      }
      await PreferencesStore.putOrKeep(_engineKey, engine);
    }
    if (edit.localModel case final id?) {
      if (_localModel(id) == null) {
        throw RpcError(
          code: ConduitErrorCodes.invalidParams,
          debugMessage: 'no model "$id"',
        );
      }
      await PreferencesStore.putOrKeep(_modelKey, id);
    }
    if (edit.clearSttLanguage) {
      await notifier.setSttLanguageCode(null);
    } else if (edit.sttLanguage case final language?) {
      await notifier.setSttLanguageCode(language);
    }
    if (edit.silenceMs case final ms?) {
      await notifier.setVoiceSilenceDuration(
        ms.clamp(
          SettingsService.minVoiceSilenceDurationMs,
          SettingsService.maxVoiceSilenceDurationMs,
        ),
      );
    }
    if (edit.holdToTalk case final value?) {
      await notifier.setVoiceHoldToTalk(value);
    }
    if (edit.autoSend case final value?) {
      await notifier.setVoiceAutoSendFinal(value);
    }
    if (edit.bargeIn case final value?) {
      await notifier.setVoiceBargeInEnabled(value);
    }
    if (edit.ttsEngine case final engine?) {
      await notifier.setTtsEngine(switch (engine) {
        'server' => TtsEngine.server,
        'device' => TtsEngine.device,
        _ => throw RpcError(
          code: ConduitErrorCodes.invalidParams,
          debugMessage: 'no engine "$engine"',
        ),
      });
    }
    if (edit.clearDeviceVoice) {
      await notifier.setTtsDeviceVoiceSelection(null, null);
    } else if (edit.deviceVoice case final voice?) {
      await notifier.setTtsDeviceVoiceSelection(voice, voice);
    }
    if (edit.clearServerVoice) {
      await notifier.setTtsServerVoiceSelection(null, null);
    } else if (edit.serverVoice case final voice?) {
      await notifier.setTtsServerVoiceSelection(voice, voice);
    }
    if (edit.speed case final speed?) {
      await notifier.setTtsSpeed(nearestTtsSpeed(speed));
    }
    if (edit.pitch case final pitch?) {
      await notifier.setTtsPitch(pitch.clamp(0.5, 2.0).toDouble());
    }
    if (edit.volume case final volume?) {
      await notifier.setTtsVolume(volume.clamp(0.0, 1.0).toDouble());
    }
    // What was saved, over the config held: a save does not wait on the
    // server.
    return _settings(await _config());
  }

  Future<VoiceVoices> voices() async {
    final config = await _config();
    if (config == null) {
      if (_container.read(apiServiceProvider) == null) {
        return const VoiceVoices();
      }
      throw const RpcError(
        code: ConduitErrorCodes.connectionFailed,
        debugMessage: 'the server did not say which voices it has',
      );
    }
    return VoiceVoices(
      voices: <VoiceOption>[
        for (final voice in config.ttsVoices)
          VoiceOption(id: voice.id, name: voice.name),
      ],
      defaultVoice: config.ttsVoice,
    );
  }

  /// Makes a job for [request]; the audio is asked for when it is played.
  Future<VoiceSpeech> speak(VoiceSpeak request) async {
    // Before any await: the text is the account's in use now.
    final session = speechAccounts(_container.read);
    final text = request.text.trim();
    if (text.isEmpty) {
      throw const RpcError(
        code: ConduitErrorCodes.invalidParams,
        debugMessage: 'nothing to say',
      );
    }
    final voice = switch (request.voice?.trim()) {
      final String chosen when chosen.isNotEmpty => chosen,
      _ =>
        _container.read(appSettingsProvider).ttsServerVoiceId ??
            (await _config())?.ttsVoice,
    };
    final chatId = request.chatId;
    final speech = chatId == null ? null : await _speechOfChat?.call(chatId);
    if (chatId != null && (speech == null || !speech.canSynthesize)) {
      throw const RpcError(
        code: ConduitErrorCodes.unsupported,
        debugMessage: "that chat's backend does not speak",
      );
    }
    // Only the Open WebUI server's own speech needs its account; a chat's
    // provider (Direct, Hermes, LibreChat) speaks without one.
    final api = speech == null ? _api() : null;
    final id = _newJobId();
    _jobs[id] = _SpeechJob(
      api != null
          ? () => api.generateSpeech(text: text, voice: voice)
          : () => speech!.synthesize(
              text,
              preferredVoice: speech.offersVoiceChoice ? voice : null,
            ),
      session,
      speech?.source,
    );
    _trim();
    return VoiceSpeech(jobId: id);
  }

  /// The speech backend of a chat's model; set once chats are up.
  Future<ServerSpeechProvider?> Function(String chatId)? _speechOfChat;

  set speechOfChat(Future<ServerSpeechProvider?> Function(String chatId) f) =>
      _speechOfChat = f;

  /// Keeps audio already made (a reading's sentence) as a job, until
  /// [forget]: it is not one of the [_maxJobs] kept for replay.
  String keep(Uint8List bytes, String mimeType) {
    final id = _newJobId();
    _jobs[id] = _SpeechJob.ready(
      bytes,
      mimeType,
      speechAccounts(_container.read),
    );
    return id;
  }

  /// Lets go of job [id].
  void forget(String id) => _jobs.remove(id);

  String _newJobId() =>
      'tts-${_random.nextInt(1 << 32).toRadixString(16)}'
      '${_random.nextInt(1 << 32).toRadixString(16)}';

  void _trim() {
    final made = _jobs.entries.where((e) => !e.value.kept).toList();
    if (made.length <= _maxJobs) return;
    for (final entry in made.take(made.length - _maxJobs)) {
      _jobs.remove(entry.key);
    }
  }

  /// The audio for job [id], generated on first request.
  Future<({Uint8List bytes, String contentType})> audio(String id) async {
    var job = _jobs[id];
    bool isOurs(_SpeechJob job) => sameSpeechAccount(
      job.session,
      speechAccounts(_container.read),
      source: job.source,
    );
    // The text is the account's it was made under: after a switch or a
    // sign-out it is spoken by no one, rather than sent to the next
    // account's server.
    if (job != null && !isOurs(job)) {
      _jobs.remove(id);
      job = null;
    }
    if (job == null) {
      throw const RpcError(
        code: ConduitErrorCodes.notFound,
        debugMessage: 'no such speech job',
      );
    }
    try {
      final result = await (job.audio ??= job.make());
      if (!isOurs(job)) throw const SpeechAccountChangedException();
      return (bytes: result.bytes, contentType: result.mimeType);
    } on DioException catch (error) {
      // A failure is not kept: playing it again asks again.
      job.audio = null;
      throw _fromDio(error);
    } on Object {
      job.audio = null;
      rethrow;
    }
  }

  /// The local engine's models, and how far any download has got.
  VoiceModels models() => VoiceModels(
    models: <VoiceModel>[
      if (_local case final local?)
        for (final model in local.models)
          VoiceModel(
            id: model.id,
            name: model.name,
            sizeBytes: model.sizeBytes,
            englishOnly: model.englishOnly,
            downloaded: local.isDownloaded(model.id),
            receivedBytes: local.receivedBytes(model.id),
          ),
    ],
    failedId: _failedId,
    failure: _failure,
  );

  void _announceModels() =>
      _events?.emit(ConduitEventSpecs.voiceChanged, models());

  /// Starts downloading model [id]; `voice.changed` says how it goes.
  VoiceModels downloadModel(String id) {
    final (local, model) = _modelOrThrow(id);
    _failedId = null;
    _failure = null;
    unawaited(
      local.download(model.id, onProgress: _announceModels).catchError((
        Object error,
      ) {
        _failedId = id;
        _failure = error is StateError ? 'checksum' : 'network';
        _announceModels();
      }),
    );
    return models();
  }

  /// Deletes model [id], or stops its download.
  VoiceModels deleteModel(String id) {
    final (local, model) = _modelOrThrow(id);
    if (local.available && _chosenModel?.id == model.id) local.unload();
    local.delete(model.id);
    _announceModels();
    return models();
  }

  (LocalTranscriber, LocalSpeechModel) _modelOrThrow(String id) {
    final local = _local;
    final model = _localModel(id);
    if (local == null || model == null) {
      throw RpcError(
        code: ConduitErrorCodes.invalidParams,
        debugMessage: 'no model "$id"',
      );
    }
    return (local, model);
  }

  /// The transcription of [bytes], in the saved language: by the active
  /// server, or with the local engine by whisper on this computer.
  Future<VoiceTranscript> transcribe(
    Uint8List bytes, {
    String? contentType,
  }) async {
    if (bytes.isEmpty) {
      throw const RpcError(
        code: ConduitErrorCodes.invalidParams,
        debugMessage: 'an empty recording',
      );
    }
    final type = (contentType ?? 'audio/webm').split(';').first.trim();
    // Local when chosen and ready; the server otherwise, as the window
    // decides too -- a model still downloading is no reason to go deaf.
    if (_engine == 'local' && _readyModel != null) {
      return _transcribeLocally(bytes, type);
    }
    final api = _api();
    try {
      final result = await api.transcribeSpeech(
        audioBytes: bytes,
        fileName: 'dictation.${_extensionFor(type)}',
        mimeType: type,
        language: _container.read(appSettingsProvider).sttLanguageCode,
      );
      final text = result['text'];
      return VoiceTranscript(text: text is String ? text.trim() : '');
    } on DioException catch (error) {
      throw _fromDio(error, recording: true);
    }
  }

  Future<VoiceTranscript> _transcribeLocally(
    Uint8List bytes,
    String type,
  ) async {
    final model = _readyModel;
    final local = _local;
    if (model == null || local == null) {
      throw const RpcError(
        code: ConduitErrorCodes.unsupported,
        debugMessage: 'no model downloaded for transcribing here',
      );
    }
    if (!type.contains('wav')) {
      throw RpcError(
        code: ConduitErrorCodes.invalidParams,
        debugMessage: 'local transcription takes 16 kHz WAV, not $type',
      );
    }
    final language = _container.read(appSettingsProvider).sttLanguageCode;
    try {
      final text = await local.transcribe(
        model.id,
        bytes,
        language: localLanguage(language),
      );
      return VoiceTranscript(text: text);
    } on FormatException catch (error) {
      throw RpcError(
        code: ConduitErrorCodes.invalidParams,
        debugMessage: error.message,
      );
    } on Object catch (error) {
      throw RpcError(
        code: ConduitErrorCodes.serverError,
        debugMessage: 'local transcription: $error',
      );
    }
  }

  // What dictation (`dictation.*`, `recordings.*`) asks of the local
  // engine; the window chooses the engine, and the server's side is the
  // chat's own backend there.

  /// `server`, or `local` for whisper on this computer.
  String get sttEngine => _engine;

  /// Whether this host transcribes on the device.
  bool get localAvailable => _local?.available ?? false;

  /// Whether whisper can transcribe now: the library and the chosen model.
  bool get localReady => _readyModel != null;

  /// The language the local engine listens in when [chosen] is the saved one:
  /// a model that hears only English takes no other. Null: it finds it itself.
  String? localLanguage(String? chosen) =>
      _readyModel?.englishOnly ?? false ? 'en' : chosen;

  /// Why the local engine cannot transcribe [language] here now; null when
  /// it can.
  Future<LocalTranscriptionUnavailable?> localUnavailable(
    String? language,
  ) async {
    final local = _local;
    if (local == null || !local.available) {
      return LocalTranscriptionUnavailable.notInThisBuild;
    }
    final reason = await local.whyUnavailable(language);
    if (reason != null) return reason;
    return _readyModel == null
        ? LocalTranscriptionUnavailable.needsModel
        : null;
  }

  /// The whisper model chosen, by id.
  String? get localModelId => _chosenModel?.id;

  /// Whether the account's Open WebUI server transcribes (its STT engine is
  /// not the browser's).
  Future<bool> openWebUiTranscribes() async {
    final config = await _config();
    return config != null && transcribes(config);
  }

  /// [bytes] (16 kHz WAV), transcribed by whisper on this computer.
  Future<VoiceTranscript> transcribeHere(Uint8List bytes, String type) =>
      _transcribeLocally(bytes, type);

  /// How a server's refusal of a recording reads on the wire; [openWebUi]
  /// when it is the account's Open WebUI server's.
  static RpcError rpcErrorFromDio(
    DioException error, {
    required bool openWebUi,
  }) => _fromDio(error, recording: openWebUi);

  ApiService _api() {
    final api = _container.read(apiServiceProvider);
    if (api == null) {
      throw const RpcError(
        code: ConduitErrorCodes.unauthenticated,
        debugMessage: 'voice goes through a server; sign in first',
      );
    }
    return api;
  }

  static String _extensionFor(String type) => switch (type) {
    'audio/ogg' => 'ogg',
    'audio/wav' || 'audio/x-wav' || 'audio/wave' => 'wav',
    'audio/mp4' || 'audio/m4a' || 'audio/x-m4a' => 'm4a',
    'audio/mpeg' || 'audio/mp3' => 'mp3',
    _ => 'webm',
  };

  static RpcError _fromDio(DioException error, {bool recording = false}) {
    final status = error.response?.statusCode;
    return switch (status) {
      401 => const RpcError(code: ConduitErrorCodes.sessionExpired),
      403 => const RpcError(code: ConduitErrorCodes.unauthorized),
      _ => RpcError(
        code: status == null
            ? ConduitErrorCodes.connectionFailed
            : ConduitErrorCodes.serverError,
        args: <String, String>{
          'status': '${status ?? ''}',
          if (recording) ...httpsOnlyArgs(error),
        },
        debugMessage: error.message,
        retryable: true,
      ),
    };
  }
}

final class _SpeechJob {
  _SpeechJob(this.make, this.session, this.source) : kept = false;

  _SpeechJob.ready(Uint8List bytes, String mimeType, this.session)
    : make = (() => Future.value((bytes: bytes, mimeType: mimeType))),
      source = null,
      kept = true {
    audio = make();
  }

  /// Asks for the audio; again after a failure.
  final Future<({Uint8List bytes, String mimeType})> Function() make;

  /// Audio a reading made, kept until it lets go.
  final bool kept;

  /// The accounts it was made under.
  final SpeechAccounts session;

  /// Who says it; none for Open WebUI, and for audio already made, which is
  /// given to nobody any more.
  final ServerSpeechSource? source;
  Future<({Uint8List bytes, String mimeType})>? audio;
}
