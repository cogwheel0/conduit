import 'package:conduit_core/voice/voice_session.dart' show ChatVoiceModeError;
import 'package:meta/meta.dart';

enum RealtimeCallPhase { connecting, live, ended }

/// Whether a request the chat's model works on goes on without the user's
/// latest words: they came after what it was [given], and the voice is done
/// with them ([finished]), however that ended, without passing them on.
///
/// Everything the user says counts up; each is how far that went, and [given]
/// is null while no request runs. Each only grows, so an event that comes late
/// changes nothing.
bool requestMissesWords({
  required int latest,
  required int? given,
  required int finished,
}) => given != null && latest > given && finished >= latest;

/// The number of the next request a call hands to the chat's model: no two are
/// alike, in one call or two.
int nextRealtimeRequest() => ++_requests;
var _requests = 0;

/// What a realtime call shows: whether it is up, who is talking, what each
/// side last said, and whether the chat's model is working on something.
@immutable
final class RealtimeCallState {
  const RealtimeCallState({
    this.phase = RealtimeCallPhase.connecting,
    this.muted = false,
    this.held = false,
    this.userSpeaking = false,
    this.assistantSpeaking = false,
    this.working = false,
    this.approval = false,
    this.inputLevel = 0,
    this.outputLevel = 0,
    this.voiceModel,
    this.voice,
    this.userCaption = '',
    this.assistantCaption = '',
    this.request,
    this.stopping = false,
    this.ownReply = false,
    this.missed = false,
    this.error,
    this.errorKind = ChatVoiceModeError.other,
  });

  final RealtimeCallPhase phase;
  final bool muted;

  /// The system has the call's audio, until the call has it back.
  final bool held;
  final bool userSpeaking;
  final bool assistantSpeaking;

  /// The chat's model is answering a request the voice handed it.
  final bool working;

  /// That answer waits for the user in the chat.
  final bool approval;

  final double inputLevel;
  final double outputLevel;
  final String? voiceModel;
  final String? voice;

  /// The user's latest transcribed words.
  final String userCaption;

  /// What the voice is saying. An answer of its own stays once it was said,
  /// until somebody speaks; else there is nothing.
  final String assistantCaption;

  /// Whether the voice answered the user's latest words by itself: they went
  /// to nobody, and it finished its reply.
  final bool ownReply;

  /// [ownReply], while its words show, the call goes on and the reply is not
  /// still playing.
  bool get answeredByVoice =>
      ownReply &&
      assistantCaption.isNotEmpty &&
      !assistantSpeaking &&
      !working &&
      phase == RealtimeCallPhase.live;

  /// Whether the user's latest words went to nobody while the chat's model
  /// works on an earlier request ([requestMissesWords]).
  final bool missed;

  /// The newest request that is not over ([nextRealtimeRequest]), for
  /// [RealtimeCallEngine.stopWork]; null when there is none.
  final int? request;

  /// A stop of [request] was asked for, and it isn't known yet what came of it.
  final bool stopping;

  /// [missed], while that work goes on and the voice is not speaking.
  bool get modelMissedWords =>
      missed &&
      working &&
      !userSpeaking &&
      !assistantSpeaking &&
      phase == RealtimeCallPhase.live;

  /// Why the call ended, safe to show; null when it ended normally.
  final String? error;

  /// What the call says for [error]: [ChatVoiceModeError.message] only for
  /// a sentence of Conduit's or Open WebUI's own, never for a provider's
  /// words, which can hold prompts or keys.
  final ChatVoiceModeError errorKind;

  RealtimeCallState copyWith({
    RealtimeCallPhase? phase,
    bool? muted,
    bool? held,
    bool? userSpeaking,
    bool? assistantSpeaking,
    bool? working,
    bool? approval,
    double? inputLevel,
    double? outputLevel,
    String? voiceModel,
    String? voice,
    String? userCaption,
    String? assistantCaption,
    bool? ownReply,
    bool? missed,
    int? Function()? request,
    bool? stopping,
    String? error,
    ChatVoiceModeError? errorKind,
  }) => RealtimeCallState(
    phase: phase ?? this.phase,
    muted: muted ?? this.muted,
    held: held ?? this.held,
    userSpeaking: userSpeaking ?? this.userSpeaking,
    assistantSpeaking: assistantSpeaking ?? this.assistantSpeaking,
    working: working ?? this.working,
    approval: approval ?? this.approval,
    inputLevel: inputLevel ?? this.inputLevel,
    outputLevel: outputLevel ?? this.outputLevel,
    voiceModel: voiceModel ?? this.voiceModel,
    voice: voice ?? this.voice,
    userCaption: userCaption ?? this.userCaption,
    assistantCaption: assistantCaption ?? this.assistantCaption,
    ownReply: ownReply ?? this.ownReply,
    missed: missed ?? this.missed,
    request: request == null ? this.request : request(),
    stopping: stopping ?? this.stopping,
    error: error ?? this.error,
    errorKind: errorKind ?? this.errorKind,
  );
}

/// How long the voice waits to hear whether a request was stopped. What comes
/// later it is not told.
const stopAnswerWait = Duration(seconds: 10);

/// A realtime call's engine, whichever protocol its voice speaks.
abstract interface class RealtimeCallEngine {
  RealtimeCallState get state;

  /// Every change of [state].
  Stream<RealtimeCallState> get states;

  /// Connects and returns once the call is live. Throws with a message safe
  /// to show when it cannot start.
  /// Goes on once [audio], the first [openAudio] or a hold in its place, is
  /// through, and fails with it.
  Future<void> connect(Future<void> audio);

  void setMuted(bool muted);

  /// Stops the voice mid-sentence.
  void interrupt();

  /// Stops [request] ([RealtimeCallState.request]) and what it replaces, and
  /// nothing once it is over. The call goes on, and the voice is told once the
  /// chat has answered the stop, or [stopAnswerWait] is over.
  Future<void> stopWork(int request);

  /// While [paused], the voice stops speaking and holds its answers; it says
  /// them once the call resumes. The microphone is [setMuted]'s.
  void setPaused(bool paused);

  /// Opens the microphone and the speaker, for [connect] or before
  /// [setHeld] ends a hold. Throws when they are unavailable.
  Future<void> openAudio();

  /// While [held], the system has the audio: the microphone and the speaker
  /// are given up at once, also ones still opening, the voice stops and holds
  /// its answers, and the connection stays. Apart from [setPaused] and
  /// [setMuted], which outlast it.
  void setHeld(bool held);

  /// Completes once [end] has given up the microphone and the speaker. What
  /// it still saves or closes after that can take a while.
  Future<void> get audioEnded;

  /// Ends the call, saving what was said. Safe to call more than once:
  /// every call waits for the same ending.
  Future<void> end();
}
