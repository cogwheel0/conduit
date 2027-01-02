import 'dart:async';
import 'dart:convert';

import 'package:uuid/uuid.dart';

import 'package:conduit_core/features/chat/services/answer_failure_rules.dart'
    show AnswerErrorCode, answerErrorCodeOfException;
import 'package:conduit_core/voice/voice_events.dart'
    show VoiceInputUnavailableException;
import 'package:conduit_core/voice/voice_session.dart' show ChatVoiceModeError;
import 'package:conduit_core/utils/debug_logger.dart';

import 'bridge_call_host.dart';
import 'realtime_bridge_transport.dart' show RealtimeBridgeException;
import 'realtime_call_ports.dart';
import 'realtime_call_state.dart';

/// Opens a GPT-Live session for a WebRTC offer, seeded with [history], and
/// returns the answer SDP.
typedef GptLiveSessionOpener = Future<String> Function(
  String offer,
  List<Map<String, Object?>> history,
);

/// The longest text one `session.commentary.append` carries; OpenAI's cap is
/// 500 tokens. Hermes's desktop client uses the same bound.
const kGptLiveCommentaryCharacters = 1400;

/// [text] in pieces of at most [limit] characters, cut after a sentence
/// where it can be and at the limit where it cannot.
List<String> chunkForCommentary(
  String text, {
  int limit = kGptLiveCommentaryCharacters,
}) {
  if (limit <= 0) throw ArgumentError.value(limit, 'limit', 'must be positive');
  final chunks = <String>[];
  var rest = text.trim();
  while (rest.length > limit) {
    var cut = -1;
    for (final match in RegExp(r'[.!?。！？](\s|$)|\n').allMatches(rest)) {
      if (match.end > limit) break;
      cut = match.end;
    }
    if (cut <= 0) cut = limit;
    chunks.add(rest.substring(0, cut).trim());
    rest = rest.substring(cut).trim();
  }
  if (rest.isNotEmpty) chunks.add(rest);
  return chunks;
}

/// One stretch of speech heard in the call, until a pause ends it.
final class _Fragment {
  _Fragment(this.user, this.text, this.at);

  final bool user;
  String text;

  /// When its latest words were heard.
  DateTime at;
  var ended = false;

  /// How much of [text] a request has taken, or a turn before that request.
  var owned = 0;
}

/// A call whose voice is OpenAI's GPT-Live, opened by a Hermes gateway that
/// keeps the key; the audio flows over WebRTC and the voice's events over a
/// data channel.
///
/// Follows Hermes's own desktop client: GPT-Live takes its own turns, and a
/// request it delegates carries no text, so the request is the user's latest
/// words and the spoken conversation of the last few minutes goes with it as
/// context. What the chat's model answers is handed back as commentary for
/// the voice to say, and its progress as quiet thinking.
final class GptLiveCallEngine implements RealtimeCallEngine {
  GptLiveCallEngine({
    required RealtimeWebRtcMediaPort media,
    required GptLiveSessionOpener open,
    required BridgeCallHost host,
    this.history = const [],
    String? callId,
    DateTime Function()? clock,
    this.startTimeout = const Duration(seconds: 15),
    this.closeTimeout = const Duration(seconds: 15),
  }) : _media = media,
       _open = open,
       _host = host,
       _clock = clock ?? DateTime.now,
       callId = callId ?? const Uuid().v4();

  final RealtimeWebRtcMediaPort _media;
  final GptLiveSessionOpener _open;
  final BridgeCallHost _host;
  final DateTime Function() _clock;

  /// The chat the voice starts with.
  final List<Map<String, Object?>> history;

  /// Identifies this call in the `meta.voice` of what it hands over.
  final String callId;
  final Duration startTimeout;
  final Duration closeTimeout;

  static const _contextWindow = Duration(minutes: 5);
  static const _contextFragments = 80;
  static const _speechSettle = Duration(milliseconds: 1200);

  /// GPT-Live opens a delegation within a few seconds of its reply, if at all
  /// (Hermes's own time, `voice-live-utterance-hold.ts`).
  static const _delegationWait = Duration(seconds: 3);

  final _states = StreamController<RealtimeCallState>.broadcast();
  var _state = const RealtimeCallState();
  final _subscriptions = <StreamSubscription<Object?>>[];
  final _started = Completer<void>();
  final _closed = Completer<void>();
  final _fragments = <_Fragment>[];
  var _eventCount = 0;
  var _ended = false;
  Timer? _speechTimer;
  _Delegation? _running;
  var _paused = false;
  final _waiting = <(String, Map<String, Object?>)>[];

