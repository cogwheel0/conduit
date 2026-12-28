import 'dart:async';
import 'dart:typed_data';

import 'package:conduit_core/features/chat/server_speech/own_speech.dart';
import 'package:conduit_core/features/chat/server_speech/server_speech.dart';
import 'package:conduit_core/persistence/account_scoped_preferences.dart'
    show currentPreferenceAccountId;
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/primary_account_providers.dart'
    show primaryAccountProvider;
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:dio/dio.dart';
import 'package:riverpod/riverpod.dart';

import 'chat_speech.dart';
import 'voice_service.dart';

/// `dictation.status` and `POST /transcribe`: what dictation can use, and
/// a recording as text.
///
/// The window listens, records and finds the pauses; this is where audio
/// is turned into text off this computer's own recognizer. On the server
/// that is the chat's own backend, as the phone's core picks it
/// ([serverSpeechProviderFor]): an Open WebUI server for its models, the
/// Voice Provider for Direct and Apple models, a Hermes Desktop Gateway for
/// Hermes, a LibreChat server for its own. Audio never goes to a backend
/// the chat does not belong to. Locally it is the host's engine
/// ([VoiceService]): whisper on a computer, the system's recognizer on a
/// phone, and the audio stays on the device.
final class DictationService {
  DictationService(this._container, {required VoiceService voice})
    : _voice = voice;

  final ProviderContainer _container;
  final VoiceService _voice;

  /// Which engine dictation uses now (Settings › Voice), and what each can
  /// do for [target].
  Future<DictationStatus> status(DictationTarget target) async {
    final stored = _container.read(appSettingsProvider);
    final speech = await _speechOf(
      note: target.note,
      modelId: target.modelId,
      chatId: target.chatId,
    );
    final language = SettingsService.normalizeSttLanguageCode(
      stored.sttLanguageCode,
    );
    final unavailable = await _voice.localUnavailable(language);
    final engine = stored.sttPreference == SttPreference.deviceOnly
        ? 'device'
        : _voice.sttEngine;
    return DictationStatus(
      engine: engine,
      serverAvailable: await _transcribes(speech),
      serverSource: speech?.source.name,
      localAvailable:
          unavailable != LocalTranscriptionUnavailable.notInThisBuild,
      localReady: unavailable == null,
      localUnavailable: unavailable,
      localModel: _voice.localModelId,
      language: engine == 'local' ? _voice.localLanguage(language) : language,
      silenceMs: stored.voiceSilenceDuration,
    );
  }

  /// The account in charge and its session, read when a transcription's
  /// request begins: its audio can take a while to arrive, and the chat's model
  /// to be read.
  Object session() => (
    accounts: speechAccounts(_container.read),
    account: currentPreferenceAccountId(),
  );

  /// Whether audio sent now goes to the server of [account]: a chat's to the
  /// account that has the chats, a note's to the Open WebUI one.
  bool goesTo(String account) =>
      _container.read(primaryAccountProvider).id == account ||
      _container.read(apiServiceProvider)?.serverConfig.id == account;

  /// Whether [began] is still so for what [source] hears; none for this
  /// device's own engine.
  bool _stillSession(Object began, [ServerSpeechSource? source]) {
    final now = session() as ({SpeechAccounts accounts, String? account});
    return began is ({SpeechAccounts accounts, String? account}) &&
        sameSpeechAccount(began.accounts, now.accounts, source: source) &&
        began.account == now.account;
  }

  static const _accountChanged = RpcError(
    code: ConduitErrorCodes.sessionExpired,
    debugMessage: 'the account changed during the transcription',
    // The recording stays: Try Again sends it under its account.
    retryable: true,
  );

