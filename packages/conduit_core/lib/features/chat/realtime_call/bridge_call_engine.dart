import 'dart:async';
import 'dart:convert';
import 'dart:math' show max;
import 'dart:typed_data';

import 'package:uuid/uuid.dart';

import 'package:conduit_core/features/chat/voice_mode/filler_sounds.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:conduit_core/voice/voice_events.dart';
import 'package:conduit_core/voice/voice_session.dart';

import 'bridge_call_host.dart';
import 'bridge_commands.dart';
import 'realtime_bridge_transport.dart';
import 'realtime_call_ports.dart';
import 'realtime_call_prompt.dart';
import 'realtime_call_protocol.dart';
import 'realtime_call_state.dart';

const _maxAnswerCharacters = 100000;
const _maxSnapshotMessages = 100;
const _maxSnapshotMessageCharacters = 32000;
const _maxSnapshotCharacters = 64000;

/// A call whose voice runs behind a bridge: Open WebUI's server, or the
/// on-device one Direct calls use. Both speak the same commands, so this one
/// engine runs both.
///
/// Follows Open WebUI's web client (`src/lib/utils/realtime.ts`): one command
/// at a time, sent only while nobody is speaking and no reply is pending; the
/// chat snapshot refreshed before each; barge-in cancels the reply and tells
/// the voice how much of it was heard; a request the voice delegates runs as
/// an ordinary chat turn, and its result is handed back to be spoken.
///
/// Unlike the web client, the user's words are saved with what answered
/// them, not as soon as they are transcribed: a reply the voice gives itself
/// is saved with them as one turn, and a delegation saves them through the
/// chat's own send. Words nothing answered stay in the call's captions.
final class BridgeCallEngine implements RealtimeCallEngine {
  BridgeCallEngine({
    required RealtimeBridgeTransport transport,
    required RealtimePcmAudioPort audio,
    required BridgeCallHost host,
    String? callId,
    this.pingInterval = const Duration(seconds: 10),
    this.pongTimeout = const Duration(seconds: 45),
    this.heldAnswerWait = const Duration(seconds: 8),
    this.transcriptWait = const Duration(seconds: 10),
  }) : _transport = transport,
       _audio = audio,
       _host = host,
       callId = callId ?? const Uuid().v4();

  final RealtimeBridgeTransport _transport;
  final RealtimePcmAudioPort _audio;
  final BridgeCallHost _host;

  /// Identifies this call in the `meta.voice` of what it saves.
  final String callId;
  final Duration pingInterval;
  final Duration pongTimeout;

  /// How long an ending call waits for a delegated answer still running
  /// before it saves what was said after it; within the end's own wait for
  /// its writes.
  final Duration heldAnswerWait;

  /// How long the voice stays held after the user stops speaking while the
  /// words are transcribed. A transcript that never comes would otherwise
  /// keep it silent, and nothing more could be asked of it.
  final Duration transcriptWait;

  final _states = StreamController<RealtimeCallState>.broadcast();
  var _state = const RealtimeCallState();

  var _connected = false;
  var _ended = false;
  var _paused = false;
  final _subscriptions = <StreamSubscription<Object?>>[];
  Timer? _pingTimer;
  Timer? _transcriptTimer;
  var _pingsSincePong = 0;

  var _receivingSpeech = '';

  /// The words of the voice's latest reply, unless it was cut off.
  var _words = '';
  var _activeResponse = '';
  var _responseRequested = false;
  var _cancelRequested = false;
  var _speaking = false;
  var _sentSamples = 0;
  var _chatContext = '';
  var _clearId = 0;
  final _clears = <int, Set<String>>{};
  final _commands = <Map<String, Object?>>[];
  final _speakingResponses = <String>{};
  final _interrupted = <String>{};
  final _animationCalls = <String>{};
  final _responses = <String, _Response>{};
  final _inputs = <String, _Input>{};

  /// When each segment of speech began, as a count, until it is transcribed:
  /// transcripts can arrive out of that order.
  final _spokenAt = <String, int>{};

  /// The segments that began while the chat still owed an answer, until they
  /// are transcribed: by then the voice may have said it.
  final _spokenWhileChatOwes = <String>{};
  var _spoken = 0;

  /// When the latest words the voice answered by itself began, likewise.
  var _answeredAt = 0;

  /// When the latest speech began whose words stay unknown, likewise.
  var _unheardAt = -1;

  /// When the latest words began that were heard, and the latest the voice's
  /// reply to is over, likewise.
  var _heardAt = -1;
  var _repliedAt = -1;

  final _calls = <String, _Turn>{};
  _Turn? _pending;

  Future<void> _delegation = Future.value();
  Future<void> _writes = Future.value();
  final _heldExchanges = <RealtimeVoiceExchange>[];

  final _audioEnded = Completer<void>();

  @override
  Future<void> get audioEnded => _audioEnded.future;

  @override
  RealtimeCallState get state => _state;

  @override
  Stream<RealtimeCallState> get states => _states.stream;

  String get _voiceModel => _state.voiceModel ?? '';

