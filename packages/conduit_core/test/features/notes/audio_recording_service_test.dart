import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/notes/services/audio_recording_service.dart';
import 'package:conduit_core/voice/recorder_ownership.dart';
import 'package:test/test.dart';

void main() {
  group('AudioRecordingService', () {
    test(
      'a cancellation during setup cannot start the microphone later',
      () async {
        final events = <String>[];
        final ownership = RecorderOwnership();
        final enteredDirectory = Completer<void>();
        final directory = await _createTempDir();
        final directoryRead = Completer<Directory>();
        final service = AudioRecordingService(
          recorder: _FakeNoteAudioRecorder(events: events),
          ownership: ownership,
          temporaryDirectoryProvider: () {
            enteredDirectory.complete();
            return directoryRead.future;
          },
        );
        final starting = service.startRecording();
        // A failed check below must not leave the start, and so the
        // disposal that joins it, waiting on the directory for ever.
        addTearDown(() async {
          if (!directoryRead.isCompleted) directoryRead.complete(directory);
          await starting.then((_) {}, onError: (_) {});
          await service.dispose();
          await _deleteTempDir(directory);
        });
        expect(ownership.acquire(RecorderUse.call, Object()), isFalse);
        // Past the permission check: only the one after the directory read
        // can stop the start now.
        await enteredDirectory.future;
        final cancelled = service.cancelRecording();
        directoryRead.complete(directory);
        await expectLater(starting, throwsStateError);
        await cancelled;
        expect(ownership.use, isNull);
        expect(events, isEmpty);
      },
    );

    test('a cancellation during the native start stops the recorder and '
        'reports no start', () async {
      final directory = await _createTempDir();
      final ownership = RecorderOwnership();
      final events = <String>[];
      final startGate = Completer<void>();
      final recorder = _FakeNoteAudioRecorder(
        events: events,
        startGate: startGate.future,
      );
      final service = AudioRecordingService(
        recorder: recorder,
        ownership: ownership,
        temporaryDirectoryProvider: () async => directory,
      );
      addTearDown(() async {
        if (!startGate.isCompleted) startGate.complete();
        await service.dispose();
        await _deleteTempDir(directory);
      });
      final starting = service.startRecording();
      await recorder.startEntered.future;

      final cancelled = service.cancelRecording();
      startGate.complete();

      await expectLater(starting, throwsStateError);
      await cancelled;
      expect(events, ['recorder-start', 'recorder-stop']);
      expect(ownership.use, isNull);
      expect(File(recorder.startedPath!).existsSync(), isFalse);
    });

    test(
      'a failed attachment retries the same file after freeing the recorder',
      () async {
        final directory = await _createTempDir();
        final ownership = RecorderOwnership();
        final events = <String>[];
        final service = AudioRecordingService(
          recorder: _FakeNoteAudioRecorder(events: events),
          ownership: ownership,
          temporaryDirectoryProvider: () async => directory,
        );
        final handoff = NoteRecordingHandoff(service);
        final saved = Completer<bool>();
        addTearDown(() async {
          if (!saved.isCompleted) saved.complete(false);
          await handoff.dispose();
          await _deleteTempDir(directory);
        });
        final path = await service.startRecording();
        final first = handoff.confirm((file) {
          expect(ownership.use, isNull);
          expect(file.path, path);
          return saved.future;
        });
        expect(handoff.confirm((_) => fail('Duplicate stage')), same(first));
        saved.complete(false);
        expect(await first, isFalse);
        expect(handoff.canConfirm, isTrue);
        // The retry stages the original recording, still on disk.
        expect(
          await handoff.confirm(
            (file) async => file.path == path && (await file.length()) == 2048,
          ),
          isTrue,
        );
        expect(handoff.canConfirm, isFalse);
        expect(events, ['recorder-start', 'recorder-stop']);
      },
    );

    test('a stage that fails after the store moved the file offers no '
        'Confirm for it', () async {
      final directory = await _createTempDir();
      final service = AudioRecordingService(
        recorder: _FakeNoteAudioRecorder(events: <String>[]),
        ownership: RecorderOwnership(),
        temporaryDirectoryProvider: () async => directory,
      );
      final handoff = NoteRecordingHandoff(service);
      addTearDown(() async {
        await handoff.dispose();
        await _deleteTempDir(directory);
      });
      final path = await service.startRecording();

      // The store moved the recording into its own folder, then could
      // neither finish nor put it back: its journal keeps it for recovery.
      await expectLater(
        handoff.confirm((file) async {
          await file.rename('${directory.path}/journaled.m4a');
          throw const FileSystemException('restore failed');
        }),
        throwsA(isA<FileSystemException>()),
      );

      expect(File(path).existsSync(), isFalse);
      expect(handoff.canConfirm, isFalse);
    });

    test(
      'a cancellation owns the one native stop that Confirm and disposal join',
      () async {
        final directory = await _createTempDir();
        final ownership = RecorderOwnership();
        final events = <String>[];
        final stopGate = Completer<void>();
        final recorder = _FakeNoteAudioRecorder(
          events: events,
          stopGate: stopGate.future,
        );
        final service = AudioRecordingService(
          recorder: recorder,
          ownership: ownership,
          temporaryDirectoryProvider: () async => directory,
        );
        final handoff = NoteRecordingHandoff(service);
        addTearDown(() async {
          if (!stopGate.isCompleted) stopGate.complete();
          await handoff.dispose();
          await _deleteTempDir(directory);
        });
        final path = await service.startRecording();

        final cancelled = handoff.cancel();
        await recorder.stopEntered.future;
        expect(handoff.canConfirm, isFalse);
        expect(
          await handoff.confirm((_) => fail('Staged a cancelled recording')),
          isFalse,
        );
        final stopped = service.stopRecording();
        final disposed = handoff.dispose();
        expect(events, ['recorder-start', 'recorder-stop']);
        expect(ownership.use, RecorderUse.note);

        stopGate.complete();
        await cancelled;
        expect(await stopped, isNull);
        await disposed;
        expect(events, ['recorder-start', 'recorder-stop']);
        expect(ownership.use, isNull);
        expect(File(path).existsSync(), isFalse);
      },
    );

    for (final staged in [false, true]) {
      test(
        'a cancellation during Confirm\'s stage waits for it, then '
        '${staged ? "leaves the staged file to the attachment store" : "discards the file the stage left"}',
        () async {
          final directory = await _createTempDir();
          final events = <String>[];
          final service = AudioRecordingService(
            recorder: _FakeNoteAudioRecorder(events: events),
            ownership: RecorderOwnership(),
            temporaryDirectoryProvider: () async => directory,
          );
          final handoff = NoteRecordingHandoff(service);
          final stage = Completer<bool>();
          addTearDown(() async {
            if (!stage.isCompleted) stage.complete(false);
            await handoff.dispose();
            await _deleteTempDir(directory);
          });
          final path = await service.startRecording();
          final staging = Completer<void>();
          final confirmed = handoff.confirm((_) {
            staging.complete();
            return stage.future;
          });
          await staging.future;
          final cancelling = handoff.cancel();
          stage.complete(staged);
          check(await confirmed).equals(staged);
          await cancelling;
          check(handoff.canConfirm).isFalse();
          check(File(path).existsSync()).equals(staged);
          check(events).deepEquals(['recorder-start', 'recorder-stop']);
        },
      );
    }

    test('disposing mid-recording when the native stop fails still releases '
        'the recorder, and reports nothing to the disposer', () async {
      final directory = await _createTempDir();
      addTearDown(() => _deleteTempDir(directory));
      final events = <String>[];
      final ownership = RecorderOwnership();
      final recorder = _FakeNoteAudioRecorder(
        events: events,
        stopError: StateError('native stop failed'),
      );
      final service = AudioRecordingService(
        recorder: recorder,
        ownership: ownership,
        temporaryDirectoryProvider: () async => directory,
      );
      final handoff = NoteRecordingHandoff(service);
      await service.startRecording();
      await handoff.dispose();
      check(events).deepEquals(['recorder-start', 'recorder-stop']);
      check(ownership.use).isNull();
      check(recorder.disposeCalls).equals(1);
    });

    test('a cancellation during Confirm\'s native stop discards the recording without staging', () async {
      final directory = await _createTempDir();
      final ownership = RecorderOwnership();
      final events = <String>[];
      final stopGate = Completer<void>();
      final recorder = _FakeNoteAudioRecorder(
        events: events,
        stopGate: stopGate.future,
      );
      final service = AudioRecordingService(
        recorder: recorder,
        ownership: ownership,
        temporaryDirectoryProvider: () async => directory,
      );
      final handoff = NoteRecordingHandoff(service);
      addTearDown(() async {
        if (!stopGate.isCompleted) stopGate.complete();
        await handoff.dispose();
        await _deleteTempDir(directory);
      });
      final path = await service.startRecording();
      var staged = false;
      final confirmed = handoff.confirm((_) async {
        staged = true;
        return true;
      });
      await recorder.stopEntered.future;
      final cancelling = handoff.cancel();
      stopGate.complete();
      check(await confirmed).isFalse();
      await cancelling;
      check(staged).isFalse();
      check(File(path).existsSync()).isFalse();
      check(handoff.canConfirm).isFalse();
      check(ownership.use).isNull();
      check(events).deepEquals(['recorder-start', 'recorder-stop']);
    });

    test('a cancellation during a stop discards the stopped file', () async {
      final directory = await _createTempDir();
      final ownership = RecorderOwnership();
      final stopGate = Completer<void>();
      final service = AudioRecordingService(
        recorder: _FakeNoteAudioRecorder(
          events: <String>[],
          stopGate: stopGate.future,
        ),
        ownership: ownership,
        temporaryDirectoryProvider: () async => directory,
      );
      addTearDown(() async {
        if (!stopGate.isCompleted) stopGate.complete();
        await service.dispose();
        await _deleteTempDir(directory);
      });
      final path = await service.startRecording();

      final stopped = service.stopRecording();
      final cancelled = service.cancelRecording();
      stopGate.complete();

      expect(await stopped, isNull);
      await cancelled;
      expect(File(path).existsSync(), isFalse);
      expect(ownership.use, isNull);
    });

    test('starts microphone background lease before recorder', () async {
      final tempDir = await _createTempDir();
      final events = <String>[];
      final recorder = _FakeNoteAudioRecorder(events: events);
      final background = _FakeBackgroundCoordinator(events: events);
      final service = AudioRecordingService(
        recorder: recorder,
        backgroundCoordinator: background,
        temporaryDirectoryProvider: () async => tempDir,
      );

      addTearDown(() async {
        await service.dispose();
        await _deleteTempDir(tempDir);
      });

      final path = await service.startRecording();

      check(events).deepEquals(<String>['lease-start', 'recorder-start']);
      check(path).endsWith('.m4a');
      check(path).contains('note_recording_');
      check(background.startCalls).equals(1);
      check(service.isRecording).isTrue();
    });

    test('takes the file extension from the recorder', () async {
      final tempDir = await _createTempDir();
      final service = AudioRecordingService(
        recorder: _FakeNoteAudioRecorder(events: <String>[], extension: 'wav'),
        temporaryDirectoryProvider: () async => tempDir,
      );
      addTearDown(() async {
        await service.dispose();
        await _deleteTempDir(tempDir);
      });

      check(await service.startRecording()).endsWith('.wav');
    });

    test('stopRecording returns file and releases background lease', () async {
      final tempDir = await _createTempDir();
      final events = <String>[];
      final recorder = _FakeNoteAudioRecorder(events: events);
      final background = _FakeBackgroundCoordinator(events: events);
      final service = AudioRecordingService(
        recorder: recorder,
        backgroundCoordinator: background,
        temporaryDirectoryProvider: () async => tempDir,
      );

      addTearDown(() async {
        await service.dispose();
        await _deleteTempDir(tempDir);
      });

      await service.startRecording();
      final file = await service.stopRecording();

      check(file).isNotNull();
      check(await file!.length()).equals(recorder.bytesWrittenOnStop);
      check(events).deepEquals(<String>[
        'lease-start',
        'recorder-start',
        'recorder-stop',
        'lease-stop',
      ]);
      check(background.stopCalls).equals(1);
      check(service.isRecording).isFalse();
    });

    test(
      'cancelRecording stops recorder, releases lease, and deletes temp file',
      () async {
        final tempDir = await _createTempDir();
        final events = <String>[];
        final recorder = _FakeNoteAudioRecorder(events: events);
        final background = _FakeBackgroundCoordinator(events: events);
        final service = AudioRecordingService(
          recorder: recorder,
          backgroundCoordinator: background,
          temporaryDirectoryProvider: () async => tempDir,
        );

        addTearDown(() async {
          await service.dispose();
          await _deleteTempDir(tempDir);
        });

        final path = await service.startRecording();
        await service.cancelRecording();

        check(await File(path).exists()).isFalse();
        check(events).deepEquals(<String>[
          'lease-start',
          'recorder-start',
          'recorder-stop',
          'lease-stop',
        ]);
        check(background.stopCalls).equals(1);
        check(service.isRecording).isFalse();
      },
    );

    test('releases background lease if recorder start fails', () async {
      final tempDir = await _createTempDir();
      final events = <String>[];
      final recorder = _FakeNoteAudioRecorder(
        events: events,
        startError: Exception('recorder failed'),
      );
      final background = _FakeBackgroundCoordinator(events: events);
      final service = AudioRecordingService(
        recorder: recorder,
        backgroundCoordinator: background,
        temporaryDirectoryProvider: () async => tempDir,
      );

      addTearDown(() async {
        await service.dispose();
        await _deleteTempDir(tempDir);
      });

      await check(service.startRecording()).throws<Exception>();

      check(events)
          .deepEquals(<String>['lease-start', 'recorder-start', 'lease-stop']);
      check(background.stopCalls).equals(1);
      check(service.isRecording).isFalse();
    });

    test(
      'releases background lease and deletes invalid tiny recordings',
      () async {
        final tempDir = await _createTempDir();
        final events = <String>[];
        final recorder = _FakeNoteAudioRecorder(
          events: events,
          bytesWrittenOnStop: 10,
        );
        final background = _FakeBackgroundCoordinator(events: events);
        final service = AudioRecordingService(
          recorder: recorder,
          backgroundCoordinator: background,
          temporaryDirectoryProvider: () async => tempDir,
        );

        addTearDown(() async {
          await service.dispose();
          await _deleteTempDir(tempDir);
        });

        final path = await service.startRecording();

        await check(service.stopRecording()).throws<AudioRecordingException>();

        check(await File(path).exists()).isFalse();
        check(events).deepEquals(<String>[
          'lease-start',
          'recorder-start',
          'recorder-stop',
          'lease-stop',
        ]);
        check(background.stopCalls).equals(1);
        check(service.isRecording).isFalse();
      },
    );

    test(
      'does not start background lease without microphone permission',
      () async {
        final tempDir = await _createTempDir();
        final events = <String>[];
        final recorder = _FakeNoteAudioRecorder(
          events: events,
          hasPermissionResult: false,
        );
        final background = _FakeBackgroundCoordinator(events: events);
        final service = AudioRecordingService(
          recorder: recorder,
          backgroundCoordinator: background,
          temporaryDirectoryProvider: () async => tempDir,
        );

        addTearDown(() async {
          await service.dispose();
          await _deleteTempDir(tempDir);
        });

        await check(service.startRecording()).throws<Exception>();

        check(events).isEmpty();
        check(background.startCalls).equals(0);
        check(service.isRecording).isFalse();
      },
    );

    test('reports the elapsed duration while recording', () async {
      final tempDir = await _createTempDir();
      final service = AudioRecordingService(
        recorder: _FakeNoteAudioRecorder(events: <String>[]),
        temporaryDirectoryProvider: () async => tempDir,
      );
      addTearDown(() async {
        await service.dispose();
        await _deleteTempDir(tempDir);
      });

      await service.startRecording();
      final first = await service.durationStream.first.timeout(
        const Duration(seconds: 2),
      );
      check(first).isGreaterOrEqual(Duration.zero);
      check(service.currentDuration).isGreaterThan(Duration.zero);
    });
  });

  group('noteRecordingFileName', () {
    test('keeps the recorded extension', () {
      final now = DateTime.fromMillisecondsSinceEpoch(1700000000000);
      check(noteRecordingFileName('/tmp/x/note_recording_1.wav', now: now))
          .equals('recording_1700000000000.wav');
      check(noteRecordingFileName('/tmp/x/note_recording_1.M4A', now: now))
          .equals('recording_1700000000000.m4a');
    });

    test('defaults to m4a when the path has no extension', () {
      final now = DateTime.fromMillisecondsSinceEpoch(1700000000000);
      check(noteRecordingFileName('/tmp/dir.with.dots/recording', now: now))
          .equals('recording_1700000000000.m4a');
    });
  });
}

