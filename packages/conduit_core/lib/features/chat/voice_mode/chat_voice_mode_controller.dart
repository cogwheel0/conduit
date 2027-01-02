/// The voice-call ("voice mode") controller: the turn-taking state machine
/// behind the voice-call surface.
///
/// Moved from the app's `lib/features/chat/voice_mode/` so the call logic is
/// tested without Flutter. Everything it touches that belongs to a host (the recognizer, the speech engine, the system call UI,
/// the audio session, the background lease, platform permissions) is a port
/// in `voice_mode_ports.dart`, bound by the app's composition root.
library;

import 'dart:async';
import 'dart:collection';

import 'package:clock/clock.dart';
import 'package:meta/meta.dart';
import 'package:riverpod/misc.dart' show Override;
import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/features/direct_connections/providers/direct_mcp_rest.dart';
import 'package:conduit_core/auth/messages_on_their_way.dart';
import 'package:conduit_core/l10n/core_strings_locale.dart'
    show coreStringsProvider;
import 'package:conduit_core/features/hermes/services/hermes_answer_text.dart'
    show answerWordsToSpeak, endsWithQuestionOfHermes;
import 'package:conduit_core/voice/hold_to_talk.dart';
import 'package:conduit_core/voice/voice_session.dart';
import 'package:conduit_core/voice/recorder_ownership.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/model.dart';

import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show
        activeConversationProvider,
        isActiveConversationInPlaceRemap,
        selectedModelProvider,
        socketServiceProvider;

import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_core/services/socket_service.dart'
    show SocketBackgroundActivityLease, SocketService;

import 'package:conduit_core/utils/debug_logger.dart';

import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/providers/openwebui_chat_prompt_provider.dart'
    show openWebUiAsksHereProvider;
import 'package:conduit_core/features/chat/realtime_call/bridge_call_engine.dart';
import 'package:conduit_core/features/chat/realtime_call/bridge_call_host.dart';
import 'package:conduit_core/features/chat/realtime_call/gpt_live_call_engine.dart';
import 'package:conduit_core/features/chat/realtime_call/chat_bridge_call_host.dart';
import 'package:conduit_core/features/chat/realtime_call/realtime_bridge_transport.dart';
import 'package:conduit_core/features/chat/realtime_call/realtime_call_availability.dart';
import 'package:conduit_core/features/chat/realtime_call/realtime_call_audio.dart';
import 'package:conduit_core/features/chat/realtime_call/realtime_call_state.dart';
import 'package:conduit_core/features/chat/voice_call/voice_call_eligibility.dart';
import 'package:conduit_core/features/chat/voice_mode/asks_back.dart';
import 'package:conduit_core/features/chat/voice_mode/chat_voice_microphone.dart';
import 'package:conduit_core/features/chat/voice_mode/chat_voice_send.dart';
import 'package:conduit_core/features/chat/services/answer_error_words.dart';
import 'package:conduit_core/features/chat/services/answer_waits.dart';
import 'package:conduit_core/features/chat/voice_mode/chat_voice_speech.dart';
import 'package:conduit_core/features/chat/voice_mode/filler_sounds.dart';
import 'package:conduit_core/features/chat/voice_mode/reply_echo.dart';
import 'package:conduit_core/features/chat/voice_mode/voice_call_account.dart';
import 'package:conduit_core/features/chat/voice_mode/voice_mode_ports.dart';


export 'package:conduit_core/voice/hold_to_talk.dart';
export 'package:conduit_core/voice/voice_session.dart';
export 'package:conduit_core/features/chat/voice_mode/voice_mode_ports.dart';

part 'chat_voice_call_microphone.dart';
part 'chat_voice_hold.dart';
part 'chat_voice_one_answer.dart';

final class _ChatVoiceModeStartCancelled implements Exception {
  const _ChatVoiceModeStartCancelled();
}

/// A start failure with a known [kind], so the panel can say why in the
/// user's language. [toString] stays the log text.
final class _ChatVoiceModeFailure implements Exception {
  const _ChatVoiceModeFailure(this.kind, this.message);

  final ChatVoiceModeError kind;
  final String message;

  @override
  String toString() => message;
}

ChatVoiceModeError _errorKindOf(Object error) => switch (error) {
  _ChatVoiceModeFailure(:final kind) => kind,
  _ => voiceInputErrorKind(error),
};

/// Where a realtime call in [callChatId] stands once [nextChatId] is open.
/// It follows only its own chat: the one its first send created
/// ([createdByCall]), and that chat's server id given in place ([remapped]).
/// Any other chat, or none, ends it.
@visibleForTesting
({bool ends, String? chatId}) realtimeCallChatAfter(
  String? callChatId,
  String? nextChatId, {
  bool createdByCall = false,
  bool remapped = false,
}) {
  if (nextChatId == callChatId) return (ends: false, chatId: callChatId);
  if (nextChatId != null &&
      ((callChatId == null && createdByCall) || remapped)) {
    return (ends: false, chatId: nextChatId);
  }
  return (ends: true, chatId: callChatId);
}

final chatVoiceModeControllerProvider =
    NotifierProvider<ChatVoiceModeController, ChatVoiceModeSnapshot>(
      ChatVoiceModeController.new,
    );

/// What a chat session scope makes afresh for a call in its chat: the
/// controller, and the admission and realtime voice it reads, which follow
/// the scope's selected model and conversation rather than the root's. A
/// host with several chats live (the desktop daemon) runs a call in the
/// scope of the chat it is in; mobile never opens a scope.
List<Override> chatSessionScopedVoiceOverrides() => <Override>[
  chatVoiceModeControllerProvider.overrideWith(ChatVoiceModeController.new),
  ...chatSessionScopedVoiceCallEligibilityOverrides(),
  ...chatSessionScopedRealtimeCallOverrides(),
];

@visibleForTesting
final chatVoiceModeServiceLifecycleTimeoutProvider = Provider<Duration>((ref) {
  return const Duration(seconds: 30);
});

final _chatVoiceModeServiceLifecycleGateProvider =
    Provider<_ChatVoiceModeServiceLifecycleGate>((ref) {
      return _ChatVoiceModeServiceLifecycleGate(
        timeout: ref.watch(chatVoiceModeServiceLifecycleTimeoutProvider),
      );
    });

class _ChatVoiceModeServiceLifecycleGate {
  _ChatVoiceModeServiceLifecycleGate({required Duration timeout})
    : _timeout = timeout;

  final Duration _timeout;
  Future<void> _tail = Future<void>.value();

  Future<T> runExclusive<T>(Future<T> Function() operation) =>
      _runExclusive(operation, keepQueuedAfterTimeout: false);

  Future<void> runCleanupExclusive(Future<void> Function() operation) =>
      _runExclusive(operation, keepQueuedAfterTimeout: true);

  Future<T> _runExclusive<T>(
    Future<T> Function() operation, {
    required bool keepQueuedAfterTimeout,
  }) {
    var started = false;
    var cancelledBeforeStart = false;
    final rawResult = _tail.then<T>((_) {
      if (cancelledBeforeStart) {
        throw TimeoutException(
          'Voice service lifecycle operation expired while queued',
          _timeout,
        );
      }
      started = true;
      return operation();
    });

    // Preserve the raw operation as the serialization tail. A Future timeout
    // does not cancel its source, so advancing the tail to the bounded wrapper
    // would let stale teardown overlap a replacement using the same services.
    _tail = rawResult.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return rawResult.timeout(
      _timeout,
      onTimeout: () {
        // An expired user operation must not start later merely because the
        // operation ahead of it settles. Mandatory cleanup is different: its
        // caller may stop waiting, but the raw cleanup must remain in the tail
        // so captured platform resources are eventually released in order.
        if (!started && !keepQueuedAfterTimeout) {
          cancelledBeforeStart = true;
        }
        throw TimeoutException(
          started
              ? 'Voice service lifecycle operation timed out'
              : 'Timed out waiting for voice service lifecycle ownership',
          _timeout,
        );
      },
    );
  }
}

class ChatVoiceModeController extends Notifier<ChatVoiceModeSnapshot> {
  static const Duration _backgroundKeepAliveInterval = Duration(minutes: 5);

  /// How long the end of a reply still counts as echo once it has played. A
  /// recognizer finalizes an utterance after a pause: iOS 1.2 s after the
  /// last word, Android after its own end-of-speech silence of up to about
  /// 2 s, and the result then has to arrive.
  static const Duration _finishedReplyEchoWindow = Duration(seconds: 3);

  /// The same for a still caption, which Android's bridge ends only after
  /// 2.5 s (`STILL_CAPTION_MS`).
  static const Duration _stillCaptionEchoWindow = Duration(seconds: 4);

  Future<void> _serial = Future<void>.value();
  int _token = 0;
  int _stopRequestGeneration = 0;
  bool _disposed = false;

  /// Who holds the call audio every chat shares: the microphone input, the
  /// audio session, the background lease and the speech engine's call
  /// route. The root's, never a scope's.
  RecorderOwnership? _sharedAudio;

  /// Whether a call of this controller took the shared call audio and has
  /// not given it back. Another chat's call, or read aloud, may hold it
  /// otherwise: a controller that never had it leaves it alone.
  bool get _holdsSharedAudio => _sharedAudio?.owns(this) ?? false;

  /// Whether a call is still to be taken down. The microphone counts also once
  /// the panel is closed: a clean-up that End Call overtook leaves it held.
  bool get _callIsLeft =>
      state.isActive ||
      state.phase == ChatVoiceModePhase.error ||
      _holdsSharedAudio;

  void _releaseSharedAudio() {
    _sharedAudio?.release(this);
  }

  Completer<void>? _pendingStartReadinessCancellation;

  /// The microphone of the Standard call under way.
  ChatVoiceMicrophone? _microphone;

  /// Why the first listen of a call failed, for [start] to answer with.
  (Object, StackTrace)? _firstListenFailure;
  bool _awaitingFirstListen = false;

  StreamSubscription<Object>? _responseCaptureFailureSub;
  StreamSubscription<Object>? _audioResponseCaptureFailureSub;
  StreamSubscription<TtsEvent>? _ttsSub;
  StreamSubscription<VoiceCallKitEvent>? _callKitSub;
  StreamSubscription<bool>? _speakerphoneRouteSub;
  StreamSubscription<bool>? _interruptionSub;
  ProviderSubscription<SocketService?>? _socketServiceSub;
  ProviderSubscription<Model?>? _selectedModelSub;
  ProviderSubscription<bool>? _bargeInSettingSub;
  Timer? _elapsedTimer;
  Timer? _backgroundKeepAliveTimer;

  /// What the listen under way has heard and nobody has sent yet, and whether
  /// its latest result had words.
  String _currentTranscript = '';
  String? _transcriptLanguage;
  bool _heardWords = false;

  /// The hold of the microphone button under way, what those let go of have
  /// still to send, and whether what closes the microphone keeps none.
  _Talk? _talk;
  final _unsent = <_Unsent>[];
  final _saidMeanwhile = <String>[];
  String? _stoppedInChat;
  bool _dropsLastWords = false;
  ChatVoiceModeSnapshot get _callState => state;
  void _showHeld(bool held) => state = state.copyWith(isHeld: held);
  void _showWaits(bool waits) => state = state.copyWith(waitsInChat: waits);
  void _forgetWords() {
    _currentTranscript = '';
    state = state.copyWith(transcript: '');
  }

