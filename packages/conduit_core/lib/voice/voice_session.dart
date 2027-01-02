/// The voice session's observable state.
///
/// Pure: a phase, the text either side has produced so far, and the
/// predicates that say what the user is allowed to do next. No audio, no
/// plugins, no Flutter — which is the point. The desktop renderer and the
/// daemon need to reason about a voice turn without being able to open a
/// microphone, and the phase rules are the part that must not be
/// reimplemented per host.
///
/// This is the state half of a `VoiceSessionMachine`.
/// The transitions still live in `ChatVoiceModeController`, interleaved with
/// the resources they drive; moving them is the remaining work.
library;

import 'package:meta/meta.dart';

import 'voice_events.dart';

enum VoiceCallState {
  idle,
  connecting,
  listening,
  paused,
  processing,
  speaking,
  error,
  disconnected,
}

enum ChatVoiceModePhase {
  idle,
  starting,
  listening,
  sending,
  speaking,
  paused,
  muted,
  ending,
  ended,
  error,
}

/// Why a call shows an error, so a host can say it in the user's language
/// instead of printing an exception.
enum ChatVoiceModeError {
  /// The microphone permission is denied.
  microphoneDenied,

  /// A server should listen, but no Voice Provider is set up to transcribe
  /// ([VoiceProviderNotSetUpException]).
  voiceProviderNotSetUp,

  /// The device's recognizer does not work.
  onDeviceSttFailed,

  /// The device's recognizer does not work, and the chat's server could take
  /// the speech instead.
  onDeviceSttFailedUseServer,

  /// The language is not downloaded for the device's recognizer.
  onDeviceSttLanguageMissing,

  /// The device's recognizer was refused speech recognition.
  speechRecognitionDenied,

  /// The voice input could not be set up.
  inputUnavailable,

  /// Starting the voice services took too long.
  timeout,

  /// The recognizer heard nothing for several tries.
  noSpeech,

  /// Android Power saving mode may be blocking on-device speech recognition.
  onDeviceSttPowerSave,

  /// Power saving may be blocking it, and the chat's server could take the
  /// speech instead.
  onDeviceSttPowerSaveUseServer,

  /// The call was cut off: its connection was lost or its time was up.
  callCutOff,

  /// The voice provider set up in the app did not take the call.
  callRefused,

  /// `errorMessage` is text meant for the user, in the app's language: show it
  /// as it is. It says why a call cannot start, with what Open WebUI said on a
  /// line of its own, or why the reply failed, without a server's words.
  message,

  /// Anything else; `errorMessage` is an exception's text and is only for
  /// logs.
  other,
}

/// The kind of an [error] the voice input threw.
ChatVoiceModeError voiceInputErrorKind(Object error) => switch (error) {
  VoiceInputPowerSaveException(:final serverTakesSpeech) =>
    serverTakesSpeech
        ? ChatVoiceModeError.onDeviceSttPowerSaveUseServer
        : ChatVoiceModeError.onDeviceSttPowerSave,
  VoiceInputDeviceFailedException(:final serverTakesSpeech) =>
    serverTakesSpeech
        ? ChatVoiceModeError.onDeviceSttFailedUseServer
        : ChatVoiceModeError.onDeviceSttFailed,
  VoiceInputLanguageMissingException() =>
    ChatVoiceModeError.onDeviceSttLanguageMissing,
  VoiceInputUnavailableException() => ChatVoiceModeError.inputUnavailable,
  VoiceProviderNotSetUpException() => ChatVoiceModeError.voiceProviderNotSetUp,
  VoiceInputMicrophoneRefusedException() => ChatVoiceModeError.microphoneDenied,
  VoiceInputSpeechRefusedException() =>
    ChatVoiceModeError.speechRecognitionDenied,
  _ => ChatVoiceModeError.other,
};

enum ChatVoiceModeStartResult { started, alreadyActive, cancelled, failed }

/// Why core refused to start a call: a code each app words in its own
/// language.
enum VoiceCallRefusal {
  /// No model is chosen.
  modelRequired,

  /// None is chosen as Open WebUI's list of models could not be read: trying
  /// again may help.
  modelsUnread,

  /// Hermes's settings are still being read.
  hermesLoading,

  /// Hermes has no usable server URL or API key.
  hermesUnavailable,

  /// The chosen Direct connection is gone or turned off.
  directUnavailable,

  /// The model needs a signed-in Open WebUI account.
  signInRequired,

  /// The model's backend has no voice calls (LibreChat).
  backendUnsupported,

  /// The Open WebUI server has calls switched off for the account.
  notAllowed,

  /// Something that stays open lies over the chat, on a phone.
  chatCovered,
}

