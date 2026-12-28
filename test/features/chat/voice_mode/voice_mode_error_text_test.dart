import 'package:checks/checks.dart';
import 'package:conduit/features/chat/voice_call/presentation/voice_call_launcher.dart';
import 'package:conduit/features/chat/voice_mode/voice_mode_error_text.dart';
import 'package:conduit/l10n/app_localizations_de.dart';
import 'package:conduit/l10n/app_localizations_en.dart';
import 'package:conduit_core/voice/voice_session.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final en = AppLocalizationsEn();
  final de = AppLocalizationsDe();

  String? text(
    ChatVoiceModeError? kind,
    String? message, {
    bool german = false,
  }) => voiceModeErrorText(
    german ? de : en,
    kind: kind,
    message: message,
    refusal: null,
  );

  group('voiceModeErrorText', () {
    test('says each known failure in the language of the app', () {
      check(text(ChatVoiceModeError.microphoneDenied, 'raw'))
          .equals(en.microphonePermissionDenied);
      check(text(ChatVoiceModeError.speechRecognitionDenied, 'raw'))
          .equals(en.speechRecognitionPermissionDenied);
      check(text(ChatVoiceModeError.inputUnavailable, 'raw'))
          .equals(en.voiceInputUnavailable);
      check(text(ChatVoiceModeError.voiceProviderNotSetUp, 'raw'))
          .equals(en.voiceProviderNotSetUp);
      check(text(ChatVoiceModeError.timeout, 'raw'))
          .equals(en.voiceCallStartTimeout);
      check(text(ChatVoiceModeError.noSpeech, 'raw'))
          .equals(en.voiceCallNoSpeech);
      check(text(ChatVoiceModeError.onDeviceSttPowerSave, 'raw'))
          .equals(en.voiceCallPowerSaveBlockedNoServer);
      check(text(ChatVoiceModeError.onDeviceSttPowerSaveUseServer, 'raw'))
          .equals(en.voiceCallPowerSaveBlocked);

      check(text(ChatVoiceModeError.onDeviceSttLanguageMissing, 'raw'))
          .equals(en.onDeviceSpeechLanguageMissing);

      check(text(ChatVoiceModeError.microphoneDenied, 'raw', german: true))
          .equals(de.microphonePermissionDenied);
      check(text(ChatVoiceModeError.timeout, 'raw', german: true))
          .equals(de.voiceCallStartTimeout);
      check(text(ChatVoiceModeError.onDeviceSttPowerSave, 'raw', german: true))
          .equals(de.voiceCallPowerSaveBlockedNoServer);
      check(
        voiceCallStartErrorText(
          de,
          VoiceCallStartException.refused(VoiceCallRefusal.signInRequired),
        ),
      ).equals(de.voiceCallSignInRequired);
      check(de.voiceCallStartTimeout)
          .not((it) => it.equals(en.voiceCallStartTimeout));
      check(de.voiceCallPowerSaveBlocked)
          .not((it) => it.equals(en.voiceCallPowerSaveBlocked));
    });

    test('shows text meant for the user as it is', () {
      check(text(ChatVoiceModeError.message, 'The server said no.'))
          .equals('The server said no.');
    });

    test('never prints an exception text', () {
      check(text(ChatVoiceModeError.other, 'SocketException: boom'))
          .equals(en.voiceCallFailed);
      check(text(null, 'SocketException: boom')).equals(en.voiceCallFailed);
      check(text(ChatVoiceModeError.message, '')).equals(en.voiceCallFailed);
    });

    test('is null when there is no error', () {
      check(text(null, null)).isNull();
    });
  });

  test('only words that are not the app\'s are foreign in a call that did not '
      'start', () {
    VoiceCallStartException start(ChatVoiceModeError kind, String message) =>
        VoiceCallStartException(kind: kind, message: message);
    for (final (error, foreign) in <(Object, bool)>[
      (start(ChatVoiceModeError.message, 'raw'), true),
      (start(ChatVoiceModeError.message, ''), false),
      (start(ChatVoiceModeError.timeout, 'raw'), false),
      (
        VoiceCallStartException.refused(VoiceCallRefusal.signInRequired),
        false,
      ),
      (StateError('raw'), true),
      (Exception('raw'), false),
    ]) {
      check(because: '$error', voiceCallFailure(en, error).foreign)
          .equals(foreign);
    }
  });
}