  /// Whether it has heard a cough or the like: no words, and no silence.
  bool _heardFiller = false;
  String? _backgroundLeaseId;
  String? _activeCallId;
  String? _activeAssistantMessageId;
  SocketBackgroundActivityLease? _socketBackgroundLease;
  VoiceBackgroundPort? _backgroundCoordinator;
  VoiceAudioSessionPort? _audioSessionCoordinator;
  VoiceModePlatformPort _platform = const HostVoiceModePlatform();
  late _ChatVoiceModeServiceLifecycleGate _serviceLifecycleGate;
  VoiceModeInput? _voiceInput;
  VoiceModeSpeech? _textToSpeech;

  /// The reply of the Standard call under way, as it is spoken.
  ChatVoiceSpeech? _speech;
  VoiceCallKitPort? _callKit;
  Set<String> _assistantMessageIdsBeforeTurn = <String>{};
  bool get _awaitingAssistant => _facts.awaitingReply;
  set _awaitingAssistant(bool value) => _facts.awaitingReply = value;

  /// Changes when a turn is sent or barge-in takes over the reply, so a stop
  /// still waiting on playback can tell the turn it stopped has been replaced.
  int get _assistantTurn => _facts.turn;
  bool _assistantFinalized = false;
  bool _iosAudioSessionManagedExternally = false;
  bool _markedCallConnected = false;
  _OneAnswer? _oneAnswer;

  /// The realtime voice of a call that has one; the turn-by-turn input and
  /// speech are then unused.
  RealtimeCallEngine? _realtime;
  RealtimeCallAudio? _realtimeAudio;
  ChatBridgeCallHost? _realtimeHost;
  StreamSubscription<RealtimeCallState>? _realtimeSub;
  ProviderSubscription<Conversation?>? _realtimeChatSub;

  /// Those of starts under way: closed with the provider, which they read.
  final _starting = <VoiceCallAccount>{};
  VoiceCallAccount? _account;

  /// Those of ended calls whose words are still on their way into a chat.
  final _accountsOwed = <VoiceCallAccount>{};

  /// What the person asked for, and what the call is doing: all the
  /// microphone and the speech go by. Setting any of it makes both look.
  late final MicrophoneFacts _facts = MicrophoneFacts(() {
    _inBackground(_microphone?.look(), 'microphone');
    _inBackground(_speech?.look(), 'speech');
    _realtimeAudio?.look();
  });

  /// A pause holds the reply too; a mute closes only the microphone.
  bool get _paused => _facts.paused;
  bool get _muted => _facts.muted;

  /// What the call is doing: starting, listening, sending or speaking. It can
  /// be ahead of the phase shown: sending from when the words are on their
  /// way, and starting from the end of a reply until the microphone opens.
  ChatVoiceModePhase get _doing => _facts.doing;
  set _doing(ChatVoiceModePhase value) => _facts.doing = value;

  /// Whether the speech of the reply under way has begun.
  bool get _speechBegun => _speech?.begun ?? false;
  final Queue<_FinalTranscript> _pendingFinalTranscripts = Queue();
  String? _lastSubmittedTranscript;
  bool _stoppingFromCallKit = false;
  bool _sendingTranscript = false;
  bool _usesOpenWebUiTransport = false;
  List<String> _assistantSpeechChunks = const <String>[];
  int _activeAssistantSpeechChunkIndex = -1;
  bool _sayingAside = false;

  /// What was said beside the reply last, after which of its chunks, and when.
  ({String words, int after, DateTime at})? _asidePlayed;

  /// The last chunks of a reply the recognizer heard play out, and when they
  /// stop counting as its echo.
  List<String> _finishedReplyChunks = const <String>[];
  DateTime? _finishedReplyAt;
  RealtimeCallBlock? _realtimeBlock;
  bool _realtimeAudioMissing = false;

  /// Whether the call under way talks to a realtime voice.
  bool get isRealtimeCall => _realtime != null;

  /// Why the call under way is turn by turn, when the core said: what the
  /// user, the chat or the backend left it ([RealtimeCallBlock]).
  RealtimeCallBlock? get realtimeBlock => _realtimeBlock;

  /// Whether the call is turn by turn because this host has no realtime
  /// audio or WebRTC, although the backend offers a realtime voice.
  bool get realtimeAudioMissing => _realtimeAudioMissing;

  @override
  ChatVoiceModeSnapshot build() {
    _disposed = false;
    _sharedAudio = ref.read(recorderOwnershipProvider);
    _backgroundCoordinator = ref.read(
      chatVoiceModeBackgroundCoordinatorProvider,
    );
    _audioSessionCoordinator = ref.read(voiceAudioSessionProvider);
    _platform = ref.read(voiceModePlatformProvider);
    _serviceLifecycleGate = ref.read(
      _chatVoiceModeServiceLifecycleGateProvider,
    );
    ref.listen<String?>(streamingContentProvider, (_, next) {
      if (next != null) {
        _handleAssistantContentChanged();
      }
    });

    ref.listen<List<ChatMessage>>(chatMessagesProvider, (_, next) {
      _handleChatMessagesChanged(next);
    });
    _followAsks(ref);

    ref.onDispose(() {
      // Invalidate every detached transcript/TTS continuation before tearing
      // down its subscriptions. Async work must use only dependencies captured
      // while the provider was alive; reading Ref from this point is invalid.
      _disposed = true;
      ++_stopRequestGeneration;
      _cancelPendingStartReadiness();
      ++_token;
      _elapsedTimer?.cancel();
      _backgroundKeepAliveTimer?.cancel();
      final microphone = _microphone;
      _microphone = null;
      final microphoneClosed = microphone?.close();
      final interruptionSub = _interruptionSub;
      _interruptionSub = null;
      final responseCaptureFailureSub = _responseCaptureFailureSub;
      final audioResponseCaptureFailureSub = _audioResponseCaptureFailureSub;
      final ttsSub = _ttsSub;
      final callKitSub = _callKitSub;
      final speakerphoneRouteSub = _speakerphoneRouteSub;
      final socketServiceSub = _socketServiceSub;
      final selectedModelSub = _selectedModelSub;
      _speakerphoneRouteSub = null;
      _socketServiceSub = null;
      _selectedModelSub = null;
      _bargeInSettingSub?.close();
      _bargeInSettingSub = null;
      _leaveTalk();
      final input = _voiceInput;
      final tts = _textToSpeech;
      final backgroundCoordinator = _backgroundCoordinator;
      final audioSessionCoordinator = _audioSessionCoordinator;
      final callKit = _callKit;
      final callId = _activeCallId;
      final holdsSharedAudio = _holdsSharedAudio;
      final sharedAudio = _sharedAudio;
      final socketBackgroundLease = _socketBackgroundLease;
      final realtime = _realtime;
      final realtimeSub = _realtimeSub;
      final realtimeChatSub = _realtimeChatSub;
      _realtime = null;
      _realtimeAudio?.close();
      _realtimeAudio = null;
      _realtimeHost = null;
      _realtimeSub = null;
      _realtimeChatSub = null;
      realtimeChatSub?.close();
      _account?.close();
      for (final account in {..._starting, ..._accountsOwed}) {
        account.close();
      }
      // The voice's microphone and connection end with the provider; the
      // host skips the chat writes a disposed provider can no longer make.
      unawaited(realtimeSub?.cancel());
      _inBackground(realtime?.end(), 'realtime-end');
      _activeCallId = null;
      _usesOpenWebUiTransport = false;
      selectedModelSub?.close();
      socketServiceSub?.close();
      _socketBackgroundLease = null;
      socketBackgroundLease?.dispose();
      unawaited(
        _serviceLifecycleGate
            .runCleanupExclusive(() async {
              await microphoneClosed;
              await _cancelSubscriptionAfterDispose(interruptionSub);
              await _cancelSubscriptionAfterDispose(responseCaptureFailureSub);
              await _cancelSubscriptionAfterDispose(
                audioResponseCaptureFailureSub,
              );
              await _stopVoiceInputAfterDispose(input);
              if (holdsSharedAudio) {
                await _endResponseWaitCaptureAfterDispose(
                  audioSessionCoordinator,
                );
              }
              await _cancelSubscriptionAfterDispose(ttsSub);
              if (holdsSharedAudio) {
                await _stopTtsAfterDispose(tts);
                // The engine is shared with read-aloud, which belongs on the
                // media stream. Nothing survives provider disposal to hand
                // it back, so it happens here.
                tts?.setVoiceCallActive(false);
                await _stopBackgroundVoiceLeaseAfterDispose(
                  backgroundCoordinator,
                );
                await _deactivateAudioSessionAfterDispose(
                  audioSessionCoordinator,
                );
              }
              await _cancelSubscriptionAfterDispose(callKitSub);
              await _cancelSubscriptionAfterDispose(speakerphoneRouteSub);
              if (callId != null) {
                await _endCallAfterDispose(callKit, callId);
              }
            })
            .catchError((Object error, StackTrace stackTrace) {
              DebugLogger.error(
                'dispose-lifecycle-timeout',
                scope: 'chat/voice_mode',
                error: error,
                stackTrace: stackTrace,
              );
            })
            // Given back once its own teardown is over, so another chat's
            // call never starts under it.
            .whenComplete(() {
              if (holdsSharedAudio) sharedAudio?.release(this);
            }),
      );
    });

    return const ChatVoiceModeSnapshot();
  }