  /// Whether the user's latest words went to nobody, so far.
  var _wentToNobody = false;

  /// How often the user began to speak, and how many of those times the voice
  /// is done with.
  var _spoken = 0;
  var _answered = 0;

  /// Whether the voice was given a result and has said nothing since.
  var _resultWaits = false;
  Timer? _quietTimer;

  /// Replaced requests stopping, in order: the chat takes a new request only
  /// once every older answer has stopped.
  Future<void> _stopping = Future.value();

  final _audioEnded = Completer<void>();

  @override
  Future<void> get audioEnded => _audioEnded.future;

  @override
  RealtimeCallState get state => _state;

  @override
  Stream<RealtimeCallState> get states => _states.stream;

  void _update(RealtimeCallState next) {
    final last = _fragments.lastOrNull;
    // Quiet ends the speech before it is known who answered.
    final shown =
        last != null &&
        !last.user &&
        (next.assistantSpeaking || next.ownReply || _wentToNobody);
    _state = next.copyWith(
      assistantCaption: shown ? last.text.trim() : '',
      missed: requestMissesWords(
        latest: _spoken,
        given: _works ? _running!.given : null,
        finished: _answered,
      ),
      request: () => _works ? _running!.request : null,
      stopping: _works && _running!.stopping,
    );
    if (!_states.isClosed) _states.add(_state);
  }

  bool get _works => _running?.settled == false;

  @override
  Future<void> connect(Future<void> audio) async {
    try {
      try {
        await audio;
      } on Object {
        throw const VoiceInputUnavailableException(
          'Could not start the microphone.',
        );
      }
      if (_ended) return;
      final offer = await _media.createOffer();
      // Hung up while the microphone opened: no session is opened for it.
      if (_ended) return;
      _subscriptions
        ..add(_media.messages.listen(_onMessage))
        ..add(
          _media.states.listen((state) {
            if (state == RealtimeMediaState.failed ||
                state == RealtimeMediaState.closed) {
              unawaited(_fail('Voice connection closed.'));
            }
          }),
        )
        ..add(
          _media.levels.listen((levels) {
            if (_ended) return;
            // A muted microphone sends nothing, whatever it hears.
            _update(
              _state.copyWith(
                inputLevel: _state.muted ? 0 : levels.input,
                outputLevel: levels.output,
              ),
            );
          }),
        );
      final answer = await _open(offer, history);
      if (_ended) return;
      await _media.acceptAnswer(answer);
      await _started.future.timeout(startTimeout);
      if (_ended) return;
      _update(_state.copyWith(phase: RealtimeCallPhase.live));
      if (_state.held) _hush();
    } on Object catch (error) {
      // An ending call's own teardown is not a failure to start.
      if (_ended) return;
      final (message, kind) = switch (error) {
        // The gateway's own request can run out of time too.
        _ when answerErrorCodeOfException(error) == AnswerErrorCode.timedOut =>
          ('Voice connection timed out.', ChatVoiceModeError.timeout),
        StateError(:final message) => (message, ChatVoiceModeError.other),
        VoiceInputUnavailableException(:final message) => (
          message,
          ChatVoiceModeError.inputUnavailable,
        ),
        _ => ('Could not start the voice call.', ChatVoiceModeError.other),
      };
      await _fail(message, kind);
      throw RealtimeBridgeException(message, kind: kind);
    }
  }

  void _send(String type, Map<String, Object?> fields) {
    if (_ended && type != 'session.close') return;
    // What the voice would say waits for the call to resume.
    if ((_paused || _state.held) && type == 'session.commentary.append') {
      _waiting.add((type, fields));
      return;
    }
    _media.send(
      jsonEncode({
        'type': type,
        'event_id': 'conduit_${++_eventCount}_$callId',
        ...fields,
      }),
    );
  }

