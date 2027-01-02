import 'package:freezed_annotation/freezed_annotation.dart';

part 'calls.freezed.dart';
part 'calls.g.dart';

/// Where a voice call is: the phone's `ChatVoiceModePhase`.
enum CallPhase {
  idle,
  starting,
  listening,

  /// The user's words went to the chat; the answer is on its way.
  sending,
  speaking,
  paused,
  muted,
  ending,
  ended,
  error,
}

/// How a call runs: turn by turn (`standard`: listen, send, speak the
/// answer), or with a realtime voice that hears and speaks as the call goes.
enum CallMode { standard, realtime }

/// Why a call shows an error: the phone's `ChatVoiceModeError`. Only
/// [message] carries text meant for the user ([CallState.error]); the window
/// says the others in its own words.
enum CallErrorKind {
  microphoneDenied,
  inputUnavailable,
  timeout,
  noSpeech,

  /// The call was cut off: its connection was lost or its time was up.
  callCutOff,

  /// The voice provider set up in the app did not take the call.
  callRefused,
  message,
  other,
}

/// Something worth telling the user mid-call that does not end it: the
/// phone's `ChatVoiceModeNotice`.
enum CallNotice {
  transcriptionFailed,
  replyIncomplete,
  transcriptNotSaved,

  /// The call was held to talk, and no words were heard.
  nothingHeard,

  /// It was held as long as it can be: what was said by then went.
  holdTooLong,

  /// What was said over an answer didn't go out, and waits unsent in the
  /// call's chat.
  wordsWait,
}

/// What the end of a press on the microphone, by its button or its key, means:
/// the core's `HoldToTalkEnd`, by the cases of its `hold_to_talk.json`.
enum CallHoldEnd {
  /// A tap: the call mutes, or listens on.
  tap,

  /// What was said goes.
  send,

  /// What was said is thrown away.
  discard,

  /// As [discard], too short to have been a hold: all is as before.
  undo,
}

/// Why a call is Standard although Settings › Voice chose Realtime: the
/// core's `RealtimeCallBlock`, or `noAudio` when the window has no realtime
/// audio.
enum CallStandardReason {
  standardChosen,
  temporaryChat,
  unsupportedBackend,
  voiceProviderIncomplete,
  serverRealtimeOff,
  callNotPermitted,
  noSessionToken,
  hermesVoiceLiveOff,
  noAudio,

  /// The chat's Hermes session is on another saved connection than the one
  /// in use; the call's first words offer to switch.
  hermesOtherConnection,
}

/// Why core refused to start a call (the core's `VoiceCallRefusal`), for
/// the window to word in its own language.
enum CallRefusal {
  modelRequired,
  hermesLoading,
  hermesUnavailable,
  directUnavailable,
  signInRequired,

  /// The model's backend has no voice calls (LibreChat).
  backendUnsupported,
}

/// The call now: what `calls.changed` carries and every `calls.*` answers.
/// There is at most one call at a time, app-wide.
@freezed
abstract class CallState with _$CallState {
  const factory CallState({
    @Default(CallPhase.idle) CallPhase phase,

    /// Each call's own number; 0 before the first.
    @Default(0) int call,
    CallMode? mode,

    /// The call's chat. Null for a call that started a new chat until its
    /// first turn has given the chat an id.
    String? chatId,
    String? modelId,
    String? modelName,

    /// What the user is saying, or said last.
    @Default('') String transcript,

    /// What is being said: the sentence of the chat's answer the Mac says
    /// now in a Standard call (the answer so far before it speaks), the
    /// voice's caption in a realtime one.
    @Default('') String reply,

    /// In a realtime call, whether [reply] is the voice's own answer to what
    /// the user said last: the chat's model was not asked, so nothing it says
    /// was done was. False while the voice still speaks.
    @Default(false) bool answeredByVoice,

    /// In a realtime call, whether the voice kept what the user said last to
    /// itself while the chat's model works on an earlier request, which goes
    /// on unchanged. False while somebody speaks.
    @Default(false) bool modelMissedWords,

    /// Whether the chat's model works on a request of a realtime call:
    /// `calls.stopWork` stops it and no other answer, and the call goes on.
    @Default(false) bool canStopWork,

    /// The request [canStopWork] is about ([CallStopWork.request]).
    int? workRequest,

    /// Whether the answer waits for an approval or an answer, which the
    /// person gives in the chat. The state line says so in place of [phase],
    /// and opens the chat.
    @Default(false) bool waitsInChat,

    /// The meter, 0 to 1: the microphone while listening, the voice while
    /// it speaks (realtime).
    @Default(0.0) double level,
    @Default(false) bool muted,

    /// Whether the call rests muted and listens while it is held
    /// (`calls.beginTalking`), and whether it is [held] now: letting go still
    /// decides something.
    @Default(false) bool holdToTalk,
    @Default(false) bool held,
    @Default(false) bool canPause,
    @Default(false) bool canResume,

    /// When the call started, in milliseconds since the epoch.
    int? startedAtMs,
    CallErrorKind? errorKind,

    /// The error's text: for the user when [errorKind] is `message`, else
    /// only for the log.
    String? error,

    /// The latest notice; [noticeCount] grows with each, so the same
    /// notice twice is shown twice.
    CallNotice? notice,
    @Default(0) int noticeCount,

    /// Why a call that could have been realtime runs Standard.
    CallStandardReason? standardReason,

    /// With [errorKind] `message`: why core would not start the call, when
    /// that is the error ([error] is then null).
    CallRefusal? refusal,
  }) = _CallState;

