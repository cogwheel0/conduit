import 'dart:async';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/realtime_call/bridge_call_engine.dart';
import 'package:conduit_core/features/chat/realtime_call/bridge_call_host.dart';
import 'package:conduit_core/features/chat/realtime_call/realtime_bridge_transport.dart';
import 'package:conduit_core/features/chat/realtime_call/realtime_call_ports.dart';
import 'package:conduit_core/features/chat/realtime_call/realtime_call_state.dart';
import 'package:conduit_core/voice/voice_session.dart';
import 'package:test/fake.dart';
import 'package:test/test.dart';

final class _Transport extends Fake implements RealtimeBridgeTransport {
  _Transport(this._close);

  final Future<void> Function() _close;
  final dropped = Completer<String?>();

  @override
  Future<RealtimeBridgeReady> open() async =>
      (model: 'gpt-realtime', voice: 'marin');

  @override
  Stream<Map<String, Object?>> get events => const Stream.empty();

  @override
  void send(Map<String, Object?> command) {}

  @override
  Future<String?> get closed => dropped.future;

  @override
  ChatVoiceModeError get endKind => ChatVoiceModeError.callCutOff;

  @override
  Future<void> close() => _close();
}

final class _Audio extends Fake implements RealtimePcmAudioPort {
  var open = false;

  @override
  Future<void> start() async => open = true;

  Object? stopError;

  @override
  Future<void> stop() async {
    if (stopError case final error?) throw error;
    open = false;
  }

  @override
  Stream<Uint8List> get captureFrames => const Stream.empty();

  @override
  Stream<RealtimePlaybackReport> get reports => const Stream.empty();

  @override
  Stream<String> get failures => const Stream.empty();

  @override
  Duration get outputLatency => Duration.zero;

  @override
  void setCaptureEnabled(bool enabled) {}

  @override
  Future<List<RealtimeRenderedItem>> clear(int clearId) async => const [];
}

final class _Host extends Fake implements BridgeCallHost {
  @override
  List<Map<String, String>> chatSnapshot() => const [];
}

void main() {
  for (final (closing, close) in <(String, Future<void> Function())>[
    ('fails to close', () async => throw StateError('close failed')),
    ('never closes', () => Completer<void>().future),
  ]) {
    for (final dropped in [false, true]) {
      test('${dropped ? 'a lost connection' : 'a hang-up'} closes the '
          'microphone when the connection $closing', () async {
        final transport = _Transport(close);
        final audio = _Audio();
        final engine = BridgeCallEngine(
          transport: transport,
          audio: audio,
          host: _Host(),
        );
        var audioEnded = false;
        unawaited(engine.audioEnded.then((_) => audioEnded = true));
        await engine.connect(engine.openAudio());
        check(audio.open).isTrue();

        if (dropped) {
          transport.dropped.complete('Voice connection closed.');
        } else {
          unawaited(engine.end());
        }
        await pumpEventQueue();

        check(engine.state.phase).equals(RealtimeCallPhase.ended);
        check(audio.open).isFalse();
        check(audioEnded).isTrue();
      });
    }
  }

  test('audio that fails to stop is not said to have ended, and the call '
      'still ends', () async {
    final audio = _Audio()..stopError = StateError('stop failed');
    final engine = BridgeCallEngine(
      transport: _Transport(() async {}),
      audio: audio,
      host: _Host(),
    );
    var audioEnded = false;
    unawaited(engine.audioEnded.then((_) => audioEnded = true));
    await engine.connect(engine.openAudio());

    await engine.end();
    await pumpEventQueue();

    check(engine.state.phase).equals(RealtimeCallPhase.ended);
    check(audioEnded).isFalse();
  });
}