Future<Directory> _createTempDir() {
  return Directory.systemTemp.createTemp('conduit_audio_recording_test_');
}

Future<void> _deleteTempDir(Directory dir) async {
  if (await dir.exists()) {
    await dir.delete(recursive: true);
  }
}

class _FakeNoteAudioRecorder implements NoteAudioRecorder {
  _FakeNoteAudioRecorder({
    required this.events,
    this.hasPermissionResult = true,
    this.startError,
    this.bytesWrittenOnStop = 2048,
    this.startGate,
    this.stopGate,
    this.stopError,
    String extension = 'm4a',
  }) : fileExtension = extension;

  final List<String> events;
  final bool hasPermissionResult;
  final Object? startError;
  final int bytesWrittenOnStop;
  final Future<void>? startGate;
  final Future<void>? stopGate;
  final Object? stopError;

  /// Complete once the native start, and the native stop, have been asked.
  final Completer<void> startEntered = Completer<void>();
  final Completer<void> stopEntered = Completer<void>();

  @override
  final String fileExtension;

  String? startedPath;
  int disposeCalls = 0;

  @override
  Future<bool> hasPermission() async => hasPermissionResult;

  @override
  Future<void> start(String path) async {
    events.add('recorder-start');
    startedPath = path;
    if (!startEntered.isCompleted) startEntered.complete();
    await startGate;
    final error = startError;
    if (error != null) {
      throw error;
    }
  }

  @override
  Future<String?> stop() async {
    events.add('recorder-stop');
    if (!stopEntered.isCompleted) stopEntered.complete();
    await stopGate;
    if (stopError case final error?) throw error;
    final path = startedPath;
    if (path == null) return null;

    await File(path).writeAsBytes(List<int>.filled(bytesWrittenOnStop, 1));
    return path;
  }

  @override
  Stream<double> amplitudeChanges(Duration interval) =>
      const Stream<double>.empty();

  @override
  Future<void> dispose() async {
    disposeCalls += 1;
  }
}

class _FakeBackgroundCoordinator
    implements AudioRecordingBackgroundCoordinator {
  _FakeBackgroundCoordinator({required this.events});

  final List<String> events;
  int startCalls = 0;
  int stopCalls = 0;

  @override
  Future<bool> startMicrophoneLease() async {
    events.add('lease-start');
    startCalls += 1;
    return true;
  }

  @override
  Future<void> stopMicrophoneLease() async {
    events.add('lease-stop');
    stopCalls += 1;
  }
}