  void _update(RealtimeCallState next) {
    // Sound that may be the user's hides them until it is known to be noise.
    final shown =
        _receivingSpeech.isEmpty &&
        (next.assistantSpeaking || _activeResponse.isNotEmpty || next.ownReply);
    // So it does with what it says of the user's last words.
    final newest = _calls.values.where((turn) => !turn.finished).lastOrNull;
    final running = _receivingSpeech.isEmpty ? newest : null;
    _state = next.copyWith(
      assistantCaption: shown ? _words : '',
      missed: requestMissesWords(
        latest: max(_heardAt, _unheardAt),
        given: running?.spokenAt,
        finished: _repliedAt,
      ),
      request: () => newest?.request,
      stopping: newest?.stopping ?? false,
    );
    if (!_states.isClosed) _states.add(_state);
  }

  @override
  Future<void> connect(Future<void> audio) async {
    if (_connected || _ended) return audio;
    try {
      await audio;
      if (_ended) {
        // Hung up while the audio started: the end could not stop what was
        // not running yet, and no connection opens.
        await _audio.stop();
        return;
      }
      final ready = await _transport.open();
      if (_ended) return;
      _connected = true;
      _subscriptions
        ..add(_transport.events.listen(_onEvent))
        ..add(_audio.captureFrames.listen(_onCapture))
        ..add(_audio.reports.listen(_onReport))
        ..add(
          // Without its audio, the call has none that could fail.
          _audio.failures.listen((message) {
            if (!_state.held) _fail(message, ChatVoiceModeError.message);
          }),
        );
      unawaited(
        _transport.closed.then((message) {
          if (_ended) return;
          _fail(message ?? 'Voice connection closed.', _transport.endKind);
        }),
      );
      _pingTimer = Timer.periodic(pingInterval, (_) => _ping());
      _update(
        _state.copyWith(
          phase: RealtimeCallPhase.live,
          voiceModel: ready.model,
          voice: ready.voice,
        ),
      );
      _syncContext();
      _audio.setCaptureEnabled(_captures);
    } on RealtimeBridgeException catch (error) {
      await _fail(error.message, error.kind);
      rethrow;
    } on Object {
      const message = 'Could not start the microphone.';
      await _fail(message, ChatVoiceModeError.inputUnavailable);
      throw const VoiceInputUnavailableException(message);
    }
  }

  bool get _captures => _connected && !_state.muted && !_state.held;

  void _send(Map<String, Object?> command) {
    if (_connected) _transport.send(command);
  }

  void _ping() {
    if (!_connected) return;
    if (++_pingsSincePong * pingInterval.inMilliseconds >
        pongTimeout.inMilliseconds) {
      _fail('Voice connection stopped responding.');
      return;
    }
    _send(BridgeCommands.ping);
  }

  void _onCapture(Uint8List frame) {
    if (!_captures) return;
    _send(BridgeCommands.appendAudio(base64.encode(frame)));
  }

  void _onReport(RealtimePlaybackReport report) {
    // Reports queued before an interruption cleared the audio are stale.
    if (report.clearId < _clearId) return;
    _speaking =
        report.queuedSamples > 0 || _sentSamples > report.receivedSamples;
    if (!_speaking && _activeResponse.isEmpty && !_responseRequested) {
      _speakingResponses.clear();
    }
    _update(
      _state.copyWith(
        assistantSpeaking: _speaking,
        inputLevel: _state.muted ? 0 : report.inputLevel,
        outputLevel: report.outputLevel,
      ),
    );
    _flush();
  }

  void _onCleared(int id, List<RealtimeRenderedItem> rendered) {
    final responses = _clears.remove(id) ?? const <String>{};
    final latencyMs = _audio.outputLatency.inMilliseconds;
    for (final item in rendered) {
      if (!responses.contains(item.responseId)) continue;
      final heardMs = item.samples ~/ 24 - latencyMs;
      _send(
        BridgeCommands.truncate(
          itemId: item.itemId,
          contentIndex: item.contentIndex,
          audioEndMs: heardMs < 0 ? 0 : heardMs,
        ),
      );
    }
    // An item may have been queued but never played.
    for (final responseId in responses) {
      for (final (itemId, contentIndex)
          in _responses[responseId]?.audio ?? const <(String, int)>{}) {
        final played = rendered.any(
          (item) => item.itemId == itemId && item.contentIndex == contentIndex,
        );
        if (!played) {
          _send(
            BridgeCommands.truncate(
              itemId: itemId,
              contentIndex: contentIndex,
              audioEndMs: 0,
            ),
          );
        }
      }
    }
    _flush();
  }

  void _enqueue(Map<String, Object?> command) {
    if (command['type'] == 'bridge.status' &&
        _commands.any(
          (queued) =>
              queued['type'] == 'bridge.status' &&
              queued['status'] == command['status'],
        )) {
      return;
    }
    if (command['type'] == 'bridge.respond' && command.containsKey('item_id')) {
      // The newest reply hears every transcript, so older unsent ones are
      // redundant, as in the web client: a sentence a short pause split in
      // two is answered once. The words they held are saved with this one,
      // in the order they were said.
      final input = _inputs[command['item_id']];
      if (input != null) {
        for (final queued in _commands) {
          if (_inputs[queued['item_id']] case final earlier?) {
            input.takeOver(earlier);
            _host
              ..letGo(earlier.itemId)
              ..heard(input.itemId, input.text);
          }
        }
      }
      // Answering the user comes before speaking statuses and results.
      _commands
        ..removeWhere((queued) => queued.containsKey('item_id'))
        ..insert(0, command);
    } else {
      _commands.add(command);
    }
    _flush();
  }

