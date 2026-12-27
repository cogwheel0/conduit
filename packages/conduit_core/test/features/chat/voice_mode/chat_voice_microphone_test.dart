import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/voice_mode/chat_voice_microphone.dart';
import 'package:conduit_core/features/chat/voice_mode/voice_mode_ports.dart';
import 'package:conduit_core/voice/voice_session.dart';
import 'package:fake_async/fake_async.dart';
import 'package:test/test.dart';

/// The recognizer and the wait capture, with what is running now. Every call
/// that waits is a point a test can hold, and fail.
final class _Host implements VoiceModeInput, VoiceAudioSessionPort {
  _Host({this.onDevice = true});

  final bool onDevice;
  bool open = false;
  bool held = false;
  bool waiting = false;
  int _stops = 0;
  int _waits = 0;
  StreamController<VoiceTranscriptEvent>? words;
  final calls = <String>[];

  /// The point to hold, counted from here on, and how to let it go.
  int? holdAt;
  Completer<void>? hold;
  String? heldStep;

  Future<void> _point(String name) async {
    calls.add(name);
    final at = holdAt;
    if (at == null) return;
    if (at > 0) {
      holdAt = at - 1;
      return;
    }
    holdAt = null;
    heldStep = name;
    await (hold = Completer<void>()).future;
  }

  @override
  bool get willUseNativeLocalStt => onDevice;
  @override
  bool get isUsingNativeLocalStt => onDevice;
  @override
  bool get isHoldingServerRecorderForResponse => held;
  @override
  Stream<int> get intensityStream => const Stream.empty();

  @override
  Future<Stream<VoiceTranscriptEvent>> beginListeningEvents({
    bool iosAudioSessionManagedExternally = false,
  }) async {
    final stops = _stops;
    await _point('listen');
    if (stops != _stops) return const Stream.empty();
    // The iPhone's engine is one: its recognizer takes it over as it starts,
    // the server's recorder finds it in use.
    if (waiting && !onDevice) throw StateError('in use');
    waiting = false;
    open = true;
    held = false;
    return (words = StreamController<VoiceTranscriptEvent>()).stream;
  }

  @override
  Future<bool> prepareResponseWaitHandoff() async {
    await _point('hand over');
    if (!held) open = false;
    return held;
  }

  @override
  Future<void> stopListening() async {
    ++_stops;
    open = held = false;
    await _point('stop');
  }

  @override
  ({Future<void> closed, Future<String> words}) finishListening() {
    calls.add('finish');
    return (closed: stopListening(), words: Future.value('two herons'));
  }

  @override
  Future<void> beginResponseWaitCapture({String? callKitCallId}) async {
    final wait = ++_waits;
    await _point('wait');
    if (wait == _waits) {
      waiting = true;
    } else if (onDevice) {
      throw StateError('replaced');
    }
  }

  @override
  Future<void> endResponseWaitCapture() async {
    ++_waits;
    waiting = false;
    await _point('end wait');
  }

  @override
  Future<void> configureForListening() => _point('listening mode');
  @override
  Future<void> configureForSpeaking() => _point('speaking mode');
  @override
  Future<void> configureForBargeInSpeaking() => _point('barge-in mode');

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('${invocation.memberName}');
}

final class _Call implements MicrophoneCall {
  @override
  MicrophoneWish wish = MicrophoneWish.closed;
  final failures = <Object>[];
  final said = <String>[];
  var endsWithWords = false;
  var nothingHeard = 0;
  var listens = 0;

  /// What the call was told it listens for, last.
  MicrophoneWish? toldFor;

  @override
  Object period = 0;

  @override
  void listening() {
    listens++;
    toldFor = wish;
  }

  @override
  void heard(VoiceTranscriptEvent event) => said.add(event.text);
  @override
  var keepsLastWords = false;
  Future<String>? lastWords;
  @override
  void saidLast(Future<String> words) => lastWords = words;
  @override
  void loudness(int intensity) {}
  @override
  bool ended() => endsWithWords;
  @override
  Future<void> heardNothing() async {
    nothingHeard++;
    wish = MicrophoneWish.closed;
  }