  void _onMessage(String message) {
    final Object? event;
    try {
      event = jsonDecode(message);
    } on FormatException {
      return;
    }
    if (event is! Map) return;
    switch (event['type']) {
      case 'session.started':
        if (!_started.isCompleted) _started.complete();
      case 'session.input_transcript.delta':
        _heard(user: true, event['delta']);
      case 'session.output_transcript.delta':
        _heard(user: false, event['delta']);
      case 'session.delegation.created':
        final delegation = event['delegation'];
        final id = delegation is Map ? delegation['id'] : null;
        if (id is String) unawaited(_delegate(id));
      case 'session.closed':
        if (!_closed.isCompleted) _closed.complete();
        final reason = event['reason'];
        if (!_ended) {
          unawaited(
            reason == 'close_requested' || reason == 'remote_hangup'
                ? end()
                : _fail(
                    reason == 'expired'
                        ? 'The call reached its time limit. Start a new call.'
                        : 'The voice call ended.',
                  ),
          );
        }
      case 'error':
        final error = event['error'];
        final code = error is Map ? error['code'] : null;
        // An update that did not fully land; the call goes on.
        if (code == 'context_injection_incomplete') return;
        DebugLogger.warning(
          'gpt-live-error',
          scope: 'realtime/gpt_live',
          data: {'code': code},
        );
    }
  }

  void _heard(Object? delta, {required bool user}) {
    if (delta is! String || delta.isEmpty) return;
    final last = _fragments.isEmpty ? null : _fragments.last;
    final goesOn = last != null && last.user == user && !last.ended;
    // A space alone is nobody's turn.
    if (!goesOn && delta.trim().isEmpty) return;
    _follow(user: user, begins: !goesOn);
    if (goesOn) {
      last
        ..text += delta
        ..at = _clock();
    } else {
      _fragments.add(_Fragment(user, delta, _clock()));
    }
    if (user) _hearUnasked();
    _update(
      user
          ? _state.copyWith(
              userCaption: _fragments.last.text.trim(),
              userSpeaking: true,
              ownReply: false,
            )
          : _state.copyWith(assistantSpeaking: true, ownReply: false),
    );
    // Transcripts come without turn ends; quiet means the turn is over.
    _speechTimer?.cancel();
    _speechTimer = Timer(_speechSettle, () {
      if (_fragments.isNotEmpty) _fragments.last.ended = true;
      if (!_ended) {
        _update(_state.copyWith(userSpeaking: false, assistantSpeaking: false));
      }
    });
  }

  /// Follows whether the voice answers by itself, which it says in no event.
  void _follow({required bool user, required bool begins}) {
    if (user && begins && _fragments.isNotEmpty && !_fragments.last.user) {
      // The voice has answered what came before, or said something else.
      if (_wentToNobody) _letGoUnasked();
      _unaskedTurn++;
    }
    if (!user) {
      // What it was already saying goes on first.
      if (begins) _resultWaits = false;
    } else if (begins) {
      _spoken++;
      _wentToNobody = !_resultWaits && !_works;
    }
    _awaitQuiet();
  }

  /// The turn of the user's words that no request has and the voice has not
  /// answered, for the host: each turn is let go of by itself.
  var _unaskedTurn = 0;
  String get _unasked => 'unasked-$_unaskedTurn';

  /// The voice has answered the latest turn itself.
  void _letGoUnasked() => _host.letGo(_unasked);

  /// However long ago they were said: the chat is owed them.
  void _hearUnasked() {
    final words = [
      for (final fragment in _latestTurn(_fragments))
        fragment.text.substring(fragment.owned).trim(),
    ].where((words) => words.isNotEmpty).join(' ');
    words.isEmpty ? _host.letGo(_unasked) : _host.heard(_unasked, words);
  }

  /// The latest request takes its words; those said too long before it for it
  /// to have them stay owed.
  void _takeRequest() {
    for (final fragment in _latestTurn(_recent())) {
      fragment.owned = fragment.text.length;
    }
    _hearUnasked();
    for (final fragment in _latestTurn(_fragments)) {
      fragment.owned = fragment.text.length;
    }
    _unaskedTurn++;
  }

  void _awaitQuiet() {
    _quietTimer?.cancel();
    _quietTimer = Timer(_delegationWait, () {
      if (_ended) return;
      // Also when the voice said nothing to them: nobody else heard them.
      _answered = _spoken;
      final own = _wentToNobody && !_fragments.last.user;
      if (own) _letGoUnasked();
      _update(_state.copyWith(ownReply: own ? true : null));
    });
  }

  /// What was said in the last few minutes, as Hermes's client keeps it.
  List<_Fragment> _recent() {
    final since = _clock().subtract(_contextWindow);
    return _fragments
        .where((fragment) => !fragment.at.isBefore(since))
        .toList();
  }

  /// The user's latest words: what they said, in the last few minutes, since
  /// the voice last spoke.
  String _latestRequest() =>
      [for (final fragment in _latestTurn(_recent())) fragment.text.trim()]
          .join(' ')
          .trim();