  /// Sends the next command once nobody is speaking and no reply is pending,
  /// so the voice is never asked for two replies at once.
  void _flush() {
    if (!_connected ||
        _paused ||
        _state.held ||
        _receivingSpeech.isNotEmpty ||
        _activeResponse.isNotEmpty ||
        _responseRequested ||
        _speaking ||
        _clears.isNotEmpty ||
        _commands.isEmpty) {
      return;
    }
    final command = _commands.removeAt(0);
    _syncContext();
    _responseRequested = true;
    _send(command);
  }

  /// Replaces the voice's chat snapshot when the chat changed, newest
  /// messages kept within the bridge's bounds.
  void _syncContext() {
    if (!_connected) return;
    var budget = _maxSnapshotCharacters;
    final messages = <Map<String, String>>[];
    final chat = _host.chatSnapshot();
    final start = chat.length > _maxSnapshotMessages
        ? chat.length - _maxSnapshotMessages
        : 0;
    for (var index = chat.length - 1; index >= start && budget > 0; index--) {
      final message = chat[index];
      final role = message['role'];
      final content = message['content'] ?? '';
      if (role != 'user' && role != 'assistant') continue;
      final limit = budget < _maxSnapshotMessageCharacters
          ? budget
          : _maxSnapshotMessageCharacters;
      final kept = content.length > limit
          ? content.substring(0, limit)
          : content;
      if (kept.isEmpty) continue;
      budget -= kept.length;
      messages.insert(0, {'role': role!, 'content': kept});
    }
    final snapshot = jsonEncode(messages);
    if (snapshot == _chatContext) return;
    _chatContext = snapshot;
    _send(BridgeCommands.context(messages));
  }

  void _onEvent(Map<String, Object?> event) {
    try {
      _handle(event);
    } on Object {
      _fail('Invalid voice event. The call has ended.');
    }
  }

  void _handle(Map<String, Object?> event) {
    switch (event['type']) {
      case 'bridge.pong':
        _pingsSincePong = 0;
        return;
      case 'input_audio_buffer.speech_started':
        if (_state.muted || _state.held) return;
        _receivingSpeech = _string(event['item_id']);
        _spokenAt.putIfAbsent(_receivingSpeech, () => _spoken++);
        if (_chatOwes) _spokenWhileChatOwes.add(_receivingSpeech);
        _update(_state.copyWith(userSpeaking: true));
        // Detected speech may be only noise: hold the voice, and stop it
        // once the words are transcribed.
        _audio.setPlaybackPaused(true);
      case 'input_audio_buffer.speech_stopped':
        if (_receivingSpeech == event['item_id']) {
          _update(_state.copyWith(userSpeaking: false));
          _awaitTranscript(_receivingSpeech);
        }
      case 'conversation.item.input_audio_transcription.completed' ||
          'conversation.item.input_audio_transcription.failed':
        _onTranscript(event);
      case 'response.created':
        final response = _map(event['response']);
        final id = _string(response['id']);
        _responseRequested = false;
        _activeResponse = id;
        _words = '';
        if (_cancelRequested) {
          _cancelRequested = false;
          _interrupted.add(id);
          _send(BridgeCommands.cancelResponse(id));
        }
        final metadata = response['metadata'];
        _responses[id] = _Response(
          id,
          metadata is Map ? Map<String, Object?>.from(metadata) : const {},
          statusCallId: _pending?.callId,
        );
        _update(_state.copyWith(ownReply: false));
      case 'response.output_audio.delta':
        final responseId = _string(event['response_id']);
        if (_interrupted.contains(responseId)) return;
        final pcm = base64.decode(_string(event['delta']));
        if (pcm.length.isOdd) {
          throw const RealtimeProtocolException('Invalid PCM');
        }
        final itemId = _string(event['item_id']);
        final contentIndex = _int(event['content_index']);
        _responses[responseId]?.audio.add((itemId, contentIndex));
        _resultTold(responseId);
        _sentSamples += pcm.length ~/ 2;
        _speakingResponses.add(responseId);
        _speaking = true;
        _audio.enqueue(
          responseId: responseId,
          itemId: itemId,
          contentIndex: contentIndex,
          pcm: pcm,
        );
        if (!_state.assistantSpeaking) {
          _update(_state.copyWith(assistantSpeaking: true));
        }
      case 'response.output_audio_transcript.delta':
        final response = _responses[event['response_id']];
        if (response == null) return;
        final part = _speechPart(event);
        final text = (response.parts[part] ?? '') + _string(event['delta']);
        response.parts[part] = text;
        _show(response);
      case 'response.output_audio_transcript.done':
        final response = _responses[event['response_id']];
        final transcript = event['transcript'];
        if (response == null || transcript is! String) return;
        response.parts[_speechPart(event)] = transcript;
        _show(response);
      case 'response.output_item.done':
        final item = _map(event['item']);
        if (item['type'] == 'function_call' && item['status'] == 'completed') {
          _onFunctionCall(_string(event['response_id']), item, event);
        }
      case 'response.done':
        final response = _map(event['response']);
        _onResponseDone(_string(response['id']), response['status']);
    }
  }

