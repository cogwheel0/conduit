import 'package:checks/checks.dart';
import 'package:conduit/features/chat/services/native_stt_service.dart';
import 'package:conduit/features/chat/services/voice_input_service.dart';
import 'package:conduit_core/features/chat/server_speech/direct_server_speech.dart';
import 'package:conduit_core/features/chat/server_speech/server_speech.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:flutter_test/flutter_test.dart';

/// Set to Server, a Direct chat without a Voice Provider is heard by this
/// device. Where that can't listen either, the Voice Provider is what is
/// missing.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  for (final (chat, speech) in <(String, ServerSpeechProvider?)>[
    ('a Direct chat with no Voice Provider', const NoVoiceProvider()),
    ('a chat with no speech of its own', null),
  ]) {
    for (final preference in SttPreference.values) {
      final missing = speech != null && preference == SttPreference.serverOnly;
      test(
        '$chat, set to ${preference.name}, says '
        '${missing ? 'that it is missing' : 'what the device says'}',
        () async {
          for (final offered in [true, false]) {
            final service = _Voice(
              nativeStt: _CannotListen(offered: offered),
              serverSpeech: () => speech,
            )..updatePreference(preference);
            await service.initialize();
            final failure = await (await service.startListening()).first
                .then<Object?>((_) => null, onError: (Object error) => error);
            missing
                ? check(failure).isA<VoiceProviderNotSetUpException>()
                : check(failure).isA<VoiceInputUnavailableException>();
            await service.dispose();
          }
        },
      );
    }
  }
}

class _Voice extends VoiceInputService {
  _Voice({required super.nativeStt, required super.serverSpeech});

  @override
  bool get isSupportedPlatform => true;

  @override
  String get deviceLocaleTag => 'en-US';
}

/// A recognizer that is not there, or is [offered] and then can't start.
class _CannotListen extends NativeSttService {
  _CannotListen({required this.offered});

  final bool offered;

  @override
  bool get isSupportedPlatform => true;

  @override
  Future<NativeSttLocales> getLocales({String? deviceLocaleId}) async =>
      const NativeSttLocales(
        systemLocaleId: 'en-US',
        locales: [NativeSttLocale(localeId: 'en-US', name: 'English')],
      );

  @override
  Future<NativeSttAvailability> checkAvailability({
    String? localeId,
    bool allowOnlineFallback = true,
  }) async => NativeSttAvailability(available: offered);

  @override
  Future<Stream<NativeSttEvent>> startListening({
    String? localeId,
    bool preserveAudioSession = false,
    bool emitPartialResults = true,
    bool accumulateResults = true,
    bool allowOnlineFallback = true,
    bool emitAudio = false,
  }) async => throw const NativeSttException(
    'synthetic',
    code: 'IOS_SPEECH_UNAVAILABLE',
  );

  @override
  Future<void> stopListening() async {}
}
