import 'dart:async';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/conduit_core.dart';
import 'package:conduit_core/features/chat/services/server_vad_recorder.dart';
import 'package:test/test.dart';

void main() {
  test('a stop reaches a recorder that is still starting', () async {
    final recorder = _SlowRecorder();
    final session = ServerVadRecorderSession(recorder);
    late final StreamSubscription<Uint8List> vad;
    final refused = check(
      session.start(
        config: const AudioCaptureConfig(
          profile: AudioCaptureProfile.dictation,
        ),
        iosAudioSessionManagedExternally: false,
        connectVad: (audio) async => vad = audio.listen((_) {}),
        onRecorderError: (_, _) {},
      ),
    ).throws<StateError>();
    await pumpEventQueue();
    check(recorder.calls).deepEquals(['start']);

    await session.stopForwarding();
    await session.stopRecorder();
    check(recorder.calls).deepEquals(['start', 'stop']);
    recorder.started.complete(const Stream.empty());
    await refused;
    await vad.cancel();
  });
}

/// Takes its time to start, as one that waits for a headset.
class _SlowRecorder extends NullAudioCapture {
  final calls = <String>[];
  final started = Completer<Stream<Uint8List>>();

  @override
  Future<bool> hasPermission() async => true;

  @override
  Future<Stream<Uint8List>> startStream(AudioCaptureConfig config) {
    calls.add('start');
    return started.future;
  }

  @override
  Future<void> stop() async => calls.add('stop');
}
