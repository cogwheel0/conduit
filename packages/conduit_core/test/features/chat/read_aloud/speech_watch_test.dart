import 'dart:async';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/read_aloud/device_speech_engine.dart';
import 'package:conduit_core/features/chat/read_aloud/tts_manager.dart';
import 'package:conduit_core/features/chat/server_speech/server_speech.dart';
import 'package:conduit_core/ports/audio_playback_port.dart';
import 'package:fake_async/fake_async.dart';
import 'package:test/fake.dart';
import 'package:test/test.dart';

/// A call's speech that says nothing any more ends, and nothing else does.
void main() {
  final player = _Player();
  final previousFactory = AudioPlaybackPort.hostFactory;
  // Before the manager is first made, so it plays through this player.
  AudioPlaybackPort.hostFactory = () => player;
  final previousStore = TtsManager.clipStore;
  TtsManager.clipStore = _ClipStore();
  final manager = TtsManager.instance;
  // One for all: the player's queue goes on from test to test.
  final time = FakeAsync();
  tearDownAll(() {
    AudioPlaybackPort.hostFactory = previousFactory;
    TtsManager.clipStore = previousStore;
  });

  /// Lets [by] pass. What the manager's queues wait for can complete outside
  /// fake time: both take turns.
  Future<void> go([Duration by = Duration.zero]) async {
    for (var second = 0; second <= by.inSeconds; second++) {
      for (var turn = 0; turn < 12; turn++) {
        time.flushMicrotasks();
        await pumpEventQueue(times: 2);
      }
      if (second < by.inSeconds) time.elapse(const Duration(seconds: 1));
    }
  }

  /// Runs [body] with a reply begun; [body] gets what the call hears.
  Future<void> inCall(
    Future<void> Function(_Engine engine, List<TtsEvent> events)
    body, {
    ServerSpeechProvider? server,
  }) async {
    final engine = _Engine();
    final events = <TtsEvent>[];
    final sub = manager.events.listen(events.add);
    player.reset();
    await manager.debugSetNativeTtsService(engine);
    await manager.initialize(
      config: const TtsConfig(splitOn: TtsManager.splitOnParagraphs),
    );
    manager.setServerSpeech(server);
    time.run(
      (_) => unawaited(manager.startStreaming(useServer: server != null)),
    );
    await go();
    check(manager.isPlaying).isTrue();
    await body(engine, events);
    await manager.reset();
    await manager.debugSetNativeTtsService(null);
    manager.setServerSpeech(null);
    await sub.cancel();
    check(time.periodicTimerCount).equals(0);
  }

  void isOver(List<TtsEvent> events) => check(events.last)
      .isA<TtsCancelled>()
      .has((it) => it.unasked, 'unasked')
      .isTrue();

  Future<void> say(String words, {bool whole = true}) async {
    time.run(
      (_) => unawaited(
        whole
            ? manager.finishStreaming(finalText: words)
            : manager.feedStreamingText(words),
      ),
    );
    await go();
  }

  test('a sentence the engine never begins', () async {
    await inCall((engine, events) async {
      await say('Ferry at noon.');
      await go(const Duration(seconds: 9));
      check(manager.isPlaying).isTrue();
      await go(const Duration(seconds: 3));
      check(manager.isPlaying).isFalse();
      check(engine.stops).equals(1);
      isOver(events);
    });
  });

  for (final (speaks, over) in [(false, true), (true, false), (null, false)]) {
    test('a sentence begun and no word of it since, the engine '
        '${switch (speaks) {
          true => 'speaking',
          false => 'not speaking',
          null => 'not to be asked',
        }}', () async {
      await inCall((engine, events) async {
        engine.speaks = speaks;
        await say('Ferry at noon.');
        engine.emit('start');
        for (var second = 0; second < 20; second++) {
          await go(const Duration(seconds: 1));
          engine.emit('progress');
        }
        await go();
        check(manager.isPlaying).isTrue();
        await go(const Duration(minutes: 1));
        check(manager.isPlaying).equals(!over);
        if (over) isOver(events);
      });
    });
  }

  test('a held reply waits; one that does not go on ends', () async {
    await inCall((engine, events) async {
      engine.speaks = false;
      await say('Ferry at noon.');
      engine.emit('start');
      await go();
      time.run((_) => unawaited(manager.pause()));
      await go(const Duration(minutes: 2));
      check(manager.isPlaying).isTrue();
      time.run((_) => unawaited(manager.resume()));
      await go(const Duration(seconds: 7));
      check(manager.isPlaying).isFalse();
      isOver(events);
    });
  });

  test('a reply still being written is waited for', () async {
    await inCall((engine, events) async {
      engine.speaks = false;
      await go(const Duration(minutes: 2));
      await say('Ferry at noon.\n\nOr at', whole: false);
      engine
        ..emit('start')
        ..emit('complete');
      await go(const Duration(minutes: 2));
      check(manager.isPlaying).isTrue();
      await say('Ferry at noon.\n\nOr at one.');
      check(engine.spoken).deepEquals(['Ferry at noon.', 'Or at one.']);
    });
  });

  test('words beside the reply count as none of its sentences', () async {
    await inCall((engine, events) async {
      await say('Ferry at noon.\n\nOr at', whole: false);
      time.run((_) => unawaited(manager.sayAside('Look there.')));
      await go();
      engine
        ..emit('start')
        ..emit('complete');
      await go();
      await say('Ferry at noon.\n\nOr at one.');
      engine
        ..emit('start')
        ..emit('complete');
      await go();
      check(engine.spoken)
          .deepEquals(['Ferry at noon.', 'Look there.', 'Or at one.']);
      check(events.whereType<TtsChunkStarted>().map((it) => it.chunkIndex))
          .deepEquals([0, -1, 1]);
    });
  });

  for (final (held, spoken) in [
    ('I will ask first.', ['I will ask first.', 'Look there.', 'Done.']),
    ('先に確認します。', ['先に確認します。', 'Look there.', 'Done.']),
    ('I will ask', ['Look there.', 'I will ask first.', 'Done.']),
  ]) {
    test('words beside the reply come after its last sentence, if that is '
        'whole: $held', () async {
      await inCall((engine, events) async {
        await say(held, whole: false);
        check(engine.spoken).isEmpty();
        time.run((_) => unawaited(manager.sayAside('Look there.')));
        await go();
        final whole = held == 'I will ask' ? '$held first.' : held;
        await say('$whole\n\nDone.');
        for (var said = 0; said < 3; said++) {
          engine
            ..emit('start')
            ..emit('complete');
          await go();
        }
        check(engine.spoken).deepEquals(spoken);
      });
    });
  }

  test('a cancel nobody asked for', () async {
    await inCall((engine, events) async {
      await say('Ferry at noon.');
      engine
        ..emit('start')
        ..emit('cancel');
      await go();
      check(manager.isPlaying).isFalse();
      isOver(events);
    });
  });

  test('a stop is no cancel nobody asked for', () async {
    await inCall((engine, events) async {
      await say('Ferry at noon.');
      engine.emit('start');
      await go();
      time.run((_) => unawaited(manager.stop()));
      await go();
      check(events.last)
          .isA<TtsCancelled>()
          .has((it) => it.unasked, 'unasked')
          .isFalse();
    });
  });

  group('the server speaks:', () {
    test('a sentence it takes its time for is waited for, and a player that '
        'stands still is not', () async {
      final server = _Server();
      await inCall(server: server, (engine, events) async {
        await say('Ferry at noon.\n\nOr at one.');
        await go(const Duration(minutes: 1));
        check(manager.isPlaying).isTrue();

        server.answer('Ferry at noon.');
        await go();
        check(player.playing).isTrue();
        for (var second = 1; second <= 20; second++) {
          await go(const Duration(seconds: 1));
          player.reachedPosition = Duration(seconds: second);
        }
        player.complete();
        await go(const Duration(minutes: 1));
        check(manager.isPlaying).isTrue();

        server.answer('Or at one.');
        await go(const Duration(seconds: 3));
        check(manager.isPlaying).isTrue();
        final stops = player.stops;
        // The Mac's counts on by itself while the window says that it plays.
        for (var second = 1; second <= 5; second++) {
          await go(const Duration(seconds: 1));
          player.position += const Duration(seconds: 1);
        }
        check(manager.isPlaying).isFalse();
        check(player.stops).equals(stops + 1);
        isOver(events);
      });
    });

    test('a sentence that fails ends those before it', () async {
      final server = _Server();
      await inCall(server: server, (engine, events) async {
        await say('Ferry at noon.\n\nOr at one.');
        server.answer('Ferry at noon.');
        await go();
        check(player.playing).isTrue();
        await go(const Duration(seconds: 1));
        check(player.playing).isTrue();
        server.fails = true;
        server.fail('Or at one.');
        await go(const Duration(seconds: 3));
        check(manager.isPlaying).isFalse();
        check(player.playing).isFalse();
        check(events.whereType<TtsError>()).length.equals(1);
      });
    });
  });
}

