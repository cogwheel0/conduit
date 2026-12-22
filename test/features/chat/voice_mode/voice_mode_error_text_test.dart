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
      check(text(ChatVoiceModeError.timeout, 'raw'))
          .equals(en.voiceCallStartTimeout);
      check(text(ChatVoiceModeError.noSpeech, 'raw'))
          .equals(en.voiceCallNoSpeech);
      check(text(ChatVoiceModeError.onDeviceSttPowerSave, 'raw'))
          .equals(en.voiceCallPowerSaveBlockedNoServer);
      check(text(ChatVoiceModeError.onDeviceSttPowerSaveUseServer, 'raw'))
          .equals(en.voiceCallPowerSaveBlocked);

      check(text(ChatVoiceModeError.microphoneDenied, 'raw', german: true))
          .equals(de.microphonePermissionDenied);
      check(text(ChatVoiceModeError.timeout, 'raw', german: true))
          .equals(de.voiceCallStartTimeout);
      check(text(ChatVoiceModeError.onDeviceSttPowerSave, 'raw', german: true))
          .equals(de.voiceCallPowerSaveBlockedNoServer);
      check(de.voiceCallStartTimeout)
          .not((it) => it.equals(en.voiceCallStartTimeout));
      check(de.voiceCallPowerSaveBlocked)
          .not((it) => it.equals(en.voiceCallPowerSaveBlocked));
    });

    test('says why a call was not let start in the language of the app', () {
      const words = {
        VoiceCallRefusal.modelRequired:
            'Wähle ein Modell, bevor du einen Sprachanruf startest.',
        VoiceCallRefusal.hermesLoading:
            'Hermes wird noch geladen. Versuch es gleich noch einmal.',
        VoiceCallRefusal.hermesUnavailable:
            'Hermes ist nicht verfügbar. Prüfe die Server-URL und den '
            'API-Schlüssel.',
        VoiceCallRefusal.directUnavailable:
            'Die ausgewählte Direktverbindung ist nicht verfügbar.',
        VoiceCallRefusal.signInRequired:
            'Melde dich an, um einen Sprachanruf zu starten.',
        VoiceCallRefusal.backendUnsupported:
            'Sprachanrufe sind in LibreChat-Chats nicht verfügbar.',
      };
      for (final refusal in VoiceCallRefusal.values) {
        check(
          because: refusal.name,
          voiceCallStartErrorText(
            de,
            VoiceCallStartException.refused(refusal),
          ),
        ).equals(words[refusal]!);
      }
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
}