  Future<ChatVoiceModeStartResult> start({
    required bool startNewConversation,
    bool Function()? shouldStart,
    /// Called once nothing refuses the call any more, before it starts.
    void Function()? onAdmitted,
    Model? admittedModel,
    ChatAccounts? accounts,
    bool? temporary,
    /// The person's yes to what the call takes to the account's server.
    EarlierMessagesYes? agreed,

    /// A Standard call begins muted, and listens while the button is held.
    bool holdToTalk = false,

    /// The call ends by itself once it has answered ([_OneAnswer]).
    bool oneAnswer = false,
  }) async {
    final stopGenerationAtRequest = _stopRequestGeneration;
    // The chat the call is for, as the user asked for it: the open one, or
    // the new one it starts.
    final openChat = ref.read(activeConversationProvider);
    final callChatId = startNewConversation ? null : openChat?.id;
    late final VoiceCallAccount account;
    // Said to have failed: what still waits must not start it after all.
    var timedOut = false;
    bool cancellationRequested() =>
        _disposed ||
        stopGenerationAtRequest != _stopRequestGeneration ||
        timedOut ||
        account.look();

    // Unless it gets its turn: the provider can go before.
    var result = ChatVoiceModeStartResult.cancelled;
    final readinessCancellation = Completer<void>();
    // From the request on: an account that goes while the call starts ends it.
    account = VoiceCallAccount(
      ref,
      chat: startNewConversation ? null : openChat,
      leaving: startNewConversation ? openChat : null,
      accounts: accounts,
      model: admittedModel,
      temporary: temporary,
      onGone: () => _accountGone(account, readinessCancellation),
    );
    _starting.add(account);
    account.look();
    var keepsAccount = false;
    await _enqueue(() async {
      if (cancellationRequested()) return;
      result = ChatVoiceModeStartResult.failed;

      int? token;

      try {
        await _serviceLifecycleGate.runExclusive(() async {
          if (cancellationRequested()) {
            result = ChatVoiceModeStartResult.cancelled;
            return;
          }
          if (state.isActive) {
            result = ChatVoiceModeStartResult.alreadyActive;
            return;
          }

          final named = agreed == null ? admittedModel : turnModelNow(ref, agreed);
          final VoiceCallEligibility eligibility;
          if (named != null) {
            eligibility = VoiceCallEligibility.eligible(named);
          } else {
            _pendingStartReadinessCancellation = readinessCancellation;
            eligibility = await resolveVoiceCallEligibility(
              ref,
              newChat: startNewConversation,
              cancellationSignal: readinessCancellation.future,
              cancellationRequested: cancellationRequested,
            );
          }
          if (cancellationRequested()) {
            result = ChatVoiceModeStartResult.cancelled;
            return;
          }
          if (!eligibility.canStart) {
            _setError(
              eligibility.refusal!.name,
              ChatVoiceModeError.message,
              eligibility.refusal,
            );
            return;
          }
          if (shouldStart != null && !shouldStart()) {
            result = ChatVoiceModeStartResult.cancelled;
            return;
          }

          // Its waits, before the microphone is asked for.
          if (readyToTakeEarlierMessages(ref, agreed) case final ready?) {
            _pendingStartReadinessCancellation = readinessCancellation;
            await Future.any([ready, readinessCancellation.future]);
            if (cancellationRequested()) {
              result = ChatVoiceModeStartResult.cancelled;
              return;
            }
          }

          final model = eligibility.model!;
          account.model = model;

          final startToken = ++_token;
          token = startToken;
          // Calls, dictation and note recordings share a microphone.
          final shared = _sharedAudio!;
          if (!shared.acquire(RecorderUse.call, this)) {
            if (shared.use == RecorderUse.call) {
              result = ChatVoiceModeStartResult.alreadyActive;
            } else {
              // Dictation or a note recording has it: said for this attempt,
              // not left to an earlier call's error.
              _setError(
                'The microphone is in use by another recording.',
                ChatVoiceModeError.inputUnavailable,
              );
            }
            return;
          }
          _resetRuntime(firstTurn: agreed);
          _oneAnswer = oneAnswer ? _OneAnswer() : null;
          _account?.close();
          _account = account;
          keepsAccount = true;
          onAdmitted?.call();

          void cancelIfRequested() {
            if (cancellationRequested() ||
                (shouldStart != null && !shouldStart())) {
              throw const _ChatVoiceModeStartCancelled();
            }
          }

          bool lostOwnership() {
            if (_isCurrent(startToken)) return false;
            result = ChatVoiceModeStartResult.cancelled;
            return true;
          }

          // Only once a session starts: these reach authenticated storage and
          // platform channels. The retained references also let disposal
          // finish without reading Ref after invalidation.
          warmOpenChatSpeech(ref.container);
          final VoiceModeInput input =
              _voiceInput ?? ref.read(voiceModeInputProvider);
          _voiceInput = input;
          final VoiceModeSpeech tts =
              _textToSpeech ?? ref.read(voiceModeSpeechProvider);
          _textToSpeech = tts;
          _speech = ChatVoiceSpeech(
            tts,
            _facts,
            (error, stack) =>
                unawaited(_failWith('speech-failed', error, stack, _token)),
            () => replySpeech(ref.read, _activeAssistantMessage()?.model),
          );
          _callKit ??= ref.read(voiceCallKitProvider);
          final settings = ref.read(appSettingsProvider);

          state = state.copyWith(
            phase: ChatVoiceModePhase.starting,
            startedAt: DateTime.now(),
            elapsed: Duration.zero,
            clearErrorMessage: true,
            isCollapsed: false,
            isMuted: false,
            holdToTalk: false,
            isSpeaking: false,
            isSpeakerphoneEnabled: false,
          );

          _socketServiceSub = ref.listen<SocketService?>(
            socketServiceProvider,
            (_, next) => _replaceSocketBackgroundLease(next),
          );
          _bargeInSettingSub = ref.listen<bool>(
            appSettingsProvider.select(
              (settings) => settings.voiceBargeInEnabled,
            ),
            (_, _) => _facts.onChange(),
          );
          _selectedModelSub = ref.listen<Model?>(
            selectedModelProvider,
            (_, next) => _updateVoiceTransport(next),
          );
          _updateVoiceTransport(
            agreed == null ? ref.read(selectedModelProvider) ?? model : model,
          );

          final inputReady = await input.initialize();
          if (lostOwnership()) return;
          cancelIfRequested();
          if (!inputReady) {
            throw const _ChatVoiceModeFailure(
              ChatVoiceModeError.inputUnavailable,
              'Voice input initialization failed.',
            );
          }
          if (!await input.checkPermissions()) {
            throw const VoiceInputMicrophoneRefusedException();
          }
          if (lostOwnership()) return;
          cancelIfRequested();

          await _requestAndroidVoiceRoutingPermission();
          if (lostOwnership()) return;
          cancelIfRequested();
          await _applyDefaultSpeakerphoneRoute();
          if (lostOwnership()) return;
          cancelIfRequested();

          final realtime = await _resolveRealtime(
            model,
            newChat: startNewConversation,
          );
          if (lostOwnership()) return;
          cancelIfRequested();
          if (realtime != null) {
            _facts.startsRealtime();
            await _listenForInterruptions(startToken);
            await _startCallKit(model.name, startToken);
            if (lostOwnership()) return;
            cancelIfRequested();
            await _startBackgroundVoiceLease(input, startToken);
            if (lostOwnership()) return;
            cancelIfRequested();
            _startElapsedTimer(startToken);
            if (startNewConversation) {
              startNewChatUnchosen(ref, modelForNewConversation: model);
            }
            // Both directions at once, on the voice-chat route that cancels
            // echo.
            await _audioSessionCoordinator?.configureForBargeInSpeaking();
            if (lostOwnership()) return;
            cancelIfRequested();
            try {
              await _startRealtime(realtime, startToken, callChatId, agreed);
            } catch (_) {
              // Hung up while it connected: the stop ended it, which is no
              // failure.
              cancelIfRequested();
              rethrow;
            }
            if (lostOwnership()) return;
            cancelIfRequested();
            takeAgreedEarlierMessages(ref, agreed);
            if (_isCurrent(startToken) && state.isActive) {
              result = ChatVoiceModeStartResult.started;
            }
            return;
          }

          await _initializeTts(tts, settings);
          if (lostOwnership()) return;
          cancelIfRequested();
          _listenForTtsEvents(tts, startToken);
          await _listenForResponseCaptureFailures(
            input,
            _audioSessionCoordinator,
            startToken,
          );
          await _startCallKit(model.name, startToken);
          if (lostOwnership()) return;
          cancelIfRequested();
          await _startBackgroundVoiceLease(input, startToken);
          if (lostOwnership()) return;
          cancelIfRequested();
          _startElapsedTimer(startToken);
          // The call listens, or could: nothing refuses it any more.
          void begin() {
            cancelIfRequested();
            if (startNewConversation) {
              startNewChatUnchosen(ref, modelForNewConversation: model);
            } else {
              takeAgreedEarlierMessages(ref, agreed);
            }
          }

          final microphone = _microphone = ChatVoiceMicrophone(
            input: input,
            audio: _audioSessionCoordinator,
            call: _MicrophoneCall(this, startToken),
            isIOS: _platform.isIOS,
            callKitCallId: () => _activeCallId,
            audioSessionManagedExternally: () =>
                _iosAudioSessionManagedExternally,
            beforeFirstWords: holdToTalk ? null : begin,
          );
          if (holdToTalk) {
            begin();
            _facts.mute();
            state = _shown.copyWith(holdToTalk: true);
            _markConnected();
          }
          _awaitingFirstListen = true;
          await microphone.look();
          _awaitingFirstListen = false;
          if (_firstListenFailure case (final error, final stackTrace)?) {
            Error.throwWithStackTrace(error, stackTrace);
          }
          if (lostOwnership()) return;
          cancelIfRequested();
          if (_isCurrent(startToken) && state.isActive) {
            result = ChatVoiceModeStartResult.started;
          }
        });
      } catch (error, stackTrace) {
        final startToken = token;
        if (_disposed || (startToken != null && !_isCurrent(startToken))) {
          result = ChatVoiceModeStartResult.cancelled;
          return;
        }
        if (error is _ChatVoiceModeStartCancelled ||
            error is VoiceCallEligibilityResolutionCancelled) {
          result = ChatVoiceModeStartResult.cancelled;
          if (startToken != null) {
            await _stopInternal(endCallKit: true);
          }
          return;
        }
        DebugLogger.error(
          'start-failed',
          scope: 'chat/voice_mode',
          error: error,
          stackTrace: stackTrace,
        );
        if (error is TimeoutException) {
          if (startToken != null) {
            final cleanupToken = ++_token;
            unawaited(
              _disposeResources(endCallKit: true, ownershipToken: cleanupToken),
            );
          } else {
            timedOut = true;
            if (!readinessCancellation.isCompleted) {
              readinessCancellation.complete();
            }
          }
          _setError(
            'Voice services timed out. Try again.',
            ChatVoiceModeError.timeout,
          );
          return;
        }
        if (startToken == null) {
          _setError(error.toString(), _errorKindOf(error));
          return;
        }
        await _fail(error.toString(), startToken, _errorKindOf(error));
      } finally {
        if (identical(
          _pendingStartReadinessCancellation,
          readinessCancellation,
        )) {
          _pendingStartReadinessCancellation = null;
        }
      }
    });
    _starting.remove(account);
    if (!keepsAccount) account.close();
    return result;
  }

  /// How to build the realtime voice for a call with [model], or null when
  /// the call is a Standard one: the user chose Standard, the device cannot
  /// run the voice's audio, or the model's backend offers no realtime voice.
  Future<RealtimeCallEngine Function(BridgeCallHost host)?> _resolveRealtime(
    Model model, {
    required bool newChat,
  }) async {
    _realtimeBlock = null;
    _realtimeAudioMissing = false;
    final RealtimeCallRoute route;
    try {
      route = await ref.read(realtimeCallRouteResolverProvider)(
        model,
        newChat: newChat,
      );
    } catch (error) {
      // What cannot be read keeps the call Standard, like anything unknown.
      DebugLogger.warning(
        'realtime-route-failed',
        scope: 'chat/voice_mode',
        data: {'errorType': error.runtimeType.toString()},
      );
      return null;
    }
    final bridge = route.bridge;
    if (bridge != null) {
      final audio = ref.read(realtimePcmAudioFactoryProvider)();
      if (audio != null) {
        return (host) =>
            BridgeCallEngine(transport: bridge, audio: audio, host: host);
      }
      await bridge.close();
    }
    final hermes = route.hermes;
    if (hermes != null) {
      final media = ref.read(realtimeWebRtcMediaFactoryProvider)();
      if (media != null) {
        // Built after a new chat has started, so the voice never hears the
        // chat the call left.
        return (host) => GptLiveCallEngine(
          media: media,
          host: host,
          history: gptLiveHistory(ref.read(chatMessagesProvider)),
          open: (offer, history) async {
            if (!hermesMayOpenCall(ref, hermes)) {
              throw StateError(
                'The Hermes connection changed while the call was starting.',
              );
            }
            return (await hermes.createVoiceLiveSession(
              sdp: offer,
              history: history,
            )).answerSdp;
          },
        );
      }
    }
    _realtimeBlock = route.block;
    _realtimeAudioMissing = route.block == null;
    DebugLogger.log(
      'realtime-unavailable',
      scope: 'chat/voice_mode',
      data: {'reason': route.block?.name ?? 'no-device-audio'},
    );
    return null;
  }

