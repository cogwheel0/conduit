import 'dart:typed_data';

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

/// The samples of [wav], which must be 16 kHz mono 16-bit PCM: what the
/// bridge takes. A [FormatException] for anything else.
Uint8List pcmOfWav(Uint8List wav) {
  String tag(int at) => String.fromCharCodes(wav, at, at + 4);
  if (wav.length < 12 || tag(0) != 'RIFF' || tag(8) != 'WAVE') {
    throw const FormatException('not a WAV file');
  }
  final header = ByteData.sublistView(wav);
  var format = false;
  var at = 12;
  while (at + 8 <= wav.length) {
    final size = header.getUint32(at + 4, Endian.little);
    final body = at + 8;
    if (body + size > wav.length) {
      throw const FormatException('a WAV chunk runs past the end');
    }
    switch (tag(at)) {
      case 'fmt ':
        format =
            size >= 16 &&
            header.getUint16(body, Endian.little) == 1 &&
            header.getUint16(body + 2, Endian.little) == 1 &&
            header.getUint32(body + 4, Endian.little) == 16000 &&
            header.getUint16(body + 14, Endian.little) == 16;
        if (!format) {
          throw const FormatException('not 16 kHz mono 16-bit PCM');
        }
      case 'data' when format:
        if (size.isOdd) throw const FormatException('incomplete samples');
        return Uint8List.sublistView(wav, body, body + size);
    }
    at = body + size + size % 2;
  }
  throw const FormatException('no PCM data in the WAV file');
}