  /// Which part of a reply a transcript is of: an item may have several.
  static (String, int) _speechPart(Map<String, Object?> event) => (
    _string(event['item_id']),
    event['content_index'] is int ? event['content_index']! as int : 0,
  );

  /// Shows the latest part of [response] that has words.
  void _show(_Response response) {
    if (_interrupted.contains(response.id)) return;
    _words = response.parts.values
        .map((words) => words.trim())
        .lastWhere((words) => words.isNotEmpty, orElse: () => '');
    _update(_state);
  }

  /// Whether a request runs, or its result is not yet being said.
  bool get _chatOwes => _calls.values.any((turn) => !turn.told);

  void _onTranscript(Map<String, Object?> event) {
    final itemId = _string(event['item_id']);
    // A segment's transcript can arrive while newer speech is under way.
    if (_receivingSpeech == itemId) {
      _receivingSpeech = '';
      _update(_state.copyWith(userSpeaking: false));
    }
    if (_inputs.containsKey(itemId)) return;
    final began = _spokenAt.remove(itemId);
    final spokenAt = began ?? _spoken++;
    // As they began, or by now.
    final whileChatOwes = _spokenWhileChatOwes.remove(itemId) || _chatOwes;
    final failed =
        event['type'] == 'conversation.item.input_audio_transcription.failed';
    final transcript = event['transcript'];
    final text =
        !failed && transcript is String && !isOnlyFillerSounds(transcript)
        ? transcript.trim()
        : '';
    if (text.isNotEmpty) _stopSpeaking();
    if (_receivingSpeech.isEmpty) _audio.setPlaybackPaused(false);
    if (text.isEmpty) {
      // Silence or a cough is not a request, and must not get a reply.
      if (failed) {
        // Speech nobody noted the start of was muted: the call ignored it.
        if (began != null) _unheard(began);
        _host.notice(ChatVoiceModeNotice.transcriptionFailed);
      }
      _flush();
      return;
    }
    _inputs[itemId] = _Input(
      itemId,
      text,
      spokenAt,
      whileChatOwes: whileChatOwes,
    );
    _host.heard(itemId, text);
    _heardAt = max(_heardAt, spokenAt);
    _update(_state.copyWith(userCaption: text, ownReply: false));
    _enqueue(BridgeCommands.respondToInput(itemId));
  }

  /// Lets the held voice go on when [itemId]'s transcript does not arrive
  /// within [transcriptWait].
  void _awaitTranscript(String itemId) {
    _transcriptTimer?.cancel();
    _transcriptTimer = Timer(transcriptWait, () {
      if (!_connected || _receivingSpeech != itemId) return;
      _dropSpeech();
      _audio.setPlaybackPaused(false);
      _flush();
    });
  }

  /// Forgets the speech under way, whose words stay unknown. Somebody spoke
  /// all the same.
  void _dropSpeech() {
    if (_receivingSpeech.isEmpty) return;
    final spokenAt = _spokenAt[_receivingSpeech] ?? _spoken;
    _receivingSpeech = '';
    _unheard(spokenAt);
  }

  /// An answer to what was said before no longer counts as the latest one,
  /// whether it was given already or is still being said.
  void _unheard(int spokenAt) {
    if (spokenAt > _unheardAt) _unheardAt = spokenAt;
    _update(_state.copyWith(ownReply: spokenAt < _answeredAt ? null : false));
  }

  void _onFunctionCall(
    String responseId,
    Map<Object?, Object?> item,
    Map<String, Object?> event,
  ) {
    final callId = _string(item['call_id']);
    final response = _responses[responseId];
    if (item['name'] == 'play_animation') {
      // Conduit draws no avatar; a gesture never interrupts the call.
      if (!_animationCalls.add(callId)) return;
      final cancelled = response == null || _interrupted.contains(responseId);
      if (response != null && !cancelled) response.animationFailed = true;
      _send(
        BridgeCommands.animationResult(
          callId: callId,
          status: cancelled
              ? BridgeAnimationStatus.cancelled
              : BridgeAnimationStatus.unavailable,
        ),
      );
      return;
    }
    if (response == null ||
        item['name'] != kDelegateFunctionName ||
        _calls.containsKey(callId)) {
      return;
    }
    final input = _inputs[response.inputId];
    if (input == null) {
      throw const RealtimeProtocolException('Function has no input');
    }
    response.delegated = true;
    if (_calls.values.any((turn) => turn.inputId == input.itemId)) {
      _send(
        BridgeCommands.result(
          callId: callId,
          status: BridgeTurnStatus.cancelled,
          answer: 'This request is already being handled.',
        ),
      );
      return;
    }
    // A newer delegation replaces any older result still waiting to be said.
    for (final older in _calls.values) {
      older.told = true;
    }
    final turn = _Turn(callId, input.itemId, input.spokenAt);
    _calls[callId] = turn;
    _update(_state);
    _commands.removeWhere((command) => command.containsKey('call_id'));
    _delegation = _delegation
        .then((_) => _runTurn(turn, input))
        .catchError(
          (Object _) => _fail(
            'Could not hand the request to the chat. Check the chat for it.',
            ChatVoiceModeError.message,
          ),
        );
  }