  /// What the user said last of [fragments], until the voice spoke before it.
  static Iterable<_Fragment> _latestTurn(List<_Fragment> fragments) => fragments
      .reversed
      .skipWhile((fragment) => !fragment.user)
      .takeWhile((fragment) => fragment.user)
      .toList()
      .reversed;

  /// The spoken conversation of the last few minutes, as Hermes reads it.
  String _recentConversation() {
    final recent = _recent();
    final kept = recent.length > _contextFragments
        ? recent.sublist(recent.length - _contextFragments)
        : recent;
    // One line per turn, however many pauses it had.
    final turns = <(bool, String)>[];
    for (final fragment in kept) {
      final text = fragment.text.trim();
      if (turns.isNotEmpty && turns.last.$1 == fragment.user) {
        turns.last = (fragment.user, '${turns.last.$2} $text');
      } else {
        turns.add((fragment.user, text));
      }
    }
    return turns
        .map((turn) => '${turn.$1 ? 'User' : 'Voice assistant'}: ${turn.$2}')
        .join('\n');
  }

  Future<void> _delegate(String delegationId) async {
    // A request that arrives while the call closes replaces nothing: the
    // answer still running goes on in the chat.
    if (_ended) return;
    _wentToNobody = false;
    final request = _latestRequest();
    _takeRequest();
    if (request.isNotEmpty) _host.heard(delegationId, request);
    final previous = _running;
    final delegation = _running = _Delegation(delegationId, _spoken);
    _update(_state.copyWith(ownReply: false));
    if (previous != null && !previous.settled) {
      previous.settled = true;
      _dropHeldNotices(previous);
      _stopTold(previous);
    }
    // Until nothing more is stopping, including stops chained meanwhile.
    for (var stopping = _stopping; ; stopping = _stopping) {
      await stopping;
      if (identical(stopping, _stopping)) break;
    }
    // A newer request came while the older one stopped; this one is over.
    if (delegation.settled) return _host.letGo(delegationId);
    if (_ended || request.isEmpty) {
      _host.letGo(delegationId);
      _settle(delegation, "I didn't catch the request. Ask me again.");
      return;
    }
    _send('session.thinking.append', {
      'delegation_id': delegationId,
      'content': 'The chat is working on this. It is not done yet.',
    });
    _update(_state.copyWith(working: true, approval: false));
    final DelegatedTurn turn;
    try {
      final placing = delegation.placing = _host.delegate(
        request,
        userVoice: {'call_id': callId, 'delegation_id': delegationId},
        spokenContext: _recentConversation(),
      );
      turn = await placing;
    } on Object {
      if (delegation.settled) return;
      _settle(delegation, 'That request could not be sent to the chat.');
      return;
    }
    // Replaced or stopped meanwhile, which stops it now that it is there.
    if (delegation.settled || delegation.stopping) return;
    // The call ended meanwhile; the answer goes on in the chat.
    if (_ended) {
      turn.close();
      return;
    }
    delegation.turn = turn;
    if (turn.state == DelegatedTurnState.deferred) {
      _settle(
        delegation,
        'The chat is busy with another answer. Ask again when it finishes.',
      );
      return;
    }
    delegation.subscription = turn.changes.listen(
      (_) => _onTurnChanged(delegation),
    );
    _onTurnChanged(delegation);
  }

  /// Stops [delegation], which the voice takes for over already: before the
  /// next request, and once the chat has it if it is still being handed over.
  void _stopTold(_Delegation delegation) => _stopAfter(() async {
    await delegation.subscription?.cancel();
    await (await _placed(delegation))?.cancel(owed: true);
  });

  /// [delegation]'s turn once the chat has it; null when it was never sent.
  Future<DelegatedTurn?> _placed(_Delegation delegation) async =>
      delegation.turn ??
      await delegation.placing?.then<DelegatedTurn?>(
        (turn) => turn,
        onError: (Object _) => null,
      );

  void _stopAfter(Future<void> Function() stop) {
    _stopping = _stopping.then((_) => stop()).catchError((Object _) {});
  }