  Future<void> _startRealtime(
    RealtimeCallEngine Function(BridgeCallHost host) build,
    int token,
    String? chatId,
    EarlierMessagesYes? agreed,
  ) async {
    // Another chat opened while the call set up: its voice was made for the
    // one the user left.
    final openChatId = ref.read(activeConversationProvider)?.id;
    if (openChatId != chatId &&
        !isActiveConversationInPlaceRemap(ref, chatId, openChatId)) {
      throw const _ChatVoiceModeStartCancelled();
    }
    final host = ChatBridgeCallHost(
      ref,
      account: _account,
      firstTurn: agreed,
      onNotice: (notice) {
        if (!_isCurrent(token) || _disposed) return;
        _tell(notice);
      },
    );
    final engine = build(host);
    _realtime = engine;
    _realtimeHost = host;
    final audio = _realtimeAudio = _realtimeCallAudio(engine, token);
    // Followed from before it connects: a chat opened while it connects
    // ends it too.
    _followRealtimeChat(host, token);
    try {
      await engine.connect(audio.open());
    } on RealtimeBridgeException catch (error) {
      // The start fails with this; the engine's own ending is not a second
      // failure.
      throw _ChatVoiceModeFailure(error.kind, error.message);
    }
    _realtimeSub = engine.states.listen(
      (realtime) => _onRealtimeState(realtime, token),
    );
    _onRealtimeState(engine.state, token);
    if (_isCurrent(token)) _markConnected();
  }

  void _markConnected() {
    final callId = state.activeCallId;
    if (_markedCallConnected || callId == null) return;
    _markedCallConnected = true;
    _inBackground(_callKit!.markCallConnected(callId), 'mark-connected');
  }

  void _tell(ChatVoiceModeNotice notice) => state = state.copyWith(
    notice: notice,
    noticeCount: state.noticeCount + 1,
  );

  /// Ends a realtime call when the user leaves its chat: the voice talks
  /// about that chat, and a request it handed over is answered there. The
  /// chat the call's own send creates, and that chat's server id, stay the
  /// call's.
  void _followRealtimeChat(ChatBridgeCallHost host, int token) {
    _realtimeChatSub = ref.listen<Conversation?>(activeConversationProvider, (
      _,
      next,
    ) {
      if (!_isCurrent(token)) return;
      final callChatId = host.chatId;
      final followed = realtimeCallChatAfter(
        callChatId,
        next?.id,
        createdByCall: host.createdChat(next),
        remapped: isActiveConversationInPlaceRemap(ref, callChatId, next?.id),
      );
      if (followed.ends) {
        unawaited(stop());
      } else {
        host.followChat(next);
      }
    });
  }

  /// Shows the realtime call in the same snapshot a Standard call uses.
  void _onRealtimeState(RealtimeCallState realtime, int token) {
    if (!_isCurrent(token) || _disposed) return;
    if (realtime.phase == RealtimeCallPhase.ended) {
      final error = realtime.error;
      if (error != null) {
        unawaited(_fail(error, token, realtime.errorKind));
      } else {
        unawaited(stop());
      }
      return;
    }
    _followOneAnswer(realtime, token);
    final speaking = realtime.assistantSpeaking && !realtime.held;
    final level = speaking
        ? realtime.outputLevel
        : realtime.inputLevel;
    state = state.copyWith(
      phase: switch (realtime) {
        RealtimeCallState(muted: true, phase: RealtimeCallPhase.live) =>
          ChatVoiceModePhase.muted,
        RealtimeCallState(held: true) => ChatVoiceModePhase.paused,
        RealtimeCallState(phase: RealtimeCallPhase.connecting) =>
          ChatVoiceModePhase.starting,
        RealtimeCallState(assistantSpeaking: true) =>
          ChatVoiceModePhase.speaking,
        RealtimeCallState(working: true) => ChatVoiceModePhase.sending,
        _ => ChatVoiceModePhase.listening,
      },
      transcript: realtime.userCaption,
      assistantPreview: realtime.assistantCaption,
      answeredByVoice: realtime.answeredByVoice,
      modelMissedWords: realtime.modelMissedWords,
      canStopWork: realtime.working,
      workRequest: () => realtime.request,
      stoppingWork: realtime.stopping,
      waitsInChat: realtime.approval,
      intensity: (level * 40).round().clamp(0, 10),
      isMuted: realtime.muted,
      isSpeaking: speaking,
    );
  }

  /// Starts accessory-free calls on the loudspeaker, and follows the route the
  /// coordinator reads back for the rest of the call.
  ///
  /// The snapshot only ever moves on a route the coordinator confirms, so the
  /// overlay's speaker button never lights up for a move the platform refused,
  /// and goes back down when the platform moves the call off the loudspeaker.
  Future<void> _applyDefaultSpeakerphoneRoute() async {
    final coordinator = _audioSessionCoordinator;
    if (coordinator == null) {
      return;
    }
    unawaited(_speakerphoneRouteSub?.cancel());
    _speakerphoneRouteSub = coordinator.speakerphoneRouteChanges.listen((
      enabled,
    ) {
      if (_disposed || !state.isActive) return;
      // Every configure pass reports the route, mostly unchanged.
      if (state.isSpeakerphoneEnabled == enabled) return;
      state = state.copyWith(isSpeakerphoneEnabled: enabled);
    });
    await coordinator.applyDefaultSpeakerphoneRoute();
  }