/// Something worth telling the user mid-call that does not end it.
enum ChatVoiceModeNotice {
  /// The user's words could not be made out.
  transcriptionFailed,

  /// The voice's reply stopped before it finished.
  replyIncomplete,

  /// Part of what was said could not be saved into the chat.
  transcriptNotSaved,

  /// What was said last did not go out: it waits, unsent, in its chat.
  wordsWait,

  /// The microphone button was held and let go of, and no words were heard.
  nothingHeard,

  /// The button was held as long as it can be: what was said by then went.
  holdTooLong,
}

@immutable
class ChatVoiceModeSnapshot {
  const ChatVoiceModeSnapshot({
    this.phase = ChatVoiceModePhase.idle,
    this.transcript = '',
    this.assistantPreview = '',
    bool answeredByVoice = false,
    bool modelMissedWords = false,
    bool canStopWork = false,
    this.workRequest,
    this.stoppingWork = false,
    this.waitsInChat = false,
    this.spokenResponse = '',
    this.spokenWordStart,
    this.spokenWordEnd,
    this.intensity = 0,
    this.elapsed = Duration.zero,
    this.startedAt,
    this.activeCallId,
    this.errorMessage,
    this.errorKind,
    this.refusal,
    this.isCollapsed = false,
    this.isMuted = false,
    this.holdToTalk = false,
    this.isHeld = false,
    this.isSpeaking = false,
    this.isSpeakerphoneEnabled = false,
    this.notice,
    this.noticeCount = 0,
  }) : answeredByVoice =
           answeredByVoice &&
           (phase == ChatVoiceModePhase.listening ||
               phase == ChatVoiceModePhase.muted ||
               phase == ChatVoiceModePhase.paused),
       modelMissedWords =
           modelMissedWords &&
           (phase == ChatVoiceModePhase.sending ||
               phase == ChatVoiceModePhase.muted ||
               phase == ChatVoiceModePhase.paused),
       canStopWork =
           canStopWork &&
           (phase == ChatVoiceModePhase.sending ||
               phase == ChatVoiceModePhase.speaking ||
               phase == ChatVoiceModePhase.muted ||
               phase == ChatVoiceModePhase.paused);

  final ChatVoiceModePhase phase;
  final String transcript;
  final String assistantPreview;

  /// In a realtime call, whether [assistantPreview] is the voice's own answer
  /// to the user's latest words: the chat's model was not asked. Only while
  /// the call listens or is held, so no end or failure of it has to clear this.
  final bool answeredByVoice;

  /// In a realtime call, whether the voice kept the user's latest words to
  /// itself while the chat's model works on an earlier request, which goes on.
  final bool modelMissedWords;

  /// Whether the chat's model works on a request of a realtime call, which
  /// can be stopped without ending the call.
  final bool canStopWork;

  /// The request [canStopWork] is about, for the controller's `stopWork`.
  final int? workRequest;

  /// A stop of [workRequest] was asked for already, and it isn't known yet what
  /// came of it: another one does nothing.
  final bool stoppingWork;

  /// Whether the answer waits for an approval or an answer, which the person
  /// gives in the chat.
  final bool waitsInChat;
  final String spokenResponse;
  final int? spokenWordStart;
  final int? spokenWordEnd;
  final int intensity;
  final Duration elapsed;
  final DateTime? startedAt;
  final String? activeCallId;
  final String? errorMessage;

  /// Why [errorMessage] is set; null when there is none.
  final ChatVoiceModeError? errorKind;

  /// When core refused to start the call, why; [errorMessage] is then only
  /// for logs. It goes with the error it came with: a new
  /// [errorMessage] replaces it, and clearing the error clears it.
  final VoiceCallRefusal? refusal;
  final bool isCollapsed;
  final bool isMuted;

  /// Whether the call listens while its microphone button is held, and rests
  /// muted.
  final bool holdToTalk;

  /// Whether it is being held, so that letting go still decides something.
  final bool isHeld;
  final bool isSpeaking;
  final bool isSpeakerphoneEnabled;

  /// The latest notice of the call; [noticeCount] grows with each, so the
  /// same notice twice is shown twice.
  final ChatVoiceModeNotice? notice;
  final int noticeCount;

  /// Whether the call's state line says [waitsInChat], in place of what the
  /// call does. A pause or a mute comes first.
  bool get showsWaiting =>
      waitsInChat &&
      (phase == ChatVoiceModePhase.sending ||
          phase == ChatVoiceModePhase.speaking);