final class _Engine extends Fake implements DeviceSpeechEngine {
  final _events = StreamController<NativeTtsEvent>.broadcast(sync: true);
  final spoken = <String>[];
  var stops = 0;
  bool? speaks = true;

  void emit(String type) => _events.add(NativeTtsEvent(type: type));

  @override
  Stream<NativeTtsEvent> get events => _events.stream;
  @override
  bool get replacesOnSpeak => false;
  @override
  Future<bool> isAvailable() async => true;
  @override
  Future<bool?> isSpeaking() async => speaks;
  @override
  Future<bool> speak({
    required String text,
    String? voiceIdentifier,
    required double rate,
    required double pitch,
    required double volume,
    bool voiceCall = false,
  }) async {
    spoken.add(text);
    return true;
  }

  @override
  Future<bool> stop() async {
    stops++;
    return true;
  }

  @override
  Future<bool> pause() async => true;
  @override
  Future<bool> resume() async => false;
}

final class _Player extends NullAudioPlayback {
  final _states = StreamController<AudioPlaybackState>.broadcast(sync: true);
  var playing = false;
  var stops = 0;
  @override
  Duration position = Duration.zero;
  @override
  Duration reachedPosition = Duration.zero;
  @override
  AudioProcessingState processingState = AudioProcessingState.idle;
  @override
  int? currentIndex;

