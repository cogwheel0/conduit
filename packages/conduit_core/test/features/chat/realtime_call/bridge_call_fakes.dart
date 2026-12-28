import 'dart:async';
import 'dart:typed_data';

import 'package:conduit_core/features/chat/realtime_call/bridge_call_host.dart';
import 'package:conduit_core/features/chat/realtime_call/realtime_bridge_transport.dart';
import 'package:conduit_core/features/chat/realtime_call/realtime_call_ports.dart';
import 'package:conduit_core/features/chat/realtime_call/realtime_call_protocol.dart';
import 'package:conduit_core/voice/voice_session.dart';

/// A bridge that holds the engine to Open WebUI's rules: every command goes
/// through the same checks the server makes, and any it would refuse is
/// recorded in [refused].
final class FakeBridgeTransport implements RealtimeBridgeTransport {
  final _events = StreamController<Map<String, Object?>>();
  final _closed = Completer<String?>();
  final _protocol = RealtimeCallProtocol();
  final sent = <Map<String, Object?>>[];
  final refused = <String>[];
  var opened = 0;

  void receive(Map<String, Object?> event) {
    // The protocol here is that of a bridge without gestures.
    if (event['item'] case {'name': 'play_animation'}) {
      _events.add(event);
      return;
    }
    _protocol.observe(event);
    _events.add(event);
  }

  void drop(String message) {
    if (!_closed.isCompleted) _closed.complete(message);
  }

  List<String?> get types => [for (final c in sent) c['type'] as String?];

  @override
  Future<RealtimeBridgeReady> open() async {
    opened++;
    return (model: 'gpt-realtime', voice: 'marin');
  }

  @override
  Stream<Map<String, Object?>> get events => _events.stream;

  @override
  void send(Map<String, Object?> command) {
    sent.add(command);
    if (command['type'] == 'bridge.ping') return;
    if (command['type'] == 'bridge.animation.result') return;
    try {
      _protocol.command(command);
    } on RealtimeProtocolException catch (error) {
      refused.add('${command['type']}: $error');
    }
  }

  @override
  ChatVoiceModeError endKind = ChatVoiceModeError.callCutOff;
  @override
  Future<String?> get closed => _closed.future;

  @override
  Future<void> close() async {
    if (!_closed.isCompleted) _closed.complete(null);
  }
}

final class FakeCallAudio implements RealtimePcmAudioPort {
  final frames = StreamController<Uint8List>();
  final _reports = StreamController<RealtimePlaybackReport>();
  final enqueued = <String>[];
  final ended = <String>[];
  final clears = <int>[];
  final pauses = <bool>[];
  var rendered = <RealtimeRenderedItem>[];
  bool? captureEnabled;
  var received = 0;
  Completer<void>? startGate;
  Completer<void>? stopGate;
  var stops = 0;

  /// A report after everything queued has played, as the engine reports it:
  /// tagged with the latest clear it was asked for.
  void idle() => _reports.add(
    RealtimePlaybackReport(
      clearId: clears.isEmpty ? 0 : clears.last,
      playbackActive: false,
      queuedSamples: 0,
      receivedSamples: received,
    ),
  );

  /// Whether the microphone and the speaker are open.
  var open = false;
  Object? startError;

  @override
  Future<void> start() async {
    open = true;
    received = 0;
    clears.clear();
    captureEnabled = false;
    await startGate?.future;
    if (startError case final error?) {
      open = false;
      throw error;
    }
  }

  /// How many commands the server had been sent as the audio was given up.
  int Function()? commandsSent;
  int? sentBeforeRelease;

  @override
  Future<List<RealtimeRenderedItem>> release() async {
    sentBeforeRelease = commandsSent?.call();
    open = false;
    received = 0;
    clears.clear();
    captureEnabled = false;
    return rendered;
  }

  @override
  Stream<Uint8List> get captureFrames => frames.stream;

  @override
  Stream<RealtimePlaybackReport> get reports => _reports.stream;

  final _failures = StreamController<String>();

  void fail(String message) => _failures.add(message);

  @override
  Stream<String> get failures => _failures.stream;

  @override
  void setCaptureEnabled(bool enabled) => captureEnabled = enabled;

  @override
  void enqueue({
    required String responseId,
    required String itemId,
    required int contentIndex,
    required Uint8List pcm,
  }) {
    enqueued.add(itemId);
    received += pcm.length ~/ 2;
  }

  @override
  void endResponse(String responseId) => ended.add(responseId);

  @override
  void setPlaybackPaused(bool paused) => pauses.add(paused);

  @override
  Future<List<RealtimeRenderedItem>> clear(int clearId) async {
    clears.add(clearId);
    return rendered;
  }

  @override
  Duration get outputLatency => const Duration(milliseconds: 50);

  @override
  Future<void> stop() async {
    stops++;
    await stopGate?.future;
  }
}

final class FakeDelegatedTurn implements DelegatedTurn {
  FakeDelegatedTurn({this.assistantMessageId = 'answer-1'});

  final _changes = StreamController<DelegatedTurnState>.broadcast();
  var cancelled = false;
  Completer<void>? cancelGate;

  /// What comes of a stop.
  var stop = DelegatedStop.stopped;

  @override
  final String? assistantMessageId;

  @override
  var state = DelegatedTurnState.working;

  @override
  var answer = '';

  void move(DelegatedTurnState next, {String answer = ''}) {
    state = next;
    this.answer = answer;
    _changes.add(next);
  }

  @override
  Stream<DelegatedTurnState> get changes => _changes.stream;

  var closed = false;

  @override
  void close() => closed = true;

  /// Whether a stop of it that finds another answer running is still owed.
  var owed = false;

  @override
  Future<DelegatedStop> cancel({bool owed = false}) async {
    cancelled = true;
    this.owed = owed;
    await cancelGate?.future;
    if (stop != DelegatedStop.notAsked) move(DelegatedTurnState.cancelled);
    return stop;
  }
}

final class FakeCallHost implements BridgeCallHost {
  var snapshot = <Map<String, String>>[];
  final exchanges = <RealtimeVoiceExchange>[];
  final merges = <(String, Map<String, Object?>)>[];
  final delegated = <String>[];
  final notices = <ChatVoiceModeNotice>[];
  var turn = FakeDelegatedTurn();
  Completer<void>? gate;

  @override
  List<Map<String, String>> chatSnapshot() => snapshot;

  /// The user's words the call has not let go of.
  final words = <String, String>{};
  var isOver = false;

  /// Holds each exchange being stored until it completes.
  Completer<void>? recording;

  /// What the chat throws at whoever asks it for anything, as once its app
  /// closes.
  Object? fails;

  @override
  void heard(String itemId, String said) => words[itemId] = said;

  @override
  void letGo(String itemId) {
    if (fails case final error?) throw error;
    words.remove(itemId);
  }

  @override
  void over() {
    if (fails case final error?) throw error;
    isOver = true;
  }

  @override
  Future<void> recordExchange(RealtimeVoiceExchange exchange) {
    if (fails case final error?) throw error;
    exchanges.add(exchange);
    return recording?.future ?? Future.value();
  }

  @override
  Future<void> mergeSpeech(
    String assistantMessageId,
    Map<String, Object?> voice,
  ) async => merges.add((assistantMessageId, voice));

  @override
  Future<DelegatedTurn> delegate(
    String text, {
    required Map<String, Object?> userVoice,
    String? spokenContext,
  }) async {
    delegated.add(text);
    await gate?.future;
    return turn;
  }

  @override
  void notice(ChatVoiceModeNotice notice) {
    if (fails case final error?) throw error;
    notices.add(notice);
  }
}
