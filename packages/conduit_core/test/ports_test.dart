import 'package:conduit_core/conduit_core.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/services/location_service.dart';
import 'package:conduit_core/testing.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

void main() {
  group('StaticAppLifecycle', () {
    test('reports a permanently foreground host', () async {
      const lifecycle = StaticAppLifecycle();
      expect(lifecycle.current, AppLifecyclePhase.resumed);
      expect(lifecycle.current!.isForeground, isTrue);
      // Never emitting is the point: a host with no phase changes has
      // nothing to announce, and engines must not sit waiting for one.
      expect(await lifecycle.changes.isEmpty, isTrue);
    });

    test('can report a fixed non-default phase', () {
      const lifecycle = StaticAppLifecycle(AppLifecyclePhase.paused);
      expect(lifecycle.current, AppLifecyclePhase.paused);
      expect(lifecycle.current!.isBackground, isTrue);
    });
  });

  group('AppLifecyclePhase', () {
    test('mirrors the host lifecycle enum exactly', () {
      // The adapters map Flutter's AppLifecycleState and other hosts' window
      // events onto this one for one. Adding or renaming a value silently
      // breaks that mapping, so pin the shape.
      expect(AppLifecyclePhase.values.map((p) => p.name).toList(), <String>[
        'resumed',
        'inactive',
        'hidden',
        'paused',
        'detached',
      ]);
    });

    test('inactive counts as foreground', () {
      // A pulled-down notification shade and an unfocused desktop window both
      // report `inactive`. Treating that as background would tear the socket
      // down and reconnect constantly.
      expect(AppLifecyclePhase.inactive.isForeground, isTrue);
      expect(AppLifecyclePhase.inactive.isBackground, isFalse);
    });

    test('resumed is foreground and nothing else is', () {
      expect(AppLifecyclePhase.resumed.isForeground, isTrue);
      for (final phase in <AppLifecyclePhase>[
        AppLifecyclePhase.hidden,
        AppLifecyclePhase.paused,
        AppLifecyclePhase.detached,
      ]) {
        expect(phase.isForeground, isFalse, reason: '$phase');
        expect(phase.isBackground, isTrue, reason: '$phase');
      }
    });

    test('every phase is exactly one of foreground or background', () {
      // The two predicates drive independent decisions (hold the socket vs
      // stop polling). A phase that is neither would quietly do both.
      for (final phase in AppLifecyclePhase.values) {
        expect(
          phase.isForeground ^ phase.isBackground,
          isTrue,
          reason: '$phase must be exactly one of foreground/background',
        );
      }
    });
  });

  group('CoverableAppLifecycle', () {
    late FakeAppLifecycle host;
    late CoverableAppLifecycle lifecycle;
    late List<AppLifecyclePhase> seen;

    setUp(() {
      host = FakeAppLifecycle();
      lifecycle = CoverableAppLifecycle(host);
      seen = <AppLifecyclePhase>[];
      lifecycle.changes.listen(seen.add);
    });

    tearDown(() async {
      await lifecycle.dispose();
      await host.dispose();
    });

    test('uncovered, it is the host: its phase and every change', () {
      host
        ..emit(AppLifecyclePhase.inactive)
        ..emit(AppLifecyclePhase.hidden)
        ..emit(AppLifecyclePhase.paused)
        ..emit(AppLifecyclePhase.paused);
      expect(lifecycle.current, AppLifecyclePhase.paused);
      expect(seen, <AppLifecyclePhase>[
        AppLifecyclePhase.inactive,
        AppLifecyclePhase.hidden,
        AppLifecyclePhase.paused,
        AppLifecyclePhase.paused,
      ]);
      // The window's activation means nothing without a cover.
      lifecycle.coveredSceneChanged(AppLifecyclePhase.resumed);
      expect(lifecycle.current, AppLifecyclePhase.paused);
      expect(seen, hasLength(4));
    });

    test('covered with the window active, it stays in the foreground', () {
      lifecycle.cover();
      // The host losing its view to the cover.
      host
        ..emit(AppLifecyclePhase.inactive)
        ..emit(AppLifecyclePhase.hidden)
        ..emit(AppLifecyclePhase.paused);
      // A second screen asked for meanwhile, refused at once.
      lifecycle
        ..cover()
        ..uncover();
      host.emit(AppLifecyclePhase.detached);
      expect(lifecycle.current, AppLifecyclePhase.resumed);
      expect(seen, isEmpty);

      // The cover goes: the host has its view back first.
      host
        ..emit(AppLifecyclePhase.inactive)
        ..emit(AppLifecyclePhase.resumed);
      lifecycle.uncover();
      expect(lifecycle.current, AppLifecyclePhase.resumed);
      expect(seen, isEmpty);
      host.emit(AppLifecyclePhase.inactive);
      expect(seen, <AppLifecyclePhase>[AppLifecyclePhase.inactive]);
    });

    test('covered, the window going to the background and back is told', () {
      lifecycle.cover();
      host.emit(AppLifecyclePhase.paused);
      lifecycle
        ..coveredSceneChanged(AppLifecyclePhase.inactive)
        ..coveredSceneChanged(AppLifecyclePhase.paused);
      expect(lifecycle.current, AppLifecyclePhase.paused);
      lifecycle
        ..coveredSceneChanged(AppLifecyclePhase.paused)
        ..coveredSceneChanged(AppLifecyclePhase.inactive)
        ..coveredSceneChanged(AppLifecyclePhase.resumed);
      expect(lifecycle.current, AppLifecyclePhase.resumed);
      expect(seen, <AppLifecyclePhase>[
        AppLifecyclePhase.inactive,
        AppLifecyclePhase.paused,
        AppLifecyclePhase.inactive,
        AppLifecyclePhase.resumed,
      ]);
    });

    test('the cover going in the background leaves it in the background '
        'until the host resumes', () {
      lifecycle
        ..cover()
        ..coveredSceneChanged(AppLifecyclePhase.inactive)
        ..coveredSceneChanged(AppLifecyclePhase.paused)
        ..uncover();
      seen.clear();
      // The host's view back in a window that is not active.
      host.emit(AppLifecyclePhase.inactive);
      expect(lifecycle.current, AppLifecyclePhase.paused);
      expect(seen, isEmpty);

      host.emit(AppLifecyclePhase.resumed);
      expect(lifecycle.current, AppLifecyclePhase.resumed);
      host.emit(AppLifecyclePhase.inactive);
      expect(seen, <AppLifecyclePhase>[
        AppLifecyclePhase.resumed,
        AppLifecyclePhase.inactive,
      ]);
    });

    test('what the host says when the cover goes is told, if it differs', () {
      lifecycle.cover();
      host.emit(AppLifecyclePhase.paused);
      lifecycle.uncover();
      expect(lifecycle.current, AppLifecyclePhase.paused);
      expect(seen, <AppLifecyclePhase>[AppLifecyclePhase.paused]);
    });
  });

  group('FlushScheduler', () {
    test('the microtask scheduler defers, and does not run inline', () async {
      final order = <String>[];
      const MicrotaskFlushScheduler().scheduleFlush(() => order.add('flush'));
      order.add('caller');
      await Future<void>.delayed(Duration.zero);

      // The whole point of the port: the caller finishes its turn before the
      // batch lands, so deltas arriving in the same turn coalesce.
      expect(order, ['caller', 'flush']);
    });

    test('the immediate scheduler runs inline', () {
      final order = <String>[];
      const ImmediateFlushScheduler().scheduleFlush(() => order.add('flush'));
      order.add('caller');

      expect(order, ['flush', 'caller']);
    });

    test('schedulers do not coalesce for the caller', () async {
      // The buffer guards with its own "frame scheduled" flag and relies on
      // being called once per request; an implementation that deduplicated
      // would strand the last delta.
      var calls = 0;
      const scheduler = MicrotaskFlushScheduler();
      scheduler.scheduleFlush(() => calls++);
      scheduler.scheduleFlush(() => calls++);
      await Future<void>.delayed(Duration.zero);

      expect(calls, 2);
    });

    test('the unbound host default defers rather than throwing', () async {
      // A host that forgets to bind should still stream, one frame late at
      // worst. Tests and main.dart both install the frame-callback version,
      // so this is the daemon/unbound path.
      expect(FlushScheduler.hostDefault, isA<MicrotaskFlushScheduler>());
    });
  });

  group('PostFrameScheduler', () {
    test('never runs the callback synchronously', () async {
      final order = <String>[];
      const MicrotaskPostFrameScheduler().runAfterCurrentFrame(
        () => order.add('deferred'),
      );
      order.add('caller');
      await Future<void>.delayed(Duration.zero);

      // The contract callers depend on: the work must land after the current
      // call stack has unwound, never inside it.
      expect(order, ['caller', 'deferred']);
    });

    test('the unbound host default is the microtask one', () {
      expect(
        PostFrameScheduler.hostDefault,
        isA<MicrotaskPostFrameScheduler>(),
      );
    });
  });

  group('NullAudioPlayback', () {
    test('accepts a queue and reports nothing playing', () async {
      final player = NullAudioPlayback();
      addTearDown(player.dispose);

      await player.setClips([
        AudioClip(uri: Uri.parse('file:///tmp/a.mp3'), tag: 0),
        AudioClip(uri: Uri.parse('file:///tmp/b.mp3'), tag: 1),
      ]);
      await player.addClip(AudioClip(uri: Uri.parse('file:///tmp/c.mp3')));
      await player.play();

      // A host with no audio output falls silent rather than failing the
      // turn, so every call has to be accepted and none of them can start
      // reporting progress that will never happen.
      expect(player.currentIndex, isNull);
      expect(player.processingState, AudioProcessingState.idle);
    });

    test('emits nothing, rather than a state that never advances', () async {
      final player = NullAudioPlayback();
      final states = <AudioPlaybackState>[];
      final indices = <int?>[];
      player.stateChanges.listen(states.add);
      player.currentIndexChanges.listen(indices.add);

      await player.setClips([AudioClip(uri: Uri.parse('file:///tmp/a.mp3'))]);
      await player.play();
      await Future<void>.delayed(Duration.zero);

      // A caller waiting for `completed` would hang if this synthesised a
      // start it never finishes; emitting nothing at all is the honest
      // answer, and callers already handle a session that never speaks.
      expect(states, isEmpty);
      expect(indices, isEmpty);
      await player.dispose();
    });

    test('the unbound host factory is the silent one', () {
      expect(AudioPlaybackPort.hostFactory(), isA<NullAudioPlayback>());
    });
  });

  group('NullUiRequestPort', () {
    test('declines confirmations and cancels prompts', () async {
      const port = NullUiRequestPort();

      // A tool approval with nobody watching must be a no, never a yes.
      expect(await port.confirm(title: 'Run tool?'), isFalse);
      expect(await port.promptForText(title: 'Value'), isNull);
      expect(() => port.notify(UiNoticeLevel.info, 'hi'), returnsNormally);
    });

    test(
      'is what an unbound host gets, and a bound port replaces it',
      () async {
        final unbound = ProviderContainer();
        addTearDown(unbound.dispose);
        expect(unbound.read(uiRequestPortProvider), isA<NullUiRequestPort>());

        final bound = ProviderContainer(
          overrides: [
            uiRequestPortProvider.overrideWithValue(_ApprovingUiRequests()),
          ],
        );
        addTearDown(bound.dispose);
        expect(
          await bound.read(uiRequestPortProvider).confirm(title: 'Run tool?'),
          isTrue,
        );
      },
    );
  });

  group('NullWakelock', () {
    test('is the unbound host default and accepts both toggles', () async {
      expect(WakelockPort.hostDefault, isA<NullWakelock>());
      await const NullWakelock().toggle(enable: true);
      await const NullWakelock().toggle(enable: false);
    });
  });

  group('NullLocationPort', () {
    test('is the unbound host default', () {
      expect(LocationPort.hostDefault, isA<NullLocationPort>());
    });

    test('reports services off and no fix, so lookups fail cleanly', () async {
      const port = NullLocationPort();
      expect(await port.isLocationServiceEnabled(), isFalse);
      expect(await port.checkPermission(), LocationPermissionStatus.denied);
      expect(await port.requestPermission(), LocationPermissionStatus.denied);
      await expectLater(port.currentPosition(), throwsStateError);
    });

    test('a LocationService on it resolves to a failure', () async {
      final result = await const LocationService(port: NullLocationPort())
          .resolveCurrentLocation();
      expect(result.hasLocation, isFalse);
      expect(result.failureReason, UserLocationFailureReason.servicesDisabled);
    });
  });
}

class _ApprovingUiRequests implements UiRequestPort {
  @override
  Future<bool> confirm({
    required String title,
    String message = '',
    String? confirmLabel,
    String? cancelLabel,
  }) async => true;

  @override
  Future<String?> promptForText({
    required String title,
    String message = '',
    String? placeholder,
    String? initialValue,
    UiTextInputType inputType = UiTextInputType.text,
    List<UiSelectOption> options = const [],
    String? confirmLabel,
    String? cancelLabel,
  }) async => initialValue;

  @override
  void notify(UiNoticeLevel level, String message) {}
}