  VoiceCallState get callState {
    return switch (phase) {
      ChatVoiceModePhase.idle => VoiceCallState.idle,
      ChatVoiceModePhase.starting => VoiceCallState.connecting,
      ChatVoiceModePhase.listening => VoiceCallState.listening,
      ChatVoiceModePhase.paused ||
      ChatVoiceModePhase.muted => VoiceCallState.paused,
      ChatVoiceModePhase.sending => VoiceCallState.processing,
      ChatVoiceModePhase.speaking => VoiceCallState.speaking,
      ChatVoiceModePhase.ending ||
      ChatVoiceModePhase.ended => VoiceCallState.disconnected,
      ChatVoiceModePhase.error => VoiceCallState.error,
    };
  }

  bool get showsCall => isActive || phase == ChatVoiceModePhase.error;

  bool launchSucceeded(ChatVoiceModeStartResult result) =>
      result != ChatVoiceModeStartResult.failed && isActive;

  bool get isActive {
    return switch (phase) {
      ChatVoiceModePhase.idle ||
      ChatVoiceModePhase.ended ||
      ChatVoiceModePhase.error => false,
      _ => true,
    };
  }

  bool get canPause {
    return phase == ChatVoiceModePhase.listening ||
        phase == ChatVoiceModePhase.sending ||
        phase == ChatVoiceModePhase.speaking;
  }

  bool get canResume {
    return phase == ChatVoiceModePhase.paused ||
        phase == ChatVoiceModePhase.muted;
  }

  /// Whether the assistant is currently speaking and can be interrupted.
  bool get canStopSpeaking {
    return isActive && (phase == ChatVoiceModePhase.speaking || isSpeaking);
  }

  ChatVoiceModeSnapshot copyWith({
    ChatVoiceModePhase? phase,
    String? transcript,
    String? assistantPreview,
    bool? answeredByVoice,
    bool? modelMissedWords,
    bool? canStopWork,
    int? Function()? workRequest,
    bool? stoppingWork,
    bool? waitsInChat,
    String? spokenResponse,
    bool clearSpokenResponse = false,
    int? spokenWordStart,
    int? spokenWordEnd,
    bool clearSpokenProgress = false,
    int? intensity,
    Duration? elapsed,
    DateTime? startedAt,
    bool clearStartedAt = false,
    String? activeCallId,
    bool clearActiveCallId = false,
    String? errorMessage,
    ChatVoiceModeError? errorKind,
    VoiceCallRefusal? refusal,
    bool clearErrorMessage = false,
    bool? isCollapsed,
    bool? isMuted,
    bool? holdToTalk,
    bool? isHeld,
    bool? isSpeaking,
    bool? isSpeakerphoneEnabled,
    ChatVoiceModeNotice? notice,
    int? noticeCount,
  }) {
    final inCall = ChatVoiceModeSnapshot(phase: phase ?? this.phase).isActive;
    return ChatVoiceModeSnapshot(
      phase: phase ?? this.phase,
      transcript: transcript ?? this.transcript,
      assistantPreview: assistantPreview ?? this.assistantPreview,
      answeredByVoice: answeredByVoice ?? this.answeredByVoice,
      modelMissedWords: modelMissedWords ?? this.modelMissedWords,
      canStopWork: canStopWork ?? this.canStopWork,
      workRequest: workRequest == null ? this.workRequest : workRequest(),
      stoppingWork: stoppingWork ?? this.stoppingWork,
      waitsInChat: inCall && (waitsInChat ?? this.waitsInChat),
      spokenResponse: clearSpokenResponse
          ? ''
          : spokenResponse ?? this.spokenResponse,
      spokenWordStart: clearSpokenResponse || clearSpokenProgress
          ? null
          : spokenWordStart ?? this.spokenWordStart,
      spokenWordEnd: clearSpokenResponse || clearSpokenProgress
          ? null
          : spokenWordEnd ?? this.spokenWordEnd,
      intensity: intensity ?? this.intensity,
      elapsed: elapsed ?? this.elapsed,
      startedAt: clearStartedAt ? null : startedAt ?? this.startedAt,
      activeCallId: clearActiveCallId
          ? null
          : activeCallId ?? this.activeCallId,
      errorMessage: clearErrorMessage
          ? null
          : errorMessage ?? this.errorMessage,
      errorKind: clearErrorMessage ? null : errorKind ?? this.errorKind,
      refusal: clearErrorMessage
          ? null
          : errorMessage != null
          ? refusal
          : refusal ?? this.refusal,
      isCollapsed: isCollapsed ?? this.isCollapsed,
      isMuted: isMuted ?? this.isMuted,
      holdToTalk: holdToTalk ?? this.holdToTalk,
      isHeld: isHeld ?? this.isHeld,
      isSpeaking: isSpeaking ?? this.isSpeaking,
      isSpeakerphoneEnabled:
          isSpeakerphoneEnabled ?? this.isSpeakerphoneEnabled,
      notice: notice ?? this.notice,
      noticeCount: noticeCount ?? this.noticeCount,
    );
  }
}
