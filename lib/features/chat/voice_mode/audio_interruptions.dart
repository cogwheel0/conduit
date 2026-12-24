import 'package:audio_session/audio_session.dart';

/// iOS's interruptions of [session]: true as one begins, false once the app
/// may go on by itself. One that ends without saying so is not told: the call
/// stays paused until the person resumes it.
Stream<bool> audioInterruptions(Future<AudioSession> session) =>
    Stream.fromFuture(session)
        .asyncExpand((session) => session.interruptionEventStream)
        .where(
          (event) => event.begin || event.type == AudioInterruptionType.pause,
        )
        .map((event) => event.begin);