  Future<void> _runTurn(_Turn turn, _Input input) async {
    if (_ended) return;
    final previous = _pending;
    if (previous != null && !previous.finished && previous.handle != null) {
      previous.finished = true;
      await previous.handle!.cancel(owed: true);
      _result(
        previous,
        BridgeTurnStatus.cancelled,
        'Superseded by a newer request.',
        speak: false,
      );
    }
    // Stopped while it waited for that.
    if (turn.finished) return _host.letGo(input.itemId);
    // The chat model's history must hold what was said before this request.
    input.persisted = true;
    await _writes;
    if (turn.finished) return _host.letGo(input.itemId);
    if (_ended) return;
    _pending = turn;
    _update(_state.copyWith(working: true, approval: false, ownReply: false));
    final handle = await _host.delegate(
      input.text,
      userVoice: _userVoice(input),
    );
    turn.handle = handle;
    // Stopped while it was handed over.
    if (turn.finished || turn.stopping) {
      _stopTold(turn, await handle.cancel(owed: true));
      return;
    }
    // The call ended meanwhile; the answer goes on in the chat.
    if (_ended) {
      handle.close();
      return;
    }
    if (handle.state == DelegatedTurnState.deferred ||
        handle.assistantMessageId == null) {
      _result(
        turn,
        BridgeTurnStatus.deferred,
        'Finish what the chat is asking for, then try again.',
      );
      return;
    }
    turn.subscription = handle.changes.listen((_) => _onTurnChanged(turn));
    _onTurnChanged(turn);
  }

  void _onTurnChanged(_Turn turn) {
    final handle = turn.handle;
    if (handle == null || turn.finished || !_connected) return;
    _syncContext();
    final state = handle.state;
    final approval = state == DelegatedTurnState.approval;
    if (approval && !turn.approval) {
      _enqueue(BridgeCommands.status(BridgeCallStatus.approval));
    } else if (!approval && turn.approval) {
      _commands.removeWhere(_isApproval);
    }
    turn.approval = approval;
    if (_pending == turn) _update(_state.copyWith(approval: approval));
    switch (state) {
      case DelegatedTurnState.completed:
        _result(turn, BridgeTurnStatus.completed, handle.answer);
      case DelegatedTurnState.failed:
        _result(
          turn,
          BridgeTurnStatus.failed,
          'The request did not complete successfully.',
        );
      // Told by whoever stopped it.
      case DelegatedTurnState.cancelled:
        break;
      case DelegatedTurnState.deferred:
        _result(
          turn,
          BridgeTurnStatus.deferred,
          'Finish what the chat is asking for, then try again.',
        );
      case DelegatedTurnState.working || DelegatedTurnState.approval:
        break;
    }
  }

  void _result(
    _Turn turn,
    BridgeTurnStatus status,
    String answer, {
    bool speak = true,
  }) {
    turn.finished = true;
    if (!turn.over.isCompleted) turn.over.complete();
    unawaited(turn.subscription?.cancel());
    _send(
      BridgeCommands.result(
        callId: turn.callId,
        status: status,
        answer: answer.length <= _maxAnswerCharacters
            ? answer
            : 'The full answer is in the chat; it is too long to read out.',
      ),
    );
    _commands.removeWhere((command) => command['type'] == 'bridge.status');
    if (speak) _enqueue(BridgeCommands.respondToResult(turn.callId));
    if (_pending == turn) {
      _update(_state.copyWith(working: false, approval: false));
      // Exchanges held back while the answer ran come after it.
      for (final exchange in _heldExchanges) {
        _write(() => _host.recordExchange(exchange));
      }
      _heldExchanges.clear();
    } else {
      _update(_state);
    }
    _mergeTurnSpeech(turn);
  }

  @override
  Future<void> stopWork(int request) async {
    final asked = _calls.values
        .where((turn) => !turn.finished && turn.request <= request)
        .toList();
    if (_ended || asked.lastOrNull?.request != request) return;
    final told = <Future<void>>[];
    for (final turn in asked) {
      if (turn.stopping) continue;
      turn.stopping = true;
      final handle = turn.handle;
      if (handle == null) {
        // Behind the one it replaces: never sent.
        if (!identical(turn, _pending)) {
          _stopTold(turn, DelegatedStop.stopped);
          continue;
        }
        // Being handed over: stopped as soon as it is there.
      } else {
        // The next request waits for this stop, as for that of a replaced one.
        _delegation = _delegation
            .then((_) async {
              if (!turn.finished) _stopTold(turn, await handle.cancel());
            })
            .catchError((Object _) {});
      }
      final wait = Timer(
        stopAnswerWait,
        () => _stopTold(turn, DelegatedStop.unconfirmed),
      );
      told.add(turn.over.future.whenComplete(wait.cancel));
    }
    _update(_state);
    await Future.wait(told);
  }

  /// Tells the voice what came of stopping [turn], once.
  void _stopTold(_Turn turn, DelegatedStop stop) {
    turn.stopping = false;
    if (turn.finished) return;
    if (_ended) {
      if (!turn.over.isCompleted) turn.over.complete();
      return;
    }
    switch (stop) {
      case DelegatedStop.stopped:
        _result(turn, BridgeTurnStatus.cancelled, _stopped);
      case DelegatedStop.unconfirmed:
        _result(turn, BridgeTurnStatus.cancelled, _unconfirmed);
      case DelegatedStop.notAsked:
        // Still owed when it was being handed over, else it goes on.
        if (turn.subscription == null) {
          _result(turn, BridgeTurnStatus.cancelled, _unconfirmed);
        } else if (!turn.over.isCompleted) {
          turn.over.complete();
          turn.over = Completer<void>();
          _enqueue(BridgeCommands.status(BridgeCallStatus.working));
          _update(_state);
        }
    }
  }