  Future<void> _requestAndroidVoiceRoutingPermission() async {
    if (!_platform.isAndroid) {
      return;
    }

    try {
      await _platform.requestCallRoutingPermission();
    } catch (error, stackTrace) {
      DebugLogger.error(
        'bluetooth-connect-request-failed',
        scope: 'chat/voice_mode',
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  @visibleForTesting
  bool get isWaitingForStartReadiness =>
      _pendingStartReadinessCancellation != null;

  /// An account of the call went ([VoiceCallAccount]), or all of them: the call
  /// ends. A start that has not become the call yet only ends itself, as it
  /// asks its account at each step; [readiness] ends what it may wait for.
  void _accountGone(VoiceCallAccount account, Completer<void>? readiness) {
    if (identical(account, _account)) {
      unawaited(stop());
    } else if (readiness != null && !readiness.isCompleted) {
      readiness.complete();
    }
  }

  /// The host closes the call's chat under it, which it can do before the
  /// account is seen to go: what the chat still owes is taken at once.
  Future<void> chatCloses() {
    if (!_disposed) _account?.leave();
    return stop();
  }

  Future<void> stop() {
    _hangUp();
    return _enqueue(() => _stopInternal(endCallKit: true));
  }

  /// The call is over from the press, whatever it waits for: nothing it began
  /// counts any more, it says nothing, and the microphone closes. The rest
  /// is taken down in its turn.
  void _hangUp() {
    _cancelStart();
    ++_token;
    _facts.hangUp();
    _inBackground(_microphone?.close(), 'microphone-close');
    _inBackground(_speech?.end(), 'speech');
    // What a start waits for can fail to answer, and the clean-up waits its
    // turn behind it: the panel closes now.
    if (state.closesAtOnce) state = state.over;
  }

  /// Stops a start under way before it goes further. A realtime call ends now:
  /// its microphone, voice and connection must not wait for what is queued
  /// ahead of the stop.
  void _cancelStart() {
    ++_stopRequestGeneration;
    _cancelPendingStartReadiness();
    final realtime = _realtime;
    _realtimeAudio?.close();
    if (realtime != null) {
      // Teardown awaits this same ending, and reports what it throws.
      unawaited(realtime.end().catchError((Object _) {}));
    }
  }

  bool get _replying => _facts.replying;

  /// The snapshot with what the person asked for over what the call is doing.
  ChatVoiceModeSnapshot get _shown => state.copyWith(
    phase: _muted
        ? ChatVoiceModePhase.muted
        : _paused
        ? ChatVoiceModePhase.paused
        : _doing,
    isMuted: _muted,
    isSpeaking: _awaitingAssistant && _speechBegun && !_paused,
  );

  Future<void> pause() {
    // The system may take the audio, or give it back, while the press waits
    // its turn.
    final allowed = state.canPause;
    return _enqueueThenMicrophone(() async {
      if (!allowed && !state.canPause) return;
      final realtime = _realtime;
      if (realtime != null) {
        // Stops talking and listening, and holds its answers until resume.
        _facts
          ..dropTakeBack()
          ..pause();
        realtime
          ..setPaused(true)
          ..setMuted(true);
        return;
      }

      if (state.isActive) _hold();
    });
  }

  /// Pauses the call for the person.
  void _hold() {
    _sendBeforePause();
    _facts.pause();
    _takeHold();
  }

  /// The facts say paused: shows it, and quiets the reply now. Nothing here
  /// waits for either.
  void _takeHold() {
    _dropHeld();
    state = _shown;
    _inBackground(_speech?.look(), 'speech');
  }

  /// The system took the call's audio, or gave it back. That counts at once,
  /// also while the call starts.
  void _systemHolding(SystemHold hold, {required bool began}) {
    if (!state.isActive || _facts.over) return;
    if (_realtime case final realtime?) {
      return _realtimeHolding(realtime, hold, began: began);
    }
    final wasPaused = _paused;
    if (began) {
      if (!wasPaused) _sendBeforePause();
      _facts.hold(hold);
      if (!wasPaused) _takeHold();
      return;
    }
    _facts.giveBack(hold);
    if (wasPaused && !_paused) _goOn();
  }

  /// [_systemHolding] for a Realtime call.
  void _realtimeHolding(
    RealtimeCallEngine realtime,
    SystemHold hold, {
    required bool began,
  }) {
    began ? _facts.hold(hold) : _facts.giveBack(hold);
    _realtimeAudio?.look();
    _onRealtimeState(realtime.state, _token);
  }

  /// The audio of [engine], which goes by [_facts]. One given back without its
  /// audio ends the call: nothing would bring it back.
  RealtimeCallAudio _realtimeCallAudio(RealtimeCallEngine engine, int token) =>
      RealtimeCallAudio(
        engine: engine,
        // One without its audio that the person paused stays so until they
        // bring it back: the phone would show its microphone in use. A muted
        // one gets it: only with the microphone is its voice heard.
        wanted: () =>
            _facts.audioWanted &&
            (_facts.takenBack || !engine.state.held || !_facts.pausedByPerson),
        prepare: () async {
          try {
            // A phone call leaves the session in a mode of its own.
            await _audioSessionCoordinator?.configureForBargeInSpeaking();
          } catch (error) {
            DebugLogger.warning(
              'realtime-hold-session-failed',
              scope: 'chat/voice_mode',
              data: {'errorType': error.runtimeType.toString()},
            );
          }
        },
        opened: () {
          if (_facts.takenBack) _realtimeIsBack(engine);
          _onRealtimeState(engine.state, token);
        },
        // A phone call still under way may keep the microphone.
        withdraw: _facts.leaveToSystem,
        systemHolds: () => _facts.systemHolds,
        failed: () => _inBackground(
          _fail(
            'Could not start the microphone.',
            token,
            ChatVoiceModeError.inputUnavailable,
          ),
          'realtime-hold-over',
        ),
      );

  /// The person brings the call back: at once, or when it has its audio.
  void _takeRealtimeBack(RealtimeCallEngine realtime) =>
      realtime.state.held ? _facts.takeBack() : _realtimeIsBack(realtime);

  void _realtimeIsBack(RealtimeCallEngine realtime) {
    _facts.comeBack();
    realtime
      ..setMuted(false)
      ..setPaused(false);
  }

  /// Queues [work], which sets facts and moves the speech. Only the caller
  /// waits for the microphone to follow, if it has to; the next action in the
  /// queue does not.
  Future<void> _enqueueThenMicrophone(Future<void> Function() work) async {
    var changes = 0;
    await _enqueue(() async {
      changes = _microphone?.changes ?? 0;
      await work();
    });
    final microphone = _microphone;
    if (microphone == null) return;
    final followed = microphone.look();
    if (microphone.changes != changes) await followed;
  }

  Future<void> resume() {
    return _enqueueThenMicrophone(() async {
      if (!state.canResume) return;
      final realtime = _realtime;
      if (realtime != null) {
        _takeRealtimeBack(realtime);
        return;
      }

      final rests = state.holdToTalk && _paused;
      _carryOn();
      if (rests) _setMuted(true);
    });
  }

  /// Runs [work] without waiting for it. These start from host events
  /// (speech, transcription, CallKit, timers) where nothing awaits them, so
  /// a host call that fails is logged instead of escaping.
  void _inBackground(Future<Object?>? work, String what) {
    if (work == null) return;
    unawaited(
      work.then<void>(
        (_) {},
        onError: (Object error, StackTrace stackTrace) {
          DebugLogger.error(
            '$what-failed',
            scope: 'voice-mode',
            error: error,
            stackTrace: stackTrace,
          );
        },
      ),
    );
  }

  /// The finger is on the microphone button: the call listens at once, and a
  /// reply under way stops once this is more than a tap.
  Future<void> beginTalking() => _beginTalking();

  /// The finger is off it. Nothing when the hold was over before that.
  Future<void> endTalking(HoldToTalkEnd end) => _endTalking(end);

  Future<void> toggleMute() => _enqueueThenMicrophone(() async {
    _setMuted(!(_realtime?.state.muted ?? _muted));
  });

  /// Mutes or unmutes as the system says, which may say it twice.
  void _systemMuted(bool muted) => _inBackground(
    _enqueueThenMicrophone(() async => _setMuted(muted)),
    'system-mute',
  );

  void _setMuted(bool muted) {
    if (!state.isActive) return;
    final realtime = _realtime;
    if (realtime != null) {
      if (muted) _facts.dropTakeBack();
      if (muted == realtime.state.muted) return;
      // Unmuting ends a pause too: the call is back.
      if (!muted) return _takeRealtimeBack(realtime);
      realtime.setMuted(true);
      return;
    }
    if (muted == _muted) return;
    if (muted) {
      _facts.mute();
      state = _shown.copyWith(intensity: 0);
      _sendHeld();
    } else {
      _carryOn();
    }
  }

  /// The way out of a pause and of a mute: back to the reply under way or
  /// asked for, or to listening.
  void _carryOn() {
    _dropsLastWords = false;
    _facts.comeBack();
    _goOn();
  }

  /// The facts let the call go on, and with them the microphone and the
  /// speech.
  void _goOn() {
    _doing = !_replying
        ? _microphone?.isListening ?? false
              ? ChatVoiceModePhase.listening
              : ChatVoiceModePhase.starting
        : _speechBegun
        ? ChatVoiceModePhase.speaking
        : ChatVoiceModePhase.sending;
    state = _shown.copyWith(clearErrorMessage: true);
  }

  Future<void> toggleSpeakerphone() {
    return _enqueue(() async {
      if (!state.isActive) return;
      final coordinator = _audioSessionCoordinator;
      if (coordinator == null) return;
      final enabled = !state.isSpeakerphoneEnabled;
      final applied = await coordinator.setSpeakerphoneEnabled(enabled);
      if (_disposed) return;
      // A route the platform refused leaves audio where it was, so the button
      // stays where it was too rather than promising a route nobody is hearing.
      // That holds both ways: the coordinator reads the route back on and off
      // the loudspeaker, and reports the route it finds on every configure
      // pass, so the button shows the real route and the next press always
      // asks for the other one.
      if (!applied) return;
      state = state.copyWith(isSpeakerphoneEnabled: enabled);
    });
  }

  /// Stops [request] of a realtime call ([ChatVoiceModeSnapshot.workRequest]);
  /// the call goes on. Nothing once that one is over.
  Future<void> stopWork(int request) async => _realtime?.stopWork(request);

  Future<void> cancelSpeaking() {
    return _enqueueThenMicrophone(() async {
      final realtime = _realtime;
      if (realtime != null) {
        realtime.interrupt();
        return;
      }
      final tts = _textToSpeech;
      if (tts == null || !state.isActive) return;
      if (!_awaitingAssistant && !state.canStopSpeaking) {
        return;
      }
      final token = _token;
      final turn = _assistantTurn;
      bool stillThisTurn() => _isCurrent(token) && turn == _assistantTurn;
      await tts.stopStreamingTts();
      if (!stillThisTurn()) return;
      await tts.stop();
      if (!stillThisTurn()) return;
      _assistantFinalized = true;
      _speech?.drop();
      if (_awaitingAssistant) {
        _stopAnswer(ref);
        state = state.copyWith(isSpeaking: false, clearSpokenResponse: true);
        await _resumeAfterAssistantSpeech(token, playedOut: false);
        return;
      }
      if (state.canStopSpeaking) {
        state = state.copyWith(isSpeaking: false, clearSpokenResponse: true);
        _doing = ChatVoiceModePhase.starting;
      }
    });
  }

  void collapse() {
    if (state.isActive) {
      state = state.copyWith(isCollapsed: true);
    }
  }

  void expand() {
    if (state.isActive) {
      state = state.copyWith(isCollapsed: false);
    }
  }

  void toggleCollapsed() {
    if (state.isActive) {
      state = state.copyWith(isCollapsed: !state.isCollapsed);
    }
  }

  Future<void> _initializeTts(VoiceModeSpeech tts, AppSettings settings) {
    tts.setVoiceCallActive(true);
    return tts.initialize(
      deviceVoice: settings.ttsVoice,
      serverVoice: settings.ttsServerVoiceId,
      speed: settings.ttsSpeed,
      pitch: settings.ttsPitch,
      volume: settings.ttsVolume,
      engine: settings.ttsEngine,
    );
  }

  Future<void> _startCallKit(String modelName, int token) async {
    final callKit = _callKit!;
    if (!callKit.isAvailable) {
      return;
    }

    await callKit.checkAndCleanActiveCalls();
    if (!_isCurrent(token)) return;

    await callKit.requestPermissions();
    if (!_isCurrent(token)) return;

    final callId = await callKit.startOutgoingVoiceCall(
      calleeName: modelName,
      handle: 'Conduit AI',
    );
    if (callId == null) {
      return;
    }
    if (!_isCurrent(token)) {
      await _endCallAfterDispose(callKit, callId);
      return;
    }

    _activeCallId = callId;
    state = state.copyWith(activeCallId: callId);
    await _audioSessionCoordinator?.setActiveCallKitCallId(callId);
    if (!_isCurrent(token)) return;
    await _callKitSub?.cancel();
    _callKitSub = callKit.events.listen((event) {
      _handleCallKitEvent(event);
    });
  }

  void _handleCallKitEvent(VoiceCallKitEvent event) {
    if (_disposed) return;
    final callId = _activeCallId;
    if (callId == null) return;

    switch (event) {
      case VoiceCallKitEnded(callId: final endedCallId):
        if (endedCallId == callId) {
          _stoppingFromCallKit = true;
          _hangUp();
          unawaited(_enqueue(() => _stopInternal(endCallKit: false)));
        }
      case VoiceCallKitMuteToggled(callId: final mutedCallId, :final isMuted):
        if (mutedCallId == callId) _systemMuted(isMuted);
      case VoiceCallKitHoldChanged(callId: final heldCallId, :final isOnHold):
        if (heldCallId == callId) {
          _systemHolding(SystemHold.call, began: isOnHold);
        }
    }
  }

  void _listenForTtsEvents(VoiceModeSpeech tts, int token) {
    unawaited(_ttsSub?.cancel());
    _ttsSub = tts.events.listen((event) {
      if (!_isCurrent(token)) return;

      switch (event) {
        case TtsStarted():
          if (_awaitingAssistant) {
            if (_activeAssistantSpeechChunkIndex < 0 &&
                _assistantSpeechChunks.isNotEmpty &&
                !_sayingAside) {
              _handleTtsChunkStarted(0);
            }
            _inBackground(_speech!.begins(), 'speech');
            _doing = ChatVoiceModePhase.speaking;
            state = _shown;
          }
        case TtsCompleted():
          if (_assistantFinalized && _awaitingAssistant) {
            _inBackground(
              _resumeAfterAssistantSpeech(token, playedOut: true),
              'resume',
            );
          }
        case TtsCancelled(unasked: true) when _awaitingAssistant:
          _speechIsLost(token);
        case TtsError(:final message) when _oneAnswer != null && _awaitingAssistant:
          _inBackground(_fail(message, token), 'speech-failed');
        case TtsError(:final message):
          state = state.copyWith(
            errorMessage: message,
            errorKind: ChatVoiceModeError.other,
          );
          if (_awaitingAssistant) _speechIsLost(token);
        case TtsResumed():
          if (_sayingAside) _noteAside();
        case TtsCancelled():
        case TtsPaused():
          break;
        case TtsChunkStarted(:final chunkIndex):
          _handleTtsChunkStarted(chunkIndex);
        case TtsWordProgress(:final start, :final end):
          _handleTtsWordProgress(start, end);
      }
    });
  }

  Future<void> _listenForResponseCaptureFailures(
    VoiceModeInput input,
    VoiceAudioSessionPort? audioSessionCoordinator,
    int token,
  ) async {
    await _responseCaptureFailureSub?.cancel();
    await _audioResponseCaptureFailureSub?.cancel();

    void handleFailure(Object error) {
      if (_isCurrent(token)) _microphone?.died(error);
    }

    _responseCaptureFailureSub = input.responseCaptureFailures.listen(
      handleFailure,
      onError: handleFailure,
    );
    _audioResponseCaptureFailureSub = audioSessionCoordinator
        ?.responseCaptureFailures
        .listen(handleFailure, onError: handleFailure);
    await _listenForInterruptions(token);
  }

  Future<void> _listenForInterruptions(int token) async {
    await _interruptionSub?.cancel();
    _interruptionSub = _audioSessionCoordinator?.interruptions.listen(
      (began) {
        if (!_isCurrent(token)) return;
        _systemHolding(SystemHold.interruption, began: began);
      },
      // The call goes on without being told.
      onError: (Object error) => DebugLogger.warning(
        'interruptions-unavailable',
        scope: 'chat/voice_mode',
        data: {'errorType': error.runtimeType.toString()},
      ),
    );
  }

  Future<void> _startBackgroundVoiceLease(
    VoiceModeInput input,
    int token,
  ) async {
    await _stopBackgroundVoiceLease();
    if (!_isCurrent(token)) return;

    final leaseId = 'chat-voice-mode-$token';
    final requiresMicrophone = _requiresNativeBackgroundMicrophone(input);
    final background = _backgroundCoordinator!;

    _backgroundLeaseId = leaseId;
    _iosAudioSessionManagedExternally = true;

    await background.setExternalAudioSessionOwner(!requiresMicrophone);
    if (!_isCurrent(token)) {
      if (_backgroundLeaseId == leaseId) {
        _backgroundLeaseId = null;
      }
      await background.setExternalAudioSessionOwner(false);
      return;
    }

    try {
      await background.startVoiceLease(
        leaseId: leaseId,
        requiresMicrophone: requiresMicrophone,
      );
    } catch (error, stackTrace) {
      DebugLogger.error(
        'background-start-failed',
        scope: 'chat/voice_mode',
        error: error,
        stackTrace: stackTrace,
        data: {'requiresMicrophone': requiresMicrophone},
      );
    }
    if (!_isCurrent(token)) {
      if (_backgroundLeaseId == leaseId) {
        _backgroundLeaseId = null;
      }
      try {
        await background.stopVoiceLease(leaseId);
      } catch (_) {}
      await background.setExternalAudioSessionOwner(false);
      return;
    }

    _startBackgroundKeepAliveTimer(token, background);
  }

  bool _requiresNativeBackgroundMicrophone(VoiceModeInput input) {
    return _platform.isAndroid ||
        input.hasServerStt && (input.prefersServerOnly || !input.hasLocalStt);
  }

  void _startBackgroundKeepAliveTimer(
    int token,
    VoiceBackgroundPort background,
  ) {
    _backgroundKeepAliveTimer?.cancel();
    _backgroundKeepAliveTimer = Timer.periodic(_backgroundKeepAliveInterval, (
      _,
    ) {
      if (!_isCurrent(token) || !state.isActive) {
        _backgroundKeepAliveTimer?.cancel();
        _backgroundKeepAliveTimer = null;
        return;
      }
      _inBackground(background.keepAlive(), 'keep-alive');
    });
  }

  Future<void> _stopBackgroundVoiceLease([
    VoiceBackgroundPort? coordinator,
  ]) async {
    _backgroundKeepAliveTimer?.cancel();
    _backgroundKeepAliveTimer = null;
    _iosAudioSessionManagedExternally = false;

    final leaseId = _backgroundLeaseId;
    _backgroundLeaseId = null;
    final background = coordinator ?? _backgroundCoordinator;
    if (background == null) return;

    if (leaseId != null) {
      try {
        await background.stopVoiceLease(leaseId);
      } catch (error, stackTrace) {
        DebugLogger.error(
          'background-stop-failed',
          scope: 'chat/voice_mode',
          error: error,
          stackTrace: stackTrace,
        );
      }
    }

    await background.setExternalAudioSessionOwner(false);
  }

  /// A listen opens, or one opened under a reply goes on after it.
  void _listening() {
    _currentTranscript = '';
    _heardWords = false;
    // One that goes on has heard what it heard.
    if (!(_microphone?.isListening ?? false)) _heardFiller = false;
    // Under a reply, that stays shown.
    if (!_replying) {
      _doing = ChatVoiceModePhase.listening;
      state = _shown.copyWith(
        transcript: _heldWith(''),
        assistantPreview: '',
        clearSpokenResponse: true,
        intensity: 0,
        clearErrorMessage: true,
      );
    }
    _markConnected();
  }

  void _showLoudness(int intensity) {
    if (state.phase == ChatVoiceModePhase.listening) {
      state = state.copyWith(intensity: intensity);
    }
  }

  /// A capture the call needs could not start, or died. Under a reply Barge
  /// In is only given up; anything else ends the call.
  Future<void> _microphoneFailed(
    Object error,
    StackTrace stackTrace,
    int token,
  ) async {
    if (_awaitingFirstListen) {
      _firstListenFailure = (error, stackTrace);
      return;
    }
    final wish = _microphoneWish;
    if (wish != MicrophoneWish.bargeIn) {
      await _failWith(
        wish == MicrophoneWish.listening ? 'listen-failed' : 'wait-failed',
        error,
        stackTrace,
        token,
      );
      return;
    }
    DebugLogger.warning(
      'listen-under-reply-failed',
      scope: 'chat/voice_mode',
      data: {'errorType': error.runtimeType.toString()},
    );
    _facts.bargeInFailed = true;
  }

  MicrophoneWish get _microphoneWish => microphoneFor(
    paused: _paused,
    muted: _muted,
    replying: _replying,
    bargeIn:
        !_facts.bargeInFailed &&
        ref.read(appSettingsProvider).voiceBargeInEnabled &&
        (_microphone?.canListenUnderReply ?? false),
  );

  void _handleTranscriptEvent(VoiceTranscriptEvent event, int token) {
    if (!_isCurrent(token) || state.isMuted) return;

    _currentTranscript = event.text;
    _transcriptLanguage = event.language;
    final filler = isOnlyFillerSounds(event.text, language: event.language);
    // A cough is no silence, whether or not the recognizer finishes it.
    if (filler) _heardFiller = true;
    if (event.isFinal) _heardWords = event.text.trim().isNotEmpty;
    final ignored = event.isFinal && filler;
    if (state.isActive && !_paused) {
      state = state.copyWith(
        transcript: _heldWith(ignored ? '' : event.text),
      );
    }
    if (ignored) {
      DebugLogger.info('filler-sounds-ignored', scope: 'chat/voice_mode');
      return;
    }

    if (event.isFinal) {
      _inBackground(
        _handleFinalTranscript(
          (
            text: event.text,
            stillCaption: event.stillCaption,
            beforeMute: false,
          ),
          token,
        ),
        'final-transcript',
      );
    }
  }

  Future<void> _handleFinalTranscript(_FinalTranscript heard, int token) async {
    if (!_isCurrent(token) || _muted && !heard.beforeMute || _paused) {
      return;
    }

    final transcript = (
      text: heard.text.trim(),
      stillCaption: heard.stillCaption,
      beforeMute: heard.beforeMute,
    );
    if (transcript.text.isEmpty || _collects(transcript)) {
      return;
    }

    if (_sendingTranscript) {
      _enqueuePendingFinalTranscript(transcript);
      return;
    }

    await _drainFinalTranscripts(transcript, token);
  }

  /// The listen ended by itself: what it had heard and nobody sent counts as
  /// said. False when it had heard nothing.
  bool _listenEnded(int token) {
    final transcript = _voiceInput!.lastCompletedTranscriptSendable
        ? _currentTranscript.trim()
        : '';
    if (transcript.isEmpty ||
        isOnlyFillerSounds(transcript, language: _transcriptLanguage)) {
      return _heardWords || _heardFiller;
    }
    _inBackground(
      _handleFinalTranscript(
        (text: transcript, stillCaption: false, beforeMute: false),
        token,
      ),
      'listening-done',
    );
    return true;
  }

  Future<void> _drainFinalTranscripts(
    _FinalTranscript initial,
    int token,
  ) async {
    var heard = initial;

    while (true) {
      if (!_isCurrent(token) || _muted && !heard.beforeMute || _paused) {
        return;
      }

      final transcript = heard.text;
      if (transcript == _lastSubmittedTranscript) {
        final pending = _takePendingFinalTranscript();
        if (pending == null) {
          return;
        }
        heard = pending;
        continue;
      }

      _sendingTranscript = true;
      try {
        final assistantActive =
            _awaitingAssistant ||
            state.phase == ChatVoiceModePhase.sending ||
            state.phase == ChatVoiceModePhase.speaking;
        if (assistantActive &&
            !ref.read(appSettingsProvider).voiceBargeInEnabled) {
          _pendingFinalTranscripts.clear();
          return;
        }
        if (assistantActive
            ? _isEchoOfSpeech(heard)
            : _isEchoOfFinishedReply(heard)) {
          DebugLogger.info(
            'barge-in-echo-ignored',
            scope: 'chat/voice_mode',
            data: {'afterPlayback': !assistantActive},
          );
          if (!assistantActive && _currentTranscript.trim() == transcript) {
            _currentTranscript = '';
            state = state.copyWith(transcript: '');
          }
        } else if (assistantActive && state.waitsInChat) {
          // No voice stops an answer that waits in the chat.
          _saidMeanwhile.add(transcript);
        } else {
          if (assistantActive) {
            await _interruptAssistantForBargeIn(token);
          }
          if (!_isCurrent(token) || state.isMuted && !heard.beforeMute) return;
          _lastSubmittedTranscript = transcript;
          // Sent, they are the listen's no more, nor is a cough before them.
          if (_currentTranscript.trim() == transcript) _currentTranscript = '';
          _heardFiller = false;
          await _sendTranscript(_withSaidMeanwhile(transcript), token);
        }
      } finally {
        _sendingTranscript = false;
      }

      final pending = _takePendingFinalTranscript();
      if (pending == null || pending.text == transcript) {
        return;
      }
      heard = pending;
    }
  }

  Future<void> _heardNothing() async {
    if (_replying) {
      _facts.bargeInFailed = true;
      return;
    }
    if (_talk != null) return _setMuted(true);
    final (message, kind) = _nothingHeard;
    state = state.copyWith(errorMessage: message, errorKind: kind);
    _hold();
  }

  /// The person speaks: the reply before is over, held or not.
  void _beginTurn() {
    _showWaits(false);
    _facts.nextTurn();
    _speech?.drop();
  }

  /// The yes the chat was taken along with, until the call's first turn has it.
  EarlierMessagesYes? _firstTurn;

  /// On its way from the last word: the microphone and the speaker are waited
  /// for before the send counts it.
  Future<void> _sendTranscript(String transcript, int token) =>
      onItsWay(ref, () => _sendHeard(transcript, token));

  Future<void> _sendHeard(String transcript, int token) async {
    if (!_isCurrent(token)) return;
    _beginTurn();
    _doing = ChatVoiceModePhase.sending;

    try {
      await _microphone!.beginTurn();
      if (!_isCurrent(token)) return;
      final tts = _textToSpeech!;
      _assistantMessageIdsBeforeTurn = _answerIds(ref.read(chatMessagesProvider));
      _sayingAside = false;
      _asidePlayed = null;
      _stoppedInChat = null;
      ref.read(streamingContentProvider.notifier).set(null);
      await _speech!.prepare(openChatSpeech(ref.read));
      if (!_isCurrent(token)) {
        await _stopTtsAfterDispose(tts);
        return;
      }

      _assistantFinalized = false;
      _awaitingAssistant = true;
      _speech!.open();
      _doing = ChatVoiceModePhase.sending;
      _activeAssistantMessageId = null;
      _assistantSpeechChunks = const <String>[];
      _activeAssistantSpeechChunkIndex = -1;
      _finishedReplyChunks = const <String>[];
      _finishedReplyAt = null;

      // Paused while the words were on their way: they go, and the reply
      // waits. Why the call paused itself stays until it is resumed.
      state = _shown.copyWith(
        transcript: transcript,
        assistantPreview: '',
        clearSpokenResponse: true,
        intensity: 0,
        clearErrorMessage: !_paused,
      );

      await _backgroundCoordinator?.keepAlive();
      if (!_isCurrent(token)) return;
      final selectedToolIds = ref.read(toolIdsInUseProvider);
      if (!(_account?.speaks() ?? true)) return;
      final agreed = _firstTurn;
      _firstTurn = null;
      await ref.read(chatVoiceSendProvider)(
        ref,
        transcript,
        toolIds: selectedToolIds,
        isVoiceMode: true,
        agreed: agreed,
      );
      if (!_isCurrent(token) || !_awaitingAssistant) return;

      _activeAssistantMessageId ??= _activeAssistantMessage()?.id;
      _handleAssistantContentChanged();
      _handleChatMessagesChanged(ref.read(chatMessagesProvider));
    } on VoiceWordsNotSent catch (words) {
      if (!_isCurrent(token)) return;
      _tell(words.notice);
      _speechIsLost(token);
    } catch (error, stackTrace) {
      await _failWith('send-failed', error, stackTrace, token);
    }
  }

  Future<void> _interruptAssistantForBargeIn(int token) async {
    if (!_isCurrent(token)) return;
    _beginTurn();
    DebugLogger.info('barge-in', scope: 'chat/voice_mode');
    final tts = _textToSpeech!;
    await tts.stopStreamingTts();
    await tts.stop();
    if (!_isCurrent(token)) return;

    _stopAnswer(ref);
    _awaitingAssistant = false;
    _doing = ChatVoiceModePhase.starting;
    _assistantFinalized = true;
    _activeAssistantMessageId = null;
    _assistantSpeechChunks = const <String>[];
    _activeAssistantSpeechChunkIndex = -1;
    _assistantMessageIdsBeforeTurn = <String>{};
    state = state.copyWith(isSpeaking: false, clearSpokenResponse: true);
  }

  void _handleAssistantContentChanged([List<ChatMessage>? messages]) {
    if (_disposed ||
        !_awaitingAssistant ||
        !(_speech?.isOpen ?? false) ||
        _assistantFinalized) {
      return;
    }

    final text = _visibleAssistantText(messages);
    if (text == null) {
      return;
    }

    _syncAssistantSpeechChunks(text);
    state = state.copyWith(assistantPreview: text);
    _inBackground(_speech!.say(text), 'feed-tts');
  }

  void _handleChatMessagesChanged(List<ChatMessage> messages) {
    if (_disposed ||
        !_awaitingAssistant ||
        !(_speech?.isOpen ?? false) ||
        _assistantFinalized) {
      return;
    }

    final active = _activeAssistantMessage(messages);
    if (active == null) {
      return;
    }
    _activeAssistantMessageId ??= active.id;
    final error = active.error;
    if (error != null) {
      _assistantFinalized = true;
      final text = answerErrorWords(
        error,
        ref.read(coreStringsProvider),
        serverWords: false,
      );
      unawaited(_fail(text, _token, ChatVoiceModeError.message));
      return;
    }
    _handleAssistantContentChanged(messages);
    if (_followWaiting(ref, active)) return;
    // The transport marks `responseDone` on a terminal finish reason while
    // `isStreaming` can stay true until a later done event. Finalize on either
    // signal so the trailing TTS chunk is not held until transport close.
    if (!assistantMessageResponseCompleted(active)) {
      return;
    }

    _inBackground(_finishAssistantResponse(_token), 'finish-response');
  }

  Future<void> _finishAssistantResponse(int token) async {
    if (!_isCurrent(token) || _assistantFinalized) {
      return;
    }

    final finalText = _visibleAssistantText() ?? '';
    _syncAssistantSpeechChunks(finalText);
    state = state.copyWith(assistantPreview: finalText);

    _assistantFinalized = true;
    await _speech!.say(finalText, whole: true);
  }

  Future<void> _resumeAfterAssistantSpeech(
    int token, {
    required bool playedOut,
  }) async {
    if (!_isCurrent(token) || !_awaitingAssistant) {
      return;
    }
    if (_endedWithAnswer(ref, heard: playedOut)) return;

    _showWaits(false);
    _awaitingAssistant = false;
    _speech?.drop();
    _facts.bargeInFailed = false;
    _doing = ChatVoiceModePhase.starting;
    _pendingFinalTranscripts.clear();
    _lastSubmittedTranscript = null;
    _activeAssistantMessageId = null;
    // Barge-in keeps the recognizer listening through playback, so the end
    // of the reply can still come back as a transcript. The recognizer hears
    // from its start, before the microphone counts as open.
    final heardReply = _voiceInput?.isListening ?? false;
    _finishedReplyChunks = heardReply
        ? _asPlayed(_spokenChunks(playedOut: playedOut))
        : const <String>[];
    _finishedReplyAt = heardReply ? clock.now() : null;
    _assistantSpeechChunks = const <String>[];
    _activeAssistantSpeechChunkIndex = -1;
    _assistantMessageIdsBeforeTurn = <String>{};

    _sendSaidMeanwhile(token);
    if (!state.isActive || _muted || _paused) {
      if (state.isActive &&
          (state.isSpeaking || state.spokenResponse.isNotEmpty)) {
        state = state.copyWith(isSpeaking: false, clearSpokenResponse: true);
      }
    }
  }

  ChatMessage? _activeAssistantMessage([List<ChatMessage>? messages]) {
    final List<ChatMessage> all = messages ?? ref.read(chatMessagesProvider);
    final id = _activeAssistantMessageId;
    if (id != null) {
      for (final message in all.reversed) {
        if (message.id == id && message.role == 'assistant') {
          return message;
        }
      }
    }
    for (final message in all.reversed) {
      if (message.role == 'assistant' &&
          !_assistantMessageIdsBeforeTurn.contains(message.id)) {
        return message;
      }
    }
    return null;
  }

  String? _visibleAssistantText([List<ChatMessage>? messages]) {
    final message = _activeAssistantMessage(messages);
    if (message == null) return null;
    String shown(String text) => answerWordsToSpeak(
      text,
      chatId: ref.read(activeConversationProvider)?.id,
      model: message.model,
      streaming: message.isStreaming,
    );
    // Once the transport marks the response done it has flushed the buffered
    // text into the message, while `streamingContentProvider` may still hold
    // an earlier frame. The message is authoritative from that point.
    final settled =
        message.isStreaming &&
        assistantMessageResponseCompleted(message) &&
        message.content.isNotEmpty;
    if (!settled &&
        message.isStreaming &&
        _isLastStreamingAssistant(message, messages)) {
      final visible = ref.read(streamingContentProvider);
      if (visible != null && visible.isNotEmpty) return shown(visible);
    }
    return shown(message.content);
  }

  bool _isLastStreamingAssistant(
    ChatMessage message, [
    List<ChatMessage>? messages,
  ]) {
    final List<ChatMessage> all = messages ?? ref.read(chatMessagesProvider);
    if (all.isEmpty) return false;
    final last = all.last;
    return last.id == message.id &&
        last.role == 'assistant' &&
        last.isStreaming;
  }

  Future<void> _failWith(
    String event,
    Object error,
    StackTrace stackTrace,
    int token,
  ) async {
    if (!_isCurrent(token)) return;
    DebugLogger.error(
      event,
      scope: 'chat/voice_mode',
      error: error,
      stackTrace: stackTrace,
    );
    await _fail(error.toString(), token, _errorKindOf(error));
  }

  Future<void> _fail(
    String message,
    int token, [
    ChatVoiceModeError kind = ChatVoiceModeError.other,
  ]) async {
    if (!_isCurrent(token)) return;
    // Invalidate transcript/TTS callbacks before resources are detached. The
    // lifecycle gate may delay subscription cancellation, and a recognizer is
    // allowed to deliver buffered data or onDone after onError.
    final failureToken = ++_token;
    await _disposeResources(endCallKit: true, ownershipToken: failureToken);
    if (!_isCurrent(failureToken)) return;
    state = state.copyWith(
      phase: ChatVoiceModePhase.error,
      errorMessage: message,
      errorKind: kind,
      clearActiveCallId: true,
      clearSpokenResponse: true,
      intensity: 0,
    );
  }

  void _setError(
    String message, [
    ChatVoiceModeError kind = ChatVoiceModeError.other,
    VoiceCallRefusal? refusal,
  ]) {
    state = state.copyWith(
      phase: ChatVoiceModePhase.error,
      errorMessage: message,
      errorKind: kind,
      refusal: refusal,
      clearActiveCallId: true,
      clearSpokenResponse: true,
      intensity: 0,
    );
  }

  Future<void> _stopInternal({required bool endCallKit}) async {
    if (!_callIsLeft) return;

    final stopToken = ++_token;
    if (state.phase != ChatVoiceModePhase.ended) {
      state = state.copyWith(phase: ChatVoiceModePhase.ending);
    }
    try {
      await _disposeResources(
        endCallKit: endCallKit && !_stoppingFromCallKit,
        ownershipToken: stopToken,
      );
    } finally {
      if (_isCurrent(stopToken)) {
        _stoppingFromCallKit = false;
        state = state.over;
      }
    }
  }

  Future<void> _disposeResources({
    required bool endCallKit,
    required int ownershipToken,
  }) async {
    _leaveTalk();
    _oneAnswer?.leave();
    final heldSharedAudio = _holdsSharedAudio;
    final input = _voiceInput;
    final tts = _textToSpeech;
    final speechEnded = _speech?.ended;
    final callKit = _callKit;
    final callId = _activeCallId;
    final microphone = _microphone;
    final interruptionSub = _interruptionSub;
    final responseCaptureFailureSub = _responseCaptureFailureSub;
    final audioResponseCaptureFailureSub = _audioResponseCaptureFailureSub;
    final ttsSub = _ttsSub;
    final callKitSub = _callKitSub;
    final speakerphoneRouteSub = _speakerphoneRouteSub;
    final socketServiceSub = _socketServiceSub;
    final selectedModelSub = _selectedModelSub;
    final elapsedTimer = _elapsedTimer;
    final backgroundKeepAliveTimer = _backgroundKeepAliveTimer;
    final backgroundLeaseId = _backgroundLeaseId;
    final socketBackgroundLease = _socketBackgroundLease;
    final backgroundCoordinator = _backgroundCoordinator;
    final audioSessionCoordinator = _audioSessionCoordinator;
    final realtime = _realtime;
    final realtimeHost = _realtimeHost;
    final realtimeSub = _realtimeSub;
    final realtimeChatSub = _realtimeChatSub;

    // Detach this session's instance state before the first await. A stale
    // teardown can then finish its captured resources without a later finally
    // block nulling services or resetting flags installed by a replacement
    // start.
    _activeCallId = null;
    _elapsedTimer = null;
    _microphone = null;
    _interruptionSub = null;
    final microphoneClosed = microphone?.close();
    _responseCaptureFailureSub = null;
    _audioResponseCaptureFailureSub = null;
    _ttsSub = null;
    _callKitSub = null;
    _speakerphoneRouteSub = null;
    _socketServiceSub = null;
    _selectedModelSub = null;
    _backgroundKeepAliveTimer = null;
    _backgroundLeaseId = null;
    _socketBackgroundLease = null;
    _voiceInput = null;
    _textToSpeech = null;
    _callKit = null;
    _iosAudioSessionManagedExternally = false;
    _usesOpenWebUiTransport = false;
    _realtime = null;
    _realtimeAudio?.close();
    _realtimeAudio = null;
    _realtimeHost = null;
    _realtimeSub = null;
    _realtimeChatSub = null;
    realtimeChatSub?.close();
    final account = _account;
    _account = null;
    // Its ending is this teardown's own; nothing listens for it any more.
    unawaited(realtimeSub?.cancel());
    // Ends the realtime voice and saves what it had not saved yet.
    final realtimeEnded = realtime?.end();
    // Words on their way into the chat are the account's until they are there.
    if (realtime != null && realtimeHost != null) {
      if (account != null) _accountsOwed.add(account);
      unawaited(
        realtimeHost.wordsOver.then((_) {
          if (_accountsOwed.remove(account)) account?.close();
        }),
      );
    } else {
      account?.close();
    }
    elapsedTimer?.cancel();
    backgroundKeepAliveTimer?.cancel();
    selectedModelSub?.close();
    socketServiceSub?.close();
    socketBackgroundLease?.dispose();
    _resetRuntime();

    try {
      await _serviceLifecycleGate.runCleanupExclusive(() async {
        bool replacementOwnsInput() =>
            !_isCurrent(ownershipToken) && _voiceInput != null;
        bool replacementOwnsTts() =>
            !_isCurrent(ownershipToken) && _textToSpeech != null;
        // A controller whose call never took the shared call audio (one
        // refused before admission, say) leaves it to whoever holds it.
        bool replacementOwnsSharedAudio() =>
            !heldSharedAudio ||
            (!_isCurrent(ownershipToken) &&
                (_voiceInput != null ||
                    _textToSpeech != null ||
                    _backgroundLeaseId != null));

        // Before the audio session goes, so the call's audio stops first.
        await _runTeardownStep('realtime-audio-end', () async {
          if (realtime == null) return;
          await Future.any([realtime.audioEnded, realtimeEnded!]);
        });
        await _runTeardownStep('tts-subscription-cancel', () async {
          await ttsSub?.cancel();
        });
        await _runTeardownStep('speech-end', () async => speechEnded);
        await _runTeardownStep('streaming-tts-stop', () async {
          if (!replacementOwnsTts()) {
            await tts?.stopStreamingTts();
          }
        });
        await _runTeardownStep('tts-stop', () async {
          if (!replacementOwnsTts()) {
            await tts?.stop();
          }
        });
        await _runTeardownStep('interruption-subscription-cancel', () async {
          await interruptionSub?.cancel();
        });
        await _runTeardownStep('microphone-close', () async {
          await microphoneClosed;
        });
        await _runTeardownStep('input-capture-failure-cancel', () async {
          await responseCaptureFailureSub?.cancel();
        });
        await _runTeardownStep('audio-capture-failure-cancel', () async {
          await audioResponseCaptureFailureSub?.cancel();
        });
        await _runTeardownStep('voice-input-stop', () async {
          if (!replacementOwnsInput()) {
            await input?.stopListening();
          }
        });
        await _runTeardownStep('response-wait-capture-stop', () async {
          if (!replacementOwnsSharedAudio()) {
            await audioSessionCoordinator?.endResponseWaitCapture();
          }
        });
        // Its own step: a stop that throws must not leave the shared engine on
        // the call route, where read-aloud does not belong.
        await _runTeardownStep('tts-call-route-release', () async {
          if (!replacementOwnsTts()) {
            tts?.setVoiceCallActive(false);
          }
        });
        await _runTeardownStep('background-lease-stop', () async {
          if (backgroundLeaseId != null) {
            await backgroundCoordinator?.stopVoiceLease(backgroundLeaseId);
          }
        });
        await _runTeardownStep('background-audio-owner-release', () async {
          if (!replacementOwnsSharedAudio()) {
            await backgroundCoordinator?.setExternalAudioSessionOwner(false);
          }
        });
        await _runTeardownStep('audio-session-deactivate', () async {
          if (!replacementOwnsSharedAudio()) {
            await audioSessionCoordinator?.deactivate();
          }
        });
        await _runTeardownStep('callkit-subscription-cancel', () async {
          await callKitSub?.cancel();
        });
        await _runTeardownStep(
          'speakerphone-route-subscription-cancel',
          () async {
            await speakerphoneRouteSub?.cancel();
          },
        );
        if (endCallKit && callId != null) {
          await _runTeardownStep('callkit-end', () async {
            await callKit?.endCall(callId);
          });
        }
        // Last: a session may take its time to close, and the system's call
        // and audio are not kept for that.
        await _runTeardownStep('realtime-end', () async {
          try {
            await realtimeEnded;
          } finally {
            // Answers still running go on in the chat, unfollowed.
            realtimeHost?.close();
          }
        });
      });
    } on TimeoutException catch (error, stackTrace) {
      DebugLogger.error(
        'teardown-lifecycle-timeout',
        scope: 'chat/voice_mode',
        error: error,
        stackTrace: stackTrace,
      );
    }
    // Free for another chat's call once this teardown is over (a failed call
    // included), unless a start of this controller took it meanwhile.
    if (_isCurrent(ownershipToken)) _releaseSharedAudio();
  }

  Future<void> _runTeardownStep(
    String step,
    Future<void> Function() teardown,
  ) async {
    try {
      await teardown();
    } catch (error, stackTrace) {
      DebugLogger.error(
        'teardown-step-failed',
        scope: 'chat/voice_mode',
        error: error,
        stackTrace: stackTrace,
        data: {'step': step},
      );
    }
  }

  void _resetRuntime({EarlierMessagesYes? firstTurn}) {
    _forgetTalks();
    _dropsLastWords = false;
    _firstTurn = firstTurn;
    _bargeInSettingSub?.close();
    _bargeInSettingSub = null;
    _selectedModelSub?.close();
    _selectedModelSub = null;
    _socketServiceSub?.close();
    _socketServiceSub = null;
    _socketBackgroundLease?.dispose();
    _socketBackgroundLease = null;
    _usesOpenWebUiTransport = false;
    _currentTranscript = '';
    _heardWords = false;
    _heardFiller = false;
    _activeCallId = null;
    _activeAssistantMessageId = null;
    _assistantMessageIdsBeforeTurn = <String>{};
    _assistantFinalized = false;
    _iosAudioSessionManagedExternally = false;
    _markedCallConnected = false;
    _speech?.drop();
    _speech = null;
    _facts.reset();
    _firstListenFailure = null;
    _awaitingFirstListen = false;
    _pendingFinalTranscripts.clear();
    _saidMeanwhile.clear();
    _lastSubmittedTranscript = null;
    _sendingTranscript = false;
    _assistantSpeechChunks = const <String>[];
    _activeAssistantSpeechChunkIndex = -1;
    _finishedReplyChunks = const <String>[];
    _finishedReplyAt = null;
  }

  void _replaceSocketBackgroundLease(SocketService? socket) {
    final replacement = !_disposed && _usesOpenWebUiTransport && state.isActive
        ? socket?.acquireBackgroundActivityLease()
        : null;
    final previous = _socketBackgroundLease;
    _socketBackgroundLease = replacement;
    previous?.dispose();
  }

  void _updateVoiceTransport(Model? model) {
    if (_usesOpenWebUiTransport ||
        model == null ||
        !voiceCallUsesOpenWebUiTransport(ref, model)) {
      return;
    }
    _usesOpenWebUiTransport = true;
    _replaceSocketBackgroundLease(ref.read(socketServiceProvider));
  }

  void _syncAssistantSpeechChunks(String text) {
    _assistantSpeechChunks = _textToSpeech!.splitReplyForSpeech(text);

    final index = _activeAssistantSpeechChunkIndex;
    if (!_sayingAside && index >= 0 && index < _assistantSpeechChunks.length) {
      final chunk = _assistantSpeechChunks[index];
      if (chunk != state.spokenResponse) {
        state = state.copyWith(
          spokenResponse: chunk,
          clearSpokenProgress: true,
        );
      }
    }
  }

  void _handleTtsChunkStarted(int chunkIndex) {
    if (!_awaitingAssistant || !(_speech?.isOpen ?? false)) {
      return;
    }

    _sayingAside = chunkIndex < 0;
    if (_sayingAside) {
      _noteAside();
      state = state.copyWith(clearSpokenResponse: true);
      return;
    }

    _activeAssistantSpeechChunkIndex = chunkIndex;
    if (chunkIndex >= _assistantSpeechChunks.length) {
      _syncAssistantSpeechChunks(state.assistantPreview);
    }

    if (chunkIndex >= _assistantSpeechChunks.length) {
      state = state.copyWith(clearSpokenResponse: true);
      return;
    }

    state = state.copyWith(
      spokenResponse: _assistantSpeechChunks[chunkIndex],
      clearSpokenProgress: true,
    );
  }

  void _handleTtsWordProgress(int start, int end) {
    if (!_awaitingAssistant ||
        !(_speech?.isOpen ?? false) ||
        state.spokenResponse.trim().isEmpty) {
      return;
    }

    state = state.copyWith(spokenWordStart: start, spokenWordEnd: end);
  }

  void _startElapsedTimer(int token) {
    _elapsedTimer?.cancel();
    _elapsedTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!_isCurrent(token)) {
        _elapsedTimer?.cancel();
        return;
      }
      final startedAt = state.startedAt;
      if (startedAt == null) return;
      state = state.copyWith(elapsed: DateTime.now().difference(startedAt));
    });
  }

