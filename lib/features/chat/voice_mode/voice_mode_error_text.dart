import 'package:conduit_core/voice/voice_session.dart';

import '../../../l10n/app_localizations.dart';
import '../voice_call/presentation/voice_call_launcher.dart';

/// The text a voice call error shows, in the user's language.
///
/// [kind] says why the call failed, and [refusal] why it was not let start;
/// [message] is only shown as it is for
/// [ChatVoiceModeError.message], which carries text meant for the user.
/// Anything else (including an error with no kind) never prints [message],
/// which for those is an exception's text kept for logs.
///
/// Null when there is no error to show ([message] null and no [kind]).
String? voiceModeErrorText(
  AppLocalizations l10n, {
  required ChatVoiceModeError? kind,
  required String? message,
  required VoiceCallRefusal? refusal,
}) {
  if (refusal != null) return _refusalText(l10n, refusal);
  if (kind == null && message == null) return null;
  return switch (kind) {
    ChatVoiceModeError.microphoneDenied => l10n.microphonePermissionDenied,
    ChatVoiceModeError.speechRecognitionDenied =>
      l10n.speechRecognitionPermissionDenied,
    ChatVoiceModeError.inputUnavailable => l10n.voiceInputUnavailable,
    ChatVoiceModeError.voiceProviderNotSetUp => l10n.voiceProviderNotSetUp,
    ChatVoiceModeError.timeout => l10n.voiceCallStartTimeout,
    ChatVoiceModeError.noSpeech => l10n.voiceCallNoSpeech,
    ChatVoiceModeError.onDeviceSttPowerSave =>
      l10n.voiceCallPowerSaveBlockedNoServer,
    ChatVoiceModeError.onDeviceSttPowerSaveUseServer =>
      l10n.voiceCallPowerSaveBlocked,
    ChatVoiceModeError.onDeviceSttFailed => l10n.onDeviceSpeechNotWorking,
    ChatVoiceModeError.onDeviceSttFailedUseServer =>
      l10n.onDeviceSpeechNotWorkingUseServer,
    ChatVoiceModeError.onDeviceSttLanguageMissing =>
      l10n.onDeviceSpeechLanguageMissing,
    ChatVoiceModeError.callCutOff => l10n.answerErrorCallCutOff,
    ChatVoiceModeError.callRefused => l10n.answerErrorCallRefused,
    ChatVoiceModeError.message when message != null && message.isNotEmpty =>
      message,
    ChatVoiceModeError.message ||
    ChatVoiceModeError.other ||
    null => l10n.voiceCallFailed,
  };
}

/// The text a call that did not start shows, in the user's language.
String voiceCallStartErrorText(
  AppLocalizations l10n,
  VoiceCallStartException error,
) => voiceModeErrorText(
  l10n,
  kind: error.kind,
  message: error.message,
  refusal: error.refusal,
)!;

/// What a voice call that did not start for [error] says, and whether the
/// words can be any length, as a server's or the system's.
({String text, bool foreign}) voiceCallFailure(
  AppLocalizations l10n,
  Object error,
) => switch (error) {
  VoiceCallStartException(:final kind, :final message, :final refusal) => (
    text: voiceCallStartErrorText(l10n, error),
    foreign:
        kind == ChatVoiceModeError.message &&
        refusal == null &&
        message.isNotEmpty,
  ),
  StateError(:final message) => (text: message, foreign: true),
  _ => (text: l10n.errorMessage, foreign: false),
};

String _refusalText(AppLocalizations l10n, VoiceCallRefusal refusal) =>
    switch (refusal) {
      VoiceCallRefusal.modelRequired => l10n.voiceCallModelRequired,
      VoiceCallRefusal.modelsUnread => l10n.voiceCallModelsUnread,
      VoiceCallRefusal.hermesLoading => l10n.voiceCallHermesLoading,
      VoiceCallRefusal.hermesUnavailable => l10n.voiceCallHermesUnavailable,
      VoiceCallRefusal.directUnavailable => l10n.voiceCallDirectUnavailable,
      VoiceCallRefusal.signInRequired => l10n.voiceCallSignInRequired,
      VoiceCallRefusal.backendUnsupported => l10n.voiceCallLibreChatUnavailable,
      VoiceCallRefusal.notAllowed => l10n.voiceCallNotAllowed,
      VoiceCallRefusal.chatCovered => l10n.closeWhatIsOpenFirst,
    };

/// The text a call notice shows, in the user's language.
String voiceModeNoticeText(AppLocalizations l10n, ChatVoiceModeNotice notice) =>
    switch (notice) {
      ChatVoiceModeNotice.transcriptionFailed =>
        l10n.voiceCallNoticeTranscriptionFailed,
      ChatVoiceModeNotice.replyIncomplete => l10n.voiceCallNoticeReplyIncomplete,
      ChatVoiceModeNotice.nothingHeard => l10n.voiceCallNoticeNothingHeard,
      ChatVoiceModeNotice.holdTooLong => l10n.voiceCallNoticeHoldTooLong,
      ChatVoiceModeNotice.wordsWait => l10n.voiceCallNoticeWordsWait,
      ChatVoiceModeNotice.transcriptNotSaved =>
        l10n.voiceCallNoticeTranscriptNotSaved,
    };