  factory CallState.fromJson(Map<String, dynamic> json) =>
      _$CallStateFromJson(json);
}

/// Params for `calls.stopWork`: the request as the window shows it
/// ([CallState.workRequest]). Once it is over, nothing is stopped.
@freezed
abstract class CallStopWork with _$CallStopWork {
  const factory CallStopWork({required int request}) = _CallStopWork;

  factory CallStopWork.fromJson(Map<String, dynamic> json) =>
      _$CallStopWorkFromJson(json);
}

/// Params for `calls.endTalking`.
@freezed
abstract class CallEndTalking with _$CallEndTalking {
  const factory CallEndTalking({required CallHoldEnd end}) = _CallEndTalking;

  factory CallEndTalking.fromJson(Map<String, dynamic> json) =>
      _$CallEndTalkingFromJson(json);
}

/// Params for `calls.start`: a call in chat [chatId], or in a new chat
/// (with [model], in [folderId], [temporary] as the new chat would be).
@freezed
abstract class CallStart with _$CallStart {
  const factory CallStart({
    String? chatId,

    /// The model a new chat's call talks to; the chat's own otherwise.
    String? model,
    String? folderId,
    @Default(false) bool temporary,

    /// As [SendTurn.earlierMessages], for a call in such a chat.
    String? earlierMessages,
  }) = _CallStart;

  factory CallStart.fromJson(Map<String, dynamic> json) =>
      _$CallStartFromJson(json);
}

/// What `calls.command` asks the window to do for the call.
enum CallCommandKind {
  /// Whether the microphone may be used (asking the user if never asked):
  /// answered with [CallReport.value].
  permission,

  /// Listen as dictation does (Settings › Voice's engine and pause), for
  /// listen [CallCommand.listen], reporting words, the meter and the end.
  /// [CallCommand.continuous]: after each pause, listen again until
  /// stopped, so the user can talk over the answer (barge-in).
  listen,

  /// Stop listen [CallCommand.listen] and drop what it heard.
  stopListen,

  /// Stop listen [CallCommand.listen] at a mute, and still report the words
  /// said in it, then its end. Another listen may begin before they come.
  finishListen,

  /// From now on [CallCommand.throughPauses] says whether a pause ends an
  /// utterance of listen [CallCommand.listen]. Once it does again, a pause is
  /// counted from there.
  listenThrough,

  /// Open the realtime audio: the microphone and the speaker on one
  /// echo-cancelled engine, over `WS` [CallCommand.path]. Answered once
  /// the audio runs, or with why it cannot.
  audioStart,

  /// Close the realtime audio, or the WebRTC peer, at [CallCommand.path].
  audioStop,

  /// Open the realtime voice's WebRTC peer (Hermes GPT-Live): the
  /// microphone with echo cancellation, the voice played, and a data channel
  /// for the voice's events, driven over `WS` [CallCommand.path]. Answered
  /// once the peer is ready to make its offer, or with why it cannot.
  webRtcStart,
}

/// Payload of `calls.command`. Answered with `calls.report` naming [id].
@freezed
abstract class CallCommand with _$CallCommand {
  const factory CallCommand({
    required int id,
    required CallCommandKind kind,

    /// The listen this is about: its reports name it, so a stopped one's
    /// late reports are told apart.
    @Default(0) int listen,
    @Default(false) bool continuous,

    /// With [CallCommandKind.listen] and [CallCommandKind.listenThrough]: no
    /// pause, and no wait for the first word, ends an utterance, as the call is
    /// held to talk. It goes on until the listen is stopped or finished.
    @Default(false) bool throughPauses,

    /// The model whose backend transcribes (server speech).
    String? modelId,

    /// The realtime audio's (or WebRTC peer's) WebSocket path on the daemon.
    String? path,
  }) = _CallCommand;

  factory CallCommand.fromJson(Map<String, dynamic> json) =>
      _$CallCommandFromJson(json);
}

/// What a [CallReport] tells, besides answering a command.
enum CallReportKind {
  /// The words so far ([CallReport.text]); [CallReport.done]: the last of
  /// one utterance.
  words,

  /// The meter, [CallReport.level] 0 to 1.
  level,

  /// The listen ended (nothing more comes for it).
  ended,

  /// The listen could not go on: [CallReport.failure].
  failed,
}

/// Why a listen failed, as the window's dictation says it.
enum CallListenFailure {
  microphoneDenied,
  speechDenied,
  notOnThisMac,
  serverUnavailable,
  whisperNeedsModel,
  transcriptionFailed,

  /// A Direct or Apple chat, with no Voice Provider set up to transcribe.
  voiceProviderNotSetUp,
}

/// Params for `calls.report`: a command's answer ([id]) and/or what a
/// listen did ([kind]).
@freezed
abstract class CallReport with _$CallReport {
  const factory CallReport({
    /// The command answered, if any.
    int? id,
    @Default(true) bool ok,
    String? error,
    bool? value,
    CallReportKind? kind,
    @Default(0) int listen,
    String? text,
    @Default(false) bool done,
    double? level,
    CallListenFailure? failure,

    /// With [CallReportKind.words], the language this computer's own
    /// recognizer listened in (`de-DE`). Null for words of a server.
    String? language,
  }) = _CallReport;

  factory CallReport.fromJson(Map<String, dynamic> json) =>
      _$CallReportFromJson(json);
}
