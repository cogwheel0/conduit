import 'dart:typed_data';

import 'package:conduit_core/features/chat/composer/composer_recording_store.dart'
    show pcmOfWav;
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart'
    show LocalSpeechModel, LocalTranscriber;

import '../features/chat/services/native_stt_service.dart';

/// The phone's [LocalTranscriber]: the system's own recognizer, through the
/// bridge Flutter's saved-recording row already uses
/// ([NativeSttService.transcribeRecording]). On iOS that is SpeechAnalyzer
/// (iOS 26 and later); on Android, ML Kit's on-device speech (not in the
/// F-Droid build). Neither has a server mode on this path, so
/// `recordings.transcribe{engine: "local"}` keeps the audio on the phone.
///
/// One model, nothing to download: the system fetches its own language
/// assets, which carry no audio.
final class DeviceSpeechTranscriber extends LocalTranscriber {
  DeviceSpeechTranscriber(this._stt);

  final NativeSttService _stt;

  static const LocalSpeechModel model = LocalSpeechModel(
    id: 'device',
    name: 'On this device',
    sizeBytes: 0,
  );

  @override
  bool get available => _stt.isSupportedPlatform;

  @override
  bool get needsDownload => false;

  @override
  List<LocalSpeechModel> get models => const <LocalSpeechModel>[model];

  @override
  bool isDownloaded(String modelId) => modelId == model.id;

  @override
  int? receivedBytes(String modelId) => null;

  @override
  Future<void> download(
    String modelId, {
    required void Function() onProgress,
  }) async {}

  @override
  void delete(String modelId) {}

  @override
  void unload() {}

  @override
  Future<LocalTranscriptionUnavailable?> whyUnavailable(
    String? language,
  ) async {
    final reason = await _stt.recordingTranscriptionUnavailable(
      localeId: SettingsService.normalizeSttLanguageCode(language),
    );
    if (reason == null) return null;
    return LocalTranscriptionUnavailable.values
            .where((value) => value.name == reason)
            .firstOrNull ??
        LocalTranscriptionUnavailable.notInThisBuild;
  }

  @override
  Future<String> transcribe(
    String modelId,
    Uint8List wav, {
    String? language,
  }) => _stt.transcribeRecording(
    pcmOfWav(wav),
    localeId: SettingsService.normalizeSttLanguageCode(language),
  );
}