  void _onTurnChanged(_Delegation delegation) {
    final turn = delegation.turn;
    if (turn == null || delegation.settled) return;
    if (turn.state == DelegatedTurnState.working) {
      delegation.askedForApproval = false;
    }
    switch (turn.state) {
      case DelegatedTurnState.approval:
        if (!delegation.askedForApproval) {
          delegation.askedForApproval = true;
          _send('session.commentary.append', {
            'delegation_id': delegation.id,
            'content':
                'Something needs the user in the chat: an approval or a '
                'question. The work waits until they answer there.',
          });
        }
        _update(_state.copyWith(approval: true));
      case DelegatedTurnState.completed:
        _settle(
          delegation,
          turn.answer.trim().isEmpty
              ? 'The chat finished that without anything to say.'
              : turn.answer,
        );
      case DelegatedTurnState.failed:
        _settle(delegation, 'That request failed. Nothing is running now.');
      // Told by whoever stopped it.
      case DelegatedTurnState.cancelled:
        break;
      case DelegatedTurnState.deferred:
        _settle(
          delegation,
          'The chat is busy with another answer. Ask again when it finishes.',
        );
      case DelegatedTurnState.working:
        _dropHeldNotices(delegation);
        _update(_state.copyWith(approval: false));
    }
  }

  /// Hands the voice what to say about [delegation], and closes it.
  void _settle(_Delegation delegation, String result) {
    delegation.settled = true;
    unawaited(delegation.subscription?.cancel());
    _dropHeldNotices(delegation);
    _resultWaits = true;
    for (final chunk in chunkForCommentary(result)) {
      _send('session.commentary.append', {
        'delegation_id': delegation.id,
        'content': chunk,
      });
    }
    if (identical(_running, delegation)) {
      _update(_state.copyWith(working: false, approval: false));
    }
  }

  @override
  Future<void> stopWork(int request) async {
    final delegation = _running;
    if (_ended ||
        delegation == null ||
        delegation.settled ||
        delegation.request != request ||
        delegation.stopping) {
      return;
    }
    delegation.stopping = true;
    _update(_state);
    final told = Completer<void>();
    final wait = Timer(stopAnswerWait, () {
      _stopAnswered(delegation, DelegatedStop.unconfirmed);
      if (!told.isCompleted) told.complete();
    });
    // The next request waits for this stop, as for that of a replaced one.
    _stopAfter(() async {
      final turn = await _placed(delegation);
      final handedOver = delegation.turn == null;
      _stopAnswered(
        delegation,
        // Never sent, or it could not be.
        await turn?.cancel(owed: handedOver || delegation.settled) ??
            DelegatedStop.stopped,
      );
    });
    unawaited(
      _stopping.whenComplete(() {
        wait.cancel();
        if (!told.isCompleted) told.complete();
      }),
    );
    await told.future;
  }

  /// Tells the voice what came of stopping [delegation], once.
  void _stopAnswered(_Delegation delegation, DelegatedStop stop) {
    delegation.stopping = false;
    if (delegation.settled) return;
    switch (stop) {
      case DelegatedStop.stopped:
        _settle(delegation, _stopped);
      case DelegatedStop.unconfirmed:
        _settle(delegation, _unconfirmed);
      case DelegatedStop.notAsked:
        // Still owed when it was being handed over, else it goes on.
        if (delegation.turn == null) return _settle(delegation, _unconfirmed);
        _send('session.commentary.append', {
          'delegation_id': delegation.id,
          'content':
              'That request could not be stopped just now, as the chat works '
              'on another answer too. It goes on.',
        });
        _update(_state);
    }
  }

  static const _stopped = 'That request was stopped.';
  static const _unconfirmed =
      'That request was asked to stop, but the chat has not confirmed it. It '
      'may still be running.';

  @override
  void setMuted(bool muted) {
    if (_state.muted == muted) return;
    _media.setMicrophoneEnabled(!muted);
    // The session of a held call is muted already, and stays so until then.
    if (!_state.held) _sendMuted(muted);
    _update(
      _state.copyWith(
        muted: muted,
        userSpeaking: muted ? false : null,
        // A muted microphone sends nothing from now on.
        inputLevel: muted ? 0 : null,
      ),
    );
  }

  void _sendMuted(bool muted) => _send(
    muted ? 'session.input_audio.mute' : 'session.input_audio.unmute',
    const {},
  );

  @override
  void interrupt() {
    // A reply cut off is no answer.
    _quietTimer?.cancel();
    _wentToNobody = false;
    if (_answered < _spoken) _awaitQuiet();
    _update(_state);
    _send('session.instructions.append', {
      'delegation_id': null,
      'content': 'Stop speaking now and listen to the user.',
    });
  }

  /// Forgets what a paused call held about [delegation] waiting for the
  /// user, once it no longer waits: resuming must not say it still does.
  void _dropHeldNotices(_Delegation delegation) {
    _waiting.removeWhere((held) => held.$2['delegation_id'] == delegation.id);
  }

