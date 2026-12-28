import '../../../l10n/app_localizations.dart';
import '../services/voice_input_service.dart';

/// What to say where dictation ended with [error], the same wherever it is
/// started; null where nothing more is known than that it failed.
String? voiceInputFailureText(AppLocalizations l10n, Object error) =>
    switch (error) {
      VoiceInputUnavailableException() => l10n.voiceInputUnavailable,
      VoiceProviderNotSetUpException() => l10n.voiceProviderNotSetUp,
      VoiceInputPowerSaveException(:final serverTakesSpeech) =>
        serverTakesSpeech
            ? l10n.voiceCallPowerSaveBlocked
            : l10n.voiceCallPowerSaveBlockedNoServer,
      VoiceInputDeviceFailedException(:final serverTakesSpeech) =>
        serverTakesSpeech
            ? l10n.onDeviceSpeechNotWorkingUseServer
            : l10n.onDeviceSpeechNotWorking,
      VoiceInputLanguageMissingException() =>
        l10n.onDeviceSpeechLanguageMissing,
      _ => null,
    };

/// What to say where dictation could not listen because of [refusal], the
/// same wherever it is started; null where nothing was refused.
///
/// [opensSettings]: only the system's Settings can turn it on again. After
/// the microphone was declined once, the next press asks again.
({String message, bool opensSettings})? voiceInputRefusalNotice(
  AppLocalizations l10n,
  VoiceInputRefusal? refusal,
) => switch (refusal) {
  VoiceInputRefusal.microphone => (
    message: l10n.microphonePermissionDenied,
    opensSettings: true,
  ),
  VoiceInputRefusal.microphoneThisTime => (
    message: l10n.microphonePermissionDenied,
    opensSettings: false,
  ),
  VoiceInputRefusal.speechRecognition => (
    message: l10n.speechRecognitionPermissionDenied,
    opensSettings: true,
  ),
  null => null,
};