  @override
  Future<void> failed(Object error, StackTrace stackTrace) async {
    failures.add(error);
    if (wish == MicrophoneWish.bargeIn) wish = MicrophoneWish.keepAlive;
  }
}

({_Host host, _Call call, ChatVoiceMicrophone microphone}) _microphone({
  bool onDevice = true,
}) {
  final host = _Host(onDevice: onDevice);
  final call = _Call();
  return (
    host: host,
    call: call,
    microphone: ChatVoiceMicrophone(
      input: host,
      audio: host,
      call: call,
      isIOS: true,
      callKitCallId: () => null,
      audioSessionManagedExternally: () => true,
    ),
  );
}

/// When the step held is let go: just before the wish changes, just after,
/// once everything else has settled, or never.
enum _Release { first, once, late, never }

void _checkAgrees(_Host host, MicrophoneWish wish, String because) {
  final open = wish == MicrophoneWish.listening ||
      wish == MicrophoneWish.bargeIn;
  check(because: because, host.open).equals(open);
  check(because: because, host.waiting || host.held)
      .equals(wish == MicrophoneWish.keepAlive);
}

void main() {
  test('what the microphone should be', () {
    for (final (paused, muted, replying, bargeIn, wish) in [
      (true, false, false, false, MicrophoneWish.closed),
      (true, false, true, true, MicrophoneWish.closed),
      (true, true, true, true, MicrophoneWish.closed),
      (false, true, true, true, MicrophoneWish.keepAlive),
      (false, true, false, true, MicrophoneWish.closed),
      (false, false, true, true, MicrophoneWish.bargeIn),
      (false, false, true, false, MicrophoneWish.keepAlive),
      (false, false, false, false, MicrophoneWish.listening),
      (false, false, false, true, MicrophoneWish.listening),
    ]) {
      check(
        because: '$paused $muted $replying $bargeIn',
        microphoneFor(
          paused: paused,
          muted: muted,
          replying: replying,
          bargeIn: bargeIn,
        ),
      ).equals(wish);
    }
  });

  for (final onDevice in [true, false]) {
    test(
        'a wish that changes in the middle of any step is followed, whatever '
        'comes of the step, ${onDevice ? 'on the device' : 'with a server'}',
        () async {
      var held = 0;
      for (final from in MicrophoneWish.values) {
        for (final to in MicrophoneWish.values) {
          for (final then in MicrophoneWish.values) {
            for (final (back, turn) in [
              for (final back in [false, true])
                for (final turn in [false, true]) (back, turn),
            ]) {
              for (final (fails, released) in [
                for (final fails in [false, true])
                  for (final released in _Release.values) (fails, released),
              ]) {
                for (var at = 0; at < 6; at++) {
                  final (:host, :call, :microphone) = _microphone(
                    onDevice: onDevice,
                  );
                  call.wish = from;
                  await microphone.look();
                  host.holdAt = at;
                  call.wish = to;
                  // A turn's audio mode is set on the way.
                  if (turn) unawaited(microphone.beginTurn());
                  final looking = microphone.look();
                  await pumpEventQueue(times: 5);
                  final hold = host.hold;
                  if (hold == null) {
                    await looking;
                    continue;
                  }
                  held++;
                  void release() => fails
                      ? hold.completeError(StateError('the step failed'))
                      : hold.complete();
                  final before = microphone.changes;
                  if (released == _Release.first) release();
                  call.wish = then;
                  unawaited(microphone.look());
                  if (back) {
                    call.wish = to;
                    unawaited(microphone.look());
                  }
                  final changed = microphone.changes != before;
                  final what =
                      '$from, $to, $then, back: $back, turn: $turn, '
                      'fails: $fails, $released, at $at: ${host.calls}';
                  // Closing waits for nothing.
                  if (call.wish == MicrophoneWish.closed &&
                      released != _Release.first) {
                    var closed = false;
                    unawaited(microphone.look().then((_) => closed = true));
                    await pumpEventQueue(times: 10);
                    check(because: '$what, closed', host.open).isFalse();
                    check(because: '$what, closed', host.waiting || host.held)
                        .isFalse();
                    // Only a stop that is itself stuck may not be over.
                    if (!{'stop', 'end wait'}.contains(host.heldStep)) {
                      check(because: '$what, closed', closed).isTrue();
                    }
                  }
                  if (released == _Release.never) {
                    final closing = microphone.close();
                    hold.complete();
                    await closing;
                    continue;
                  }
                  // Without a change the wish waits for the step itself.
                  if (released == _Release.once && !changed) release();
                  if (released == _Release.once && changed) scheduleMicrotask(release);
                  if (released == _Release.late) {
                    if (changed) await pumpEventQueue(times: 10);
                    release();
                  }
                  await microphone.look();
                  await pumpEventQueue(times: 5);

                  // A failure is the call's only when nobody changed the wish.
                  if (changed || !fails) {
                    check(because: what, call.failures).isEmpty();
                    _checkAgrees(host, back ? to : then, what);
                    if (call.wish == MicrophoneWish.listening) {
                      check(because: what, call.toldFor)
                          .equals(MicrophoneWish.listening);
                    }
                    final calls = host.calls.length;
                    await microphone.look();
                    check(because: '$what, again', host.calls.length)
                        .equals(calls);
                  }
                }
              }
            }
          }
        }
      }
      check(held).isGreaterThan(300);
    });
  }

  test('a mode that failed in a paused call is set before the reply goes on',
      () async {
    final (:host, :call, :microphone) = _microphone();
    call.wish = MicrophoneWish.listening;
    await microphone.look();
    // The mode is what is held: after the stop.
    host
      ..holdAt = 1
      ..calls.clear();
    call.wish = MicrophoneWish.closed;
    final turn = microphone.beginTurn();
    await pumpEventQueue();
    host.hold!.completeError(StateError('no route'));
    await turn;
    check(call.failures).isEmpty();
    host.calls.clear();
    call.wish = MicrophoneWish.keepAlive;
    await microphone.look();
    check(host.calls).deepEquals(['speaking mode', 'wait']);
  });

  test('a wait capture that dies before its start is reported has not started',
      () async {
    for (final reported in [false, true]) {
      final (:host, :call, :microphone) = _microphone();
      call.wish = MicrophoneWish.keepAlive;
      if (!reported) host.holdAt = 0;
      final looking = microphone.look();
      await pumpEventQueue();
      microphone.died(StateError('route lost'));
      host.hold?.complete();
      await looking;
      await pumpEventQueue();
      check(because: 'reported: $reported', call.failures).length.equals(1);
    }
  });

  test('every fact wakes whoever reads it, once its change is whole', () async {
    var woken = 0;
    final facts = MicrophoneFacts(() => woken++);
    for (final change in <void Function()>[
      facts.pause,
      facts.mute,
      facts.comeBack,
      () => facts.hold(SystemHold.call),
      () => facts.giveBack(SystemHold.call),
      facts.nextTurn,
      () => facts.bargeInFailed = true,
      () => facts
        ..awaitingReply = true
        ..doing = ChatVoiceModePhase.speaking,
    ]) {
      final before = woken;
      change();
      check(woken).equals(before);
      await pumpEventQueue();
      check(woken).equals(before + 1);
    }
  });

  test('audio given back to a call that was not held begins nothing', () {
    final facts = MicrophoneFacts(() {})
      ..hold(SystemHold.interruption)
      ..comeBack();
    final period = facts.period;
    facts.giveBack(SystemHold.interruption);
    check(facts.period).equals(period);
    facts
      ..hold(SystemHold.interruption)
      ..giveBack(SystemHold.interruption);
    check(facts.period).not((it) => it.equals(period));
  });

  for (final (from, muted, kept) in [
    (MicrophoneWish.listening, true, true),
    (MicrophoneWish.listening, false, false),
    (MicrophoneWish.bargeIn, true, false),
  ]) {
    test('closing from ${from.name}, ${muted ? '' : 'not '}for a mute alone, '
        'keeps ${kept ? '' : 'no '}last words', () async {
      final (:host, :call, :microphone) = _microphone();
      call.wish = from;
      await microphone.look();
      call
        ..keepsLastWords = muted
        ..wish = MicrophoneWish.closed;
      await microphone.look();
      check(host.open).isFalse();
      check(host.calls.contains('finish')).equals(kept);
      check(await call.lastWords).equals(kept ? 'two herons' : null);
    });
  }

  test('a mute as a listen under a reply goes on after it keeps last words',
      () async {
    final (:host, :call, :microphone) = _microphone();
    call.wish = MicrophoneWish.bargeIn;
    await microphone.look();
    host.holdAt = 0;
    call.wish = MicrophoneWish.listening;
    unawaited(microphone.look());
    await pumpEventQueue();
    check(host.heldStep).equals('listening mode');

    call
      ..keepsLastWords = true
      ..wish = MicrophoneWish.closed;
    await microphone.look();
    check(await call.lastWords).equals('two herons');
    check(host.open).isFalse();
  });

  test('a pause while a listen opens does not wait for it', () async {
    final (:host, :call, :microphone) = _microphone();
    host.holdAt = 2;
    call.wish = MicrophoneWish.listening;
    unawaited(microphone.look());
    await pumpEventQueue();
    check(host.calls.last).equals('listen');

    call.wish = MicrophoneWish.closed;
    await microphone.look();
    check(host.calls.last).equals('stop');
    host.hold!.complete();
    await pumpEventQueue();
    check(host.open).isFalse();
  });

  test('a capture still wished for that cannot start is the call\'s to judge',
      () async {
    for (final (wish, after) in [
      (MicrophoneWish.listening, null),
      (MicrophoneWish.keepAlive, null),
      // The reply goes on without Barge In.
      (MicrophoneWish.bargeIn, MicrophoneWish.keepAlive),
    ]) {
      final (:host, :call, :microphone) = _microphone();
      host.holdAt = wish == MicrophoneWish.keepAlive ? 0 : 2;
      call.wish = wish;
      final looking = microphone.look();
      await pumpEventQueue();
      host.hold!.completeError(StateError('no microphone'));
      await looking;
      check(because: '$wish', call.failures).length.equals(1);
      if (after != null) _checkAgrees(host, after, '$wish');
    }
  });

  test('a turn sets its audio mode after the hand-over, before the wait',
      () async {
    for (final (wish, held, calls) in [
      (MicrophoneWish.keepAlive, false, ['hand over', 'speaking mode', 'wait']),
      (MicrophoneWish.keepAlive, true, ['hand over', 'barge-in mode']),
      (MicrophoneWish.bargeIn, false, ['barge-in mode']),
      (MicrophoneWish.closed, false, ['stop', 'speaking mode']),
    ]) {
      final (:host, :call, :microphone) = _microphone();
      call.wish = MicrophoneWish.listening;
      await microphone.look();
      host
        ..held = held
        ..calls.clear();
      call.wish = wish;
      await microphone.beginTurn();
      check(because: '$wish, held: $held', host.calls).deepEquals(calls);
      check(because: '$wish', host.held).equals(held);

      // A held recorder goes on into the next listen.
      if (held) {
        host.calls.clear();
        call.wish = MicrophoneWish.listening;
        await microphone.look();
        check(host.calls).deepEquals(['listening mode', 'listen']);
      }
    }
  });

  test('a listen opened under a reply goes on after it', () async {
    final (:host, :call, :microphone) = _microphone();
    call.wish = MicrophoneWish.bargeIn;
    await microphone.look();
    host.calls.clear();
    final listens = call.listens;
    call.wish = MicrophoneWish.listening;
    await microphone.look();
    check(host.calls).deepEquals(['listening mode']);
    check(call.listens).equals(listens + 1);
  });

  for (final wish in [MicrophoneWish.listening, MicrophoneWish.bargeIn]) {
    test('a stream that ends by itself opens again, five times at most, '
        'as $wish', () async {
      final clock = FakeAsync();
      final (:host, :call, :microphone) = _microphone();
      // The end of a subscription completes outside the fake time.
      Future<void> elapse(int milliseconds) async {
        clock.elapse(Duration(milliseconds: milliseconds));
        for (var turn = 0; turn < 10; turn++) {
          await pumpEventQueue(times: 2);
          clock.flushMicrotasks();
        }
      }

      int listens() => host.calls.where((call) => call == 'listen').length;
      call.wish = wish;
      clock.run((_) => unawaited(microphone.look()));
      await elapse(0);
      check(listens()).equals(1);

      for (final (opened, delay) in [(1, 250), (2, 500), (3, 1000), (4, 2000)]) {
        host.open = false;
        unawaited(host.words!.close());
        await elapse(0);
        await elapse(delay - 1);
        check(because: 'too early', listens()).equals(opened);
        await elapse(1);
        check(because: 'after $delay ms', listens()).equals(opened + 1);
      }
      unawaited(host.words!.close());
      await elapse(60000);
      check(call.nothingHeard).equals(1);
      check(listens()).equals(5);
    });
  }

  test('empty listens are counted within one stretch of listening', () async {
    final clock = FakeAsync();
    final (:host, :call, :microphone) = _microphone();
    Future<void> elapse(Duration time) async {
      clock.elapse(time);
      for (var turn = 0; turn < 10; turn++) {
        await pumpEventQueue(times: 2);
        clock.flushMicrotasks();
      }
    }

    call.wish = MicrophoneWish.bargeIn;
    clock.run((_) => unawaited(microphone.look()));
    await elapse(Duration.zero);
    for (var period = 1; period <= 3; period++) {
      for (var empty = 0; empty < 4; empty++) {
        unawaited(host.words!.close());
        // The last try of a stretch still waits as the next one begins.
        await elapse(empty == 3 ? Duration.zero : const Duration(seconds: 2));
      }
      call
        ..period = period
        ..wish = MicrophoneWish.listening;
      clock.run((_) => unawaited(microphone.look()));
      await elapse(Duration.zero);
      check(because: 'in stretch $period', host.open).isTrue();
    }
    check(call.nothingHeard).equals(0);
  });

  test('a stream that ends with words opens again at once', () async {
    final (:host, :call, :microphone) = _microphone();
    call
      ..wish = MicrophoneWish.bargeIn
      ..endsWithWords = true;
    await microphone.look();
    final first = host.words!;
    first.add(const VoiceTranscriptEvent(text: 'and the teapot', isFinal: true));
    await first.close();
    await pumpEventQueue();
    check(call.said).deepEquals(['and the teapot']);
    check(host.words).not((it) => it.identicalTo(first));
    check(host.open).isTrue();
  });

  test('once over, the capture is off at once, and nothing starts', () async {
    for (final wish in MicrophoneWish.values) {
      for (var at = 0; at < 6; at++) {
        final (:host, :call, :microphone) = _microphone();
        call.wish = MicrophoneWish.listening;
        await microphone.look();
        host.holdAt = at;
        call.wish = wish;
        unawaited(microphone.beginTurn());
        await pumpEventQueue();
        final handing = host.heldStep == 'hand over';
        host.holdAt = null;
        var closed = false;
        final closing = microphone.close().then((_) => closed = true);
        await pumpEventQueue();
        final what = '$wish at $at: ${host.calls}';
        check(because: what, host.open || host.waiting).isFalse();
        // Another call must not begin into a hand-over.
        check(because: what, closed).equals(!handing);
        final hold = host.hold;
        if (hold != null && !hold.isCompleted) hold.complete();
        await closing;
        host.calls.clear();
        await microphone.look();
        await microphone.beginTurn();
        check(because: what, host.calls).isEmpty();
        check(because: what, call.failures).isEmpty();
      }
    }
  });
}