  @override
  Future<void> openAudio() async {
    if (_ended) return;
    await _media.openMicrophone();
    // Its end may still wait for the session, with the media open.
    if (_ended) await _media.releaseMicrophone();
  }

  @override
  void setHeld(bool held) {
    if (_ended) return;
    if (!held) return _takeAudioBack();
    // First of all: nothing the session does keeps the microphone open.
    unawaited(_media.releaseMicrophone().catchError(_logReleaseFailure));
    final hush = !_state.held && _state.phase == RealtimeCallPhase.live;
    _update(
      _state.copyWith(
        held: true,
        userSpeaking: false,
        assistantSpeaking: false,
        inputLevel: 0,
        outputLevel: 0,
      ),
    );
    if (hush) _hush();
  }

  /// Has the session of a held call stop listening and speaking.
  void _hush() {
    if (!_state.muted) _sendMuted(true);
    if (!_paused) interrupt();
  }

  void _takeAudioBack() {
    if (!_state.held) return;
    _update(_state.copyWith(held: false));
    if (!_state.muted) _sendMuted(false);
    _sayHeld();
  }

  void _logReleaseFailure(Object error, StackTrace stackTrace) =>
      DebugLogger.error(
        'release-failed',
        scope: 'realtime/gpt-live',
        error: error,
        stackTrace: stackTrace,
      );

  @override
  void setPaused(bool paused) {
    if (_paused == paused) return;
    _paused = paused;
    if (paused) {
      interrupt();
      return;
    }
    _sayHeld();
  }

  /// Says what waited, unless the call is still paused or held.
  void _sayHeld() {
    if (_paused || _state.held) return;
    final held = List.of(_waiting);
    _waiting.clear();
    for (final (type, fields) in held) {
      _send(type, fields);
    }
  }

  Future<void> _fail(
    String message, [
    ChatVoiceModeError kind = ChatVoiceModeError.callCutOff,
  ]) {
    if (_ended) return Future.value();
    _update(_state.copyWith(error: message, errorKind: kind));
    return end();
  }

  /// The call's one ending, which every [end] waits for.
  Future<void>? _ending;

  @override
  Future<void> end() => _ending ??= _end();

  Future<void> _end() async {
    _ended = true;
    _speechTimer?.cancel();
    _quietTimer?.cancel();
    try {
      _host.over();
    } catch (error, stackTrace) {
      DebugLogger.error(
        'words-over-failed',
        scope: 'realtime/gpt-live',
        error: error,
        stackTrace: stackTrace,
      );
    }
    // Nothing more is heard, either way, while the session confirms its
    // close: that can take all of [closeTimeout].
    _media.setMicrophoneEnabled(false);
    unawaited(
      _media
          .releaseMicrophone()
          .catchError(_logReleaseFailure)
          .whenComplete(_audioEnded.complete),
    );
    // A request still running finishes in the chat.
    final running = _running;
    if (running != null) unawaited(running.subscription?.cancel());
    if (_started.isCompleted && !_closed.isCompleted) {
      _send('session.close', const {});
      await _closed.future.timeout(closeTimeout, onTimeout: () {});
    }
    for (final subscription in _subscriptions) {
      unawaited(subscription.cancel());
    }
    _update(
      _state.copyWith(
        phase: RealtimeCallPhase.ended,
        userSpeaking: false,
        assistantSpeaking: false,
        working: false,
        approval: false,
      ),
    );
    // Ending is started from listeners and timers that drop its future, so
    // a host port that fails to close is logged here, and the call still
    // ends.
    try {
      await _media.close();
    } catch (error, stackTrace) {
      DebugLogger.error(
        'media-close-failed',
        scope: 'realtime/gpt-live',
        error: error,
        stackTrace: stackTrace,
      );
    }
    // The session can close first. Who waits for the end gives the audio back.
    await _audioEnded.future.timeout(closeTimeout, onTimeout: () {});
    await _states.close();
  }
}

/// A request GPT-Live delegated.
final class _Delegation {
  _Delegation(this.id, this.given);

  final String id;

  /// How often the user had begun to speak as it came: it was given all that.
  final int given;

  /// The hand-over to the chat, until [turn] is set.
  Future<DelegatedTurn>? placing;
  DelegatedTurn? turn;
  StreamSubscription<DelegatedTurnState>? subscription;
  var settled = false;
  var askedForApproval = false;

  final request = nextRealtimeRequest();

  /// A stop of it is not answered yet.
  var stopping = false;
}