  Future<void> _enqueue(Future<void> Function() action) {
    if (_disposed) return Future<void>.value();
    final next = _serial.then((_) async {
      if (_disposed) return;
      await action();
    });
    _serial = next.catchError((_) {});
    return next;
  }

  void _cancelPendingStartReadiness() {
    final cancellation = _pendingStartReadinessCancellation;
    if (cancellation != null && !cancellation.isCompleted) {
      cancellation.complete();
    }
  }

  bool _isCurrent(int token) => !_disposed && token == _token;

  Future<void> _cancelSubscriptionAfterDispose(
    StreamSubscription<dynamic>? subscription,
  ) async {
    try {
      await subscription?.cancel();
    } catch (_) {}
  }

  Future<void> _stopVoiceInputAfterDispose(VoiceModeInput? input) async {
    try {
      await input?.stopListening();
    } catch (_) {}
  }

  Future<void> _stopTtsAfterDispose(VoiceModeSpeech? tts) async {
    try {
      await tts?.stopStreamingTts();
    } catch (_) {}
    try {
      await tts?.stop();
    } catch (_) {}
  }

  Future<void> _stopBackgroundVoiceLeaseAfterDispose(
    VoiceBackgroundPort? coordinator,
  ) async {
    try {
      await _stopBackgroundVoiceLease(coordinator);
    } catch (_) {}
  }

  Future<void> _deactivateAudioSessionAfterDispose(
    VoiceAudioSessionPort? coordinator,
  ) async {
    try {
      await coordinator?.deactivate();
    } catch (_) {}
  }

  Future<void> _endResponseWaitCaptureAfterDispose(
    VoiceAudioSessionPort? coordinator,
  ) async {
    try {
      await coordinator?.endResponseWaitCapture();
    } catch (_) {}
  }

  Future<void> _endCallAfterDispose(
    VoiceCallKitPort? callKit,
    String callId,
  ) async {
    try {
      await callKit?.endCall(callId);
    } catch (_) {}
  }
}