  /// [bytes] as text, in the saved language.
  ///
  /// [engine] is `server` or `local`; without one the saved engine, falling
  /// back to the server while whisper has no model (a download under way is
  /// no reason to go deaf). Asked for by name, whisper must be ready.
  /// Without [modelId], stored chat [chatId]'s own model says which backend.
  /// [forNote]: a note's audio, which goes to its Open WebUI server alone.
  /// [session]: the [session] its request began under, if not now.
  Future<VoiceTranscript> transcribe(
    Uint8List bytes, {
    String? contentType,
    String? engine,
    String? modelId,
    String? chatId,
    bool forNote = false,
    Object? session,
  }) async {
    if (bytes.isEmpty) {
      throw const RpcError(
        code: ConduitErrorCodes.invalidParams,
        debugMessage: 'an empty recording',
      );
    }
    final began = session ?? this.session();
    final type = (contentType ?? 'audio/wav').split(';').first.trim();
    final chosen = engine ?? _voice.sttEngine;
    if (chosen != 'server' && chosen != 'local') {
      throw RpcError(
        code: ConduitErrorCodes.invalidParams,
        debugMessage: 'no engine "$chosen"',
      );
    }
    if (chosen == 'local' && (engine != null || _voice.localReady)) {
      final here = await _voice.transcribeHere(bytes, type);
      if (!_stillSession(began)) throw _accountChanged;
      return here;
    }
    final speech = await _speechOf(
      note: forNote,
      modelId: modelId,
      chatId: chatId,
    );
    if (speech == null || !await _transcribes(speech)) {
      throw const RpcError(
        code: ConduitErrorCodes.unsupported,
        debugMessage: 'no server of its own transcribes it',
      );
    }
    // Another account has the chats since the request began: its audio goes to
    // no backend of that account's. No await between this and the send.
    if (!_stillSession(began, speech.source)) throw _accountChanged;
    final language = SettingsService.normalizeSttLanguageCode(
      _container.read(appSettingsProvider).sttLanguageCode,
    );
    try {
      final text = await speech.transcribe(
        bytes,
        fileName: 'dictation.${_extensionFor(type)}',
        mimeType: type,
        language: language,
      );
      // Nor is what was said read by that account.
      if (!_stillSession(began, speech.source)) throw _accountChanged;
      return VoiceTranscript(text: text.trim());
    } on SpeechAccountChangedException {
      throw _accountChanged;
    } on DioException catch (error) {
      if (!_stillSession(began, speech.source)) throw _accountChanged;
      throw VoiceService.rpcErrorFromDio(
        error,
        openWebUi: speech.source == ServerSpeechSource.openWebUi,
      );
    } on RpcError {
      rethrow;
    } on Object catch (error) {
      // An account that is left closes its client under the request.
      if (!_stillSession(began, speech.source)) throw _accountChanged;
      DebugLogger.warning(
        'transcription-failed',
        scope: 'daemon/dictation',
        data: <String, Object?>{
          'source': speech.source.name,
          'error': error.runtimeType.toString(),
        },
      );
      throw const RpcError(
        code: ConduitErrorCodes.serverError,
        debugMessage: 'the server could not transcribe it',
        retryable: true,
      );
    }
  }

  /// Whether [speech] transcribes: set up for it, and for an Open WebUI
  /// server, its STT engine is not the browser's.
  Future<bool> _transcribes(ServerSpeechProvider? speech) async {
    if (speech == null || !speech.canTranscribe) return false;
    if (speech.source != ServerSpeechSource.openWebUi) return true;
    return _voice.openWebUiTranscribes();
  }

  /// Whose server may hear it: the note's, else named model [modelId]'s, else
  /// the one stored chat [chatId] was saved with. None when nothing is named.
  Future<ServerSpeechProvider?> _speechOf({
    required bool note,
    String? modelId,
    String? chatId,
  }) async {
    if (note) return accountSpeech(_container.read);
    final named = modelId?.trim() ?? '';
    if (named.isNotEmpty) return speechOfModelId(_container, named);
    return chatId == null ? null : speechOfStoredChat(_container, chatId);
  }

  /// The model the app's own message box shows now, for the chat open there:
  /// asked before any wait, after which another chat may be.
  String? get openChatModel => _container.read(selectedModelProvider)?.id;

  static String _extensionFor(String type) => switch (type) {
    'audio/ogg' => 'ogg',
    'audio/wav' || 'audio/x-wav' || 'audio/wave' => 'wav',
    'audio/mp4' || 'audio/m4a' || 'audio/x-m4a' => 'm4a',
    'audio/mpeg' || 'audio/mp3' => 'mp3',
    _ => 'webm',
  };
}