  void reset() {
    playing = false;
    position = reachedPosition = Duration.zero;
    processingState = AudioProcessingState.idle;
    currentIndex = null;
  }

  void complete() {
    processingState = AudioProcessingState.completed;
    _states.add(
      AudioPlaybackState(playing: playing, processingState: processingState),
    );
  }

  @override
  Stream<AudioPlaybackState> get stateChanges => _states.stream;

  @override
  Future<void> setClips(
    List<AudioClip> clips, {
    int initialIndex = 0,
    Duration initialPosition = Duration.zero,
  }) async {
    currentIndex = initialIndex;
    processingState = AudioProcessingState.ready;
  }

  @override
  Future<void> play() async => playing = true;

  @override
  Future<void> seek(Duration? position, {int? index}) async {
    this.position = position ?? Duration.zero;
    currentIndex = index ?? currentIndex;
    processingState = AudioProcessingState.ready;
  }

  @override
  Future<void> stop() async {
    stops++;
    playing = false;
  }
}

final class _Server extends Fake implements ServerSpeechProvider {
  final _asked = <String, Completer<SynthesizedSpeech>>{};
  var fails = false;

  void answer(String text) => _asked[text]!.complete((
    bytes: Uint8List.fromList([1]),
    mimeType: 'audio/mpeg',
  ));

  void fail(String text) =>
      _asked[text]!.completeError(StateError('synthetic'));

  @override
  bool get canSynthesize => true;

  @override
  Future<SynthesizedSpeech> synthesize(
    String text, {
    String? preferredVoice,
    double? speed,
  }) {
    if (fails) return Future.error(StateError('synthetic'));
    return (_asked[text] = Completer()).future;
  }
}

final class _ClipStore implements TtsClipStore {
  @override
  Future<Uri> store(
    int sessionId,
    int index,
    Uint8List bytes,
    String mimeType,
  ) async => Uri.parse('synthetic:$sessionId/$index');

  @override
  Future<void> release(Uri uri) async {}
}
