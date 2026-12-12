import 'dart:typed_data';

import 'package:conduit/features/chat/services/native_stt_service.dart';
import 'package:conduit/platform/device_speech_transcriber.dart';
import 'package:conduit_core/features/chat/composer/composer_recording_store.dart'
    show pcm16Wav;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:flutter_test/flutter_test.dart';

/// The bridge as the phone's transcriber sees it: what it is handed, and
/// the reason it gives.
class _FakeStt extends NativeSttService {
  String? reason;
  final List<({Uint8List pcm, String? localeId})> transcribed = [];
  final List<String?> askedFor = [];

  @override
  bool get isSupportedPlatform => true;

  @override
  Future<String?> recordingTranscriptionUnavailable({String? localeId}) async {
    askedFor.add(localeId);
    return reason;
  }

  @override
  Future<String> transcribeRecording(Uint8List pcm, {String? localeId}) async {
    transcribed.add((pcm: pcm, localeId: localeId));
    return 'Words said here.';
  }
}

void main() {
  late _FakeStt stt;
  late DeviceSpeechTranscriber transcriber;

  setUp(() {
    stt = _FakeStt();
    transcriber = DeviceSpeechTranscriber(stt);
  });

  test('a saved recording reaches the device recognizer as its own samples, '
      'in the saved language', () async {
    final pcm = Uint8List.fromList(List<int>.generate(3200, (i) => i % 251));
    final text = await transcriber.transcribe(
      DeviceSpeechTranscriber.model.id,
      pcm16Wav(pcm),
      language: 'pt_BR',
    );
    expect(text, 'Words said here.');
    expect(stt.transcribed.single.pcm, pcm);
    expect(stt.transcribed.single.localeId, 'pt');
  });

  test('audio the recognizer does not take is refused before the bridge', () {
    final wav = pcm16Wav(Uint8List(64));
    // 44.1 kHz instead of 16 kHz.
    ByteData.sublistView(wav).setUint32(24, 44100, Endian.little);
    expect(
      () => transcriber.transcribe('device', wav),
      throwsA(isA<FormatException>()),
    );
    expect(
      () => transcriber.transcribe('device', Uint8List.fromList([1, 2, 3])),
      throwsA(isA<FormatException>()),
    );
    expect(stt.transcribed, isEmpty);
  });

  test('the bridge says why it cannot run, as the wire names it', () async {
    expect(await transcriber.whyUnavailable('de-DE'), isNull);
    expect(stt.askedFor.single, 'de');
    for (final reason in LocalTranscriptionUnavailable.values) {
      stt.reason = reason.name;
      expect(await transcriber.whyUnavailable(null), reason);
    }
    // A reason this build does not know reads as nothing to run here.
    stt.reason = 'somethingNew';
    expect(
      await transcriber.whyUnavailable(null),
      LocalTranscriptionUnavailable.notInThisBuild,
    );
  });
}