  static const _stopped =
      'The request was stopped. Anything it already did stays done.';
  static const _unconfirmed =
      'The request was asked to stop, but the chat has not confirmed it. It '
      'may still be running. Anything it already did stays done.';

  /// The voice says a turn's result in this reply.
  void _resultTold(String responseId) {
    final response = _responses[responseId];
    if (response?.status == null) _calls[response?.callId]?.told = true;
  }

  void _onResponseDone(String id, Object? status) {
    if (_activeResponse == id) _activeResponse = '';
    _responseRequested = false;
    // Open WebUI 0.12.0 has the voice cancel its own reply once speech
    // starts, so the held rest of it is never resumed.
    if (status == 'cancelled' &&
        _receivingSpeech.isNotEmpty &&
        !_interrupted.contains(id)) {
      _stopSpeaking();
    }
    _audio.endResponse(id);
    final response = _responses[id];
    if (response != null) {
      response.done = true;
      // Cut off before it was heard, it is not said again.
      _resultTold(id);
      _saveSpeech(response);
      final input = _inputs[response.inputId];
      if (status == 'completed' &&
          input != null &&
          !input.whileChatOwes &&
          !response.delegated &&
          response.speech.isNotEmpty &&
          input.spokenAt >= _unheardAt &&
          !_interrupted.contains(id)) {
        _answeredAt = input.spokenAt;
        _update(_state.copyWith(ownReply: true));
      }
      // A gesture that could not play leaves the reply to be given in words.
      if (response.animationFailed &&
          !response.delegated &&
          status == 'completed' &&
          !_interrupted.contains(id)) {
        _enqueue(BridgeCommands.animationRespond(id));
      } else {
        _repliedTo(response);
      }
    }
    _update(_state);
    if (status == 'failed' || status == 'incomplete') {
      _host.notice(ChatVoiceModeNotice.replyIncomplete);
    }
    _flush();
  }

  /// The voice is done with the words [response] answered.
  void _repliedTo(_Response? response) {
    final input = _inputs[response?.inputId];
    if (input == null) return;
    _repliedAt = max(_repliedAt, input.spokenAt);
    if (!input.persisted &&
        !_calls.values.any((turn) => turn.inputId == input.itemId)) {
      _host.letGo(input.itemId);
    }
  }

  /// Files what a reply said: into its delegated turn's answer, or into the
  /// chat as an exchange with the words it answered.
  void _saveSpeech(_Response response) {
    final speech = [
      for (final MapEntry(key: itemId, value: transcript)
          in response.speech.entries)
        <String, Object?>{
          'item_id': itemId,
          'transcript': transcript,
          'response_id': response.id,
          'model': _voiceModel,
          'interrupted': _interrupted.contains(response.id),
        },
    ];
    final turn = response.status != null
        ? _calls[response.statusCallId]
        : response.callId != null
        ? _calls[response.callId]
        : _calls.values
              .where((turn) => turn.inputId == response.inputId)
              .firstOrNull;
    if (turn != null) {
      for (final entry in speech) {
        turn.speech[entry['item_id']! as String] = entry;
      }
      if (turn.finished) _mergeTurnSpeech(turn);
      return;
    }
    if (response.delegated || !response.done && !_ended) return;
    final input = _inputs[response.inputId];
    if (input == null || input.persisted || speech.isEmpty) return;
    input.persisted = true;
    _record(
      RealtimeVoiceExchange(
        userText: input.text,
        userVoice: _userVoice(input),
        voiceModel: _voiceModel,
        replyText: speech.map((entry) => entry['transcript']).join('\n'),
        replyVoice: {
          'call_id': callId,
          'input_item_id': input.itemId,
          'model': _voiceModel,
          'speech': speech,
        },
      ),
    );
  }

  void _record(RealtimeVoiceExchange exchange) {
    // A delegated answer still running must stay the chat's last message,
    // also while the call ends.
    final pending = _pending;
    if (pending != null && !pending.finished) {
      _heldExchanges.add(exchange);
    } else {
      _write(() => _host.recordExchange(exchange));
    }
  }

  void _mergeTurnSpeech(_Turn turn) {
    final assistantId = turn.handle?.assistantMessageId;
    if (assistantId == null || turn.speech.isEmpty) return;
    final voice = <String, Object?>{
      'call_id': callId,
      'input_item_id': turn.inputId,
      'function_call_id': turn.callId,
      'model': _voiceModel,
      'speech': turn.speech.values.toList(growable: false),
    };
    _write(() => _host.mergeSpeech(assistantId, voice));
  }

  /// Saves the exchanges held back while a delegated answer ran, after that
  /// answer: it must stay the chat's last message while it runs, so the
  /// chat can still stop it. An answer still running when the call ends gets
  /// [heldAnswerWait] to finish; after that the exchanges stay in the
  /// captions only.
  void _saveHeldExchanges() {
    if (_heldExchanges.isEmpty) return;
    final held = List.of(_heldExchanges);
    _heldExchanges.clear();
    final pending = _pending;
    final handle = pending?.handle;
    final running = pending != null && !pending.finished && handle != null;
    _writes = _writes
        .then<void>((_) async {
          if (running && !await _settles(handle)) return;
          for (final exchange in held) {
            await _host.recordExchange(exchange);
          }
        })
        .catchError(_notSaved);
  }

  Future<bool> _settles(DelegatedTurn handle) async {
    bool settled(DelegatedTurnState state) =>
        state != DelegatedTurnState.working &&
        state != DelegatedTurnState.approval;
    if (settled(handle.state)) return true;
    try {
      await handle.changes.firstWhere(settled).timeout(heldAnswerWait);
      return true;
    } on Object {
      // Still running, or no longer followed.
      return false;
    }
  }

  void _write(Future<void> Function() write) {
    _writes = _writes.then((_) => write()).catchError(_notSaved);
  }

  /// A chat that is gone may refuse the notice, too: the writes go on.
  Future<void> _notSaved(Object _) => _quietly(
    'not-saved-notice',
    () async => _host.notice(ChatVoiceModeNotice.transcriptNotSaved),
  );

  Map<String, Object?> _userVoice(_Input input) => {
    'call_id': callId,
    'input_item_id': input.itemId,
    'model': _voiceModel,
  };

  /// Stops the voice: cancels its reply, drops what is queued, and has the
  /// played length reported for truncation, by [released] when the audio was
  /// given up.
  void _stopSpeaking({Future<List<RealtimeRenderedItem>>? released}) {
    if (_responseRequested) _cancelRequested = true;
    final responses = _speakingResponses
        .where((id) => !_interrupted.contains(id))
        .toSet();
    if (_activeResponse.isNotEmpty && !_interrupted.contains(_activeResponse)) {
      responses.add(_activeResponse);
      _send(BridgeCommands.cancelResponse(_activeResponse));
    }
    _interrupted.addAll(responses);
    if (responses.isNotEmpty) _words = '';
    _speakingResponses.clear();
    _speaking = false;
    _clear(responses, released);
    _commands.removeWhere((command) {
      // The words a gesture left to be answered are not answered any more.
      if (command['type'] == 'bridge.animation.respond') {
        _repliedTo(_responses[command['response_id']]);
        return true;
      }
      // One that waited as a hold began was not said yet.
      return command['type'] == 'bridge.status' &&
          !(_state.held && _isApproval(command));
    });
    _update(
      _state.copyWith(
        assistantSpeaking: false,
        outputLevel: 0,
        // A reply cut off is no answer.
        ownReply: responses.isEmpty && _state.ownReply,
      ),
    );
  }

  static bool _isApproval(Map<String, Object?> command) =>
      command['status'] == BridgeCallStatus.approval.name;

  /// Clears playback, and has what was played of [responses] reported.
  void _clear(
    Set<String> responses, [
    Future<List<RealtimeRenderedItem>>? released,
  ]) {
    final id = ++_clearId;
    _clears[id] = responses;
    unawaited(
      (released ?? _audio.clear(id)).then(
        (rendered) => _onCleared(id, rendered),
        onError: (Object _) => _onCleared(id, const []),
      ),
    );
  }

  @override
  void interrupt() {
    if (_connected) _stopSpeaking();
  }

  @override
  Future<void> openAudio() async {
    if (!_ended) await _audio.start();
  }

  @override
  void setHeld(bool held) {
    if (_ended) return;
    if (!held) return _takeAudioBack();
    // First of all: nothing the server or its socket does keeps the
    // microphone open.
    final released = _audio.release();
    final hadAudio = !_state.held;
    _update(
      _state.copyWith(
        held: true,
        userSpeaking: false,
        inputLevel: 0,
        outputLevel: 0,
      ),
    );
    if (_connected && hadAudio) {
      _stopSpeaking(released: released);
      _dropInput();
    } else {
      released.ignore();
    }
  }

  void _takeAudioBack() {
    if (!_state.held) return;
    // The audio counts samples and clears anew: it learns the latest clear,
    // which its reports must follow.
    _sentSamples = 0;
    _update(_state.copyWith(held: false));
    _audio.setCaptureEnabled(_captures);
    _clear(const {});
  }

  @override
  void setPaused(bool paused) {
    if (_paused == paused) return;
    _paused = paused;
    if (paused) {
      interrupt();
    } else {
      _flush();
    }
  }

  @override
  void setMuted(bool muted) {
    if (_state.muted == muted) return;
    _update(
      _state.copyWith(
        muted: muted,
        inputLevel: muted ? 0 : null,
        userSpeaking: muted ? false : null,
      ),
    );
    _audio.setCaptureEnabled(_captures);
    if (muted) _dropInput();
  }

  /// Drops the speech under way.
  void _dropInput() {
    _send(BridgeCommands.clearInput);
    // The cleared speech brings no transcript, so a reply waiting for it
    // would wait until the user spoke again, and a held voice would stay
    // silent.
    _dropSpeech();
    _audio.setPlaybackPaused(false);
    _flush();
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
    // Whatever becomes of it, the audio and the connection close below.
    try {
      if (_connected) {
        _stopSpeaking();
        // A reply cut off by the end of the call is saved as far as it got.
        for (final response in _responses.values) {
          if (!response.done) _saveSpeech(response);
        }
      }
      _connected = false;
      _saveHeldExchanges();
    } catch (error, stackTrace) {
      _logFailed('last-words', error, stackTrace);
    }
    _connected = false;
    _pingTimer?.cancel();
    _transcriptTimer?.cancel();
    for (final subscription in _subscriptions) {
      unawaited(subscription.cancel());
    }
    for (final turn in _calls.values) {
      unawaited(turn.subscription?.cancel());
    }
    _update(
      _state.copyWith(
        phase: RealtimeCallPhase.ended,
        userSpeaking: false,
        assistantSpeaking: false,
        working: false,
        approval: false,
        inputLevel: 0,
        outputLevel: 0,
      ),
    );
    // Neither waits for the other, so the microphone closes whatever the
    // connection does.
    await Future.wait([
      _quietly('audio-stop', () async {
        await _audio.stop();
        _audioEnded.complete();
      }),
      _quietly('close', _transport.close),
    ]);
    // What waits to be written is the host's to know until it is, however long
    // that takes: the call's end waits no longer than this.
    unawaited(
      _writes.then((_) => _quietly('words-over', () async => _host.over())),
    );
    await _writes.timeout(const Duration(seconds: 10), onTimeout: () {});
    await _states.close();
  }

  /// Ending is started from listeners and timers that drop its future, so a
  /// transport or host port that fails is logged here, and the call still ends.
  static Future<void> _quietly(
    String what,
    Future<void> Function() step,
  ) async {
    try {
      await step();
    } catch (error, stackTrace) {
      _logFailed(what, error, stackTrace);
    }
  }

  static void _logFailed(String what, Object error, StackTrace stackTrace) =>
      DebugLogger.error(
        '$what-failed',
        scope: 'realtime/bridge',
        error: error,
        stackTrace: stackTrace,
      );

  static String _string(Object? value) {
    if (value is String) return value;
    throw const RealtimeProtocolException('Invalid voice event');
  }

  static int _int(Object? value) {
    if (value is int) return value;
    throw const RealtimeProtocolException('Invalid voice event');
  }

  static Map<Object?, Object?> _map(Object? value) {
    if (value is Map) return value;
    throw const RealtimeProtocolException('Invalid voice event');
  }
}

/// One reply the voice gave, or is giving.
final class _Response {
  _Response(this.id, this.metadata, {this.statusCallId});

  final String id;
  final Map<String, Object?> metadata;

  /// For a status line, the delegated turn it was about.
  final String? statusCallId;

  /// What each part of each spoken item said, in order.
  final parts = <(String, int), String>{};

  /// What each spoken item said, in order, without the ones that said nothing.
  Map<String, String> get speech {
    final speech = <String, String>{};
    for (final MapEntry(key: (itemId, _), value: words) in parts.entries) {
      if (words.trim().isEmpty) continue;
      speech.update(itemId, (said) => '$said $words', ifAbsent: () => words);
    }
    return speech;
  }

  final audio = <(String, int)>{};
  var delegated = false;
  var done = false;
  var animationFailed = false;

  String? get inputId => metadata['input_item_id'] as String?;
  String? get callId => metadata['call_id'] as String?;
  String? get status => metadata['status'] as String?;
}

/// The user's transcribed words.
final class _Input {
  _Input(this.itemId, String text, int spokenAt, {required this.whileChatOwes})
    : _segments = [(spokenAt: spokenAt, text: text)];

  final String itemId;

  /// Whether the chat still owed an answer as these words came. No reply to
  /// them counts as the voice's own.
  bool whileChatOwes;

  /// Each segment's words with when it began (see
  /// [BridgeCallEngine._spokenAt]), in that order: this input's own, and
  /// those of earlier inputs the reply to this one also answers. They stay
  /// apart so that segments taken on later still fall into place.
  final List<({int spokenAt, String text})> _segments;

  /// When the latest of its words began.
  int get spokenAt => _segments.last.spokenAt;

  /// What was said, in the order it was said.
  String get text => [for (final segment in _segments) segment.text].join(' ');

  /// Takes on the words of [earlier], which is not answered on its own: the
  /// reply to this input answers them too.
  void takeOver(_Input earlier) {
    whileChatOwes |= earlier.whileChatOwes;
    _segments
      ..addAll(earlier._segments)
      ..sort((a, b) => a.spokenAt.compareTo(b.spokenAt));
  }

  /// Saved into the chat, or handed to it as a turn.
  var persisted = false;
}

/// A request the voice handed to the chat's model.
final class _Turn {
  _Turn(this.callId, this.inputId, this.spokenAt);

  final String callId;
  final String inputId;

  /// When the latest of the words it was given began ([_Input.spokenAt]).
  final int spokenAt;
  DelegatedTurn? handle;
  StreamSubscription<DelegatedTurnState>? subscription;
  var finished = false;
  var approval = false;

  final request = nextRealtimeRequest();

  /// A stop of it is not answered yet.
  var stopping = false;

  /// Completes as it is over, or goes on after a stop that asked for nothing.
  var over = Completer<void>();

  /// Whether some of its result was heard, or none ever will be.
  var told = false;

  /// What the voice said about this turn, by item.
  final speech = <String, Map<String, Object?>>{};
}
