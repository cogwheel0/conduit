import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:conduit_core/features/chat/composer/composer_recording_session.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_context.dart';
import 'package:conduit_core/features/chat/server_speech/server_speech.dart';
import 'package:conduit_core/features/notes/services/audio_recording_service.dart';
import 'package:conduit_core/voice/capture_ports.dart';
import 'package:conduit_core/voice/recorder_ownership.dart';
import 'package:conduit_core/voice/voice_capture.dart';
import 'package:conduit_core/voice/voice_events.dart';
import 'package:conduit_core/voice/voice_routing.dart';
import 'package:mocktail/mocktail.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

typedef _Row = Map<String, dynamic>;

class _Speech extends Fake implements NativeSpeechPort {
  Object? startError;
  final events = StreamController<NativeSttEvent>.broadcast();
  bool available = true;

  @override
  bool get isSupportedPlatform => true;
  @override
  Future<NativeSttAvailability> checkAvailability({
    String? localeId,
    bool allowOnlineFallback = false,
  }) async => NativeSttAvailability(available: available);
  @override
  Future<NativeSttLocales> getLocales({String? deviceLocaleId}) async =>
      const NativeSttLocales(locales: []);
  @override
  Future<Stream<NativeSttEvent>> startListening({
    String? localeId,
    bool preserveAudioSession = false,
    bool emitPartialResults = true,
    bool accumulateResults = true,
    bool allowOnlineFallback = false,
    bool emitAudio = false,
  }) async {
    if (startError case final error?) throw error;
    return events.stream;
  }
  @override
  Future<void> stopListening() async {}
}

class _ServerSpeech extends Fake implements ServerSpeechProvider {
  @override
  bool get canTranscribe => true;
}

class _Capture extends VoiceCapture {
  _Capture(Ref ref) : this._(ref, _Speech(), server: true);
  _Capture.noServer(Ref ref) : this._(ref, _Speech(), server: false);
  _Capture._(Ref ref, this.speech, {required bool server})
    : super(
        ref: ref,
        nativeStt: speech,
        serverSpeech: () => server ? _ServerSpeech() : null,
        vadHandlerFactory: () => fail('unexpected server capture'),
      );
  final _Speech speech;
  final requested = Completer<void>();
  Future<bool>? permission;

  @override
  PhoneVoiceHost get host => PhoneVoiceHost.android;
  @override
  bool get isSimulator => false;
  @override
  String get deviceLocaleTag => 'en';
  @override
  bool isDisposedRecorderError(Object error) => false;
  @override
  void onCaptureStarted() {}
  @override
  void onTranscribing(bool value) {}
  @override
  Future<bool> checkPermissions() {
    if (!requested.isCompleted) requested.complete();
    return permission ?? Future.value(true);
  }
}

void main() {
  final fixture = jsonDecode(
    File('test/fixtures/voice_capture.json').readAsStringSync(),
  ) as _Row;
  Iterable<_Row> rows(String key) => (fixture[key] as List).cast<_Row>();

  test(
    'cancelling during permission cannot restart over a later call',
    () async {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final ownership = container.read(recorderOwnershipProvider);
      final capture = container.read(Provider(_Capture.new));
      addTearDown(capture.dispose);
      final grant = Completer<bool>();
      capture.permission = grant.future;
      final sink = VoiceInputRecording(add: (_) {}, close: () async {});
      final starting = capture.beginComposer(sink);
      await capture.requested.future;
      expect(ownership.use, RecorderUse.composer);
      expect(ownership.acquire(RecorderUse.note, Object()), isFalse);
      await expectLater(
        capture.beginListeningEvents(),
        throwsA(isA<RecorderBusy>()),
      );
      await capture.endComposer(sink, cancel: true);
      final call = Object();
      expect(ownership.acquire(RecorderUse.call, call), isTrue);
      grant.complete(true);
      expect(await (await starting).isEmpty, isTrue);
      await capture.beginListeningEvents();
      await capture.endComposer(sink);
      expect(capture.isListening, isTrue);
      await capture.stopListening();
      expect(ownership.owns(call), isTrue);
      ownership.release(call);
      await capture.beginListening();
      expect(ownership.use, RecorderUse.dictation);
      await expectLater(
        capture.beginComposer(sink),
        throwsA(isA<RecorderBusy>()),
      );
      await capture.stopListening();
      expect(ownership.use, isNull);
    },
  );

  test('a recognizer refused as it starts says so to whoever listens to what '
      'it returned, and leaves nothing running', () async {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final capture = container.read(Provider(_Capture.new));
    addTearDown(capture.dispose);
    final refused = StateError('Speech recognition permission was not granted');
    capture.speech.startError = refused;

    await expectLater(
      await capture.beginListening(),
      emitsInOrder([emitsError(refused), emitsDone]),
    );
    expect(capture.isListening, isFalse);
    expect(container.read(recorderOwnershipProvider).use, isNull);
    capture.speech.startError = null;
    await capture.beginListening();
    expect(capture.isListening, isTrue);
  });

  test('a call is told which turns ended only on a still caption', () async {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final capture = container.read(Provider(_Capture.new));
    addTearDown(capture.dispose);
    final heard = <(String, bool)>[];
    (await capture.beginListeningEvents()).listen(
      (event) => heard.add((event.text, event.stillCaption)),
    );
    for (final still in [true, false]) {
      capture.speech.events.add(
        NativeSttEvent.fromMap({
          'type': 'result',
          'text': 'two blue kites',
          'final': true,
          'stillCaption': still,
        }),
      );
    }
    await pumpEventQueue();
    expect(heard, [('two blue kites', true), ('two blue kites', false)]);
  });

  for (final unavailable in [false, true]) {
    test('a call or a dictation whose recognizer '
        '${unavailable ? 'is missing' : 'is refused as it starts'} is told so, '
        'not that nothing was heard', () async {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final capture = container.read(Provider(_Capture.new));
      addTearDown(capture.dispose);
      final refused = StateError('Speech recognition was not granted');
      capture.speech
        ..available = !unavailable
        ..startError = refused;
      final reason = unavailable
          ? isA<VoiceInputUnavailableException>()
          : same(refused);

      await expectLater(capture.beginListeningEvents(), throwsA(reason));
      await expectLater(
        await capture.beginListening(),
        emitsInOrder([emitsError(reason), emitsDone]),
      );
      expect(capture.isListening, isFalse);
      expect(container.read(recorderOwnershipProvider).use, isNull);
    });
  }

  test('a recognizer that iOS cannot offer at the moment makes voice input '
      'unavailable; any other native refusal stays as it is', () async {
    for (final (code, reason) in [
      ('IOS_SPEECH_UNAVAILABLE', isA<VoiceInputUnavailableException>()),
      (null, isA<NativeSttException>()),
    ]) {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final capture = container.read(Provider(_Capture.new));
      addTearDown(capture.dispose);
      capture.speech.startError = NativeSttException('Refused', code: code);

      await expectLater(capture.beginListeningEvents(), throwsA(reason));
      await expectLater(
        await capture.beginListening(),
        emitsInOrder([emitsError(reason), emitsDone]),
      );
    }
  });

  test('a start that is cancelled does not throw why an earlier one failed, '
      'and one that failed itself still does', () async {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final capture = container.read(Provider(_Capture.new));
    addTearDown(capture.dispose);
    final refused = StateError('Speech recognition was not granted');
    capture.speech.startError = refused;
    await expectLater(capture.beginListeningEvents(), throwsA(same(refused)));

    final grant = Completer<bool>();
    capture.permission = grant.future;
    final starting = capture.beginListeningEvents();
    await pumpEventQueue();
    await capture.stopListening();
    grant.complete(true);
    await starting;

    await expectLater(capture.beginListeningEvents(), throwsA(same(refused)));
  });

  test('a listen refused the microphone names it', () async {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final capture = container.read(Provider(_Capture.new));
    addTearDown(capture.dispose);
    capture.permission = Future.value(false);

    await expectLater(
      capture.beginListeningEvents(),
      throwsA(isA<VoiceInputMicrophoneRefusedException>()),
    );
  });

  for (final (:code, :heard, :server, :failed) in const [
    (code: 'ANDROID_SPEECH_5', heard: null, server: true, failed: true),
    (code: 'MLKIT_ERROR_8', heard: null, server: true, failed: true),
    // It works, so something else went wrong.
    (code: 'ANDROID_SPEECH_5', heard: 'two', server: true, failed: false),
    (code: 'ANDROID_SPEECH_5', heard: null, server: false, failed: true),
    // A refused permission has words of its own.
    (code: 'ANDROID_SPEECH_9', heard: null, server: true, failed: false),
    // iOS reports silence this way too.
    (code: 'SFSPEECH_ERROR', heard: null, server: true, failed: false),
  ]) {
    test('$code ${heard == null ? 'before any words' : 'after words'}, '
        '${server ? 'with' : 'without'} a server that takes speech, '
        '${failed ? 'means' : 'does not mean'} this device\'s recognizer does '
        'not work', () async {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final capture = container.read(
        Provider(server ? _Capture.new : _Capture.noServer),
      );
      addTearDown(capture.dispose);
      final errors = <Object>[];
      (await capture.beginListeningEvents()).listen(
        (_) {},
        onError: errors.add,
      );
      if (heard != null) {
        capture.speech.events.add(NativeSttEvent(type: 'result', text: heard));
      }
      capture.speech.events.add(NativeSttEvent(type: 'error', code: code));
      await pumpEventQueue();
      expect(
        errors.single,
        failed
            ? isA<VoiceInputDeviceFailedException>().having(
                (error) => error.serverTakesSpeech,
                'serverTakesSpeech',
                server,
              )
            : isA<NativeSttException>(),
      );
    });
  }

  test(
    'cancel rolls back its own draft write and preserves later edits',
    () async {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final voice = container.read(Provider(_Capture.new));
      addTearDown(voice.dispose);
      for (final row in rows('draftCancellation')) {
        var draft = row['base'] as String;
        final run = ComposerDictation(
          origin: ephemeralComposerDraftContext(
            scope: 'draft',
            chatId: 'new',
            session: Object(),
          ),
          base: draft,
          baseText: draft,
          apply: (_, expected, next) async {
            if (draft != expected) return false;
            draft = next;
            return true;
          },
        );
        await run.write(row['transcript'] as String, (text) => text);
        expect(draft, row['written']);
        if (row['edit'] case final String edit) draft = edit;
        final first = run.cancel(voice);
        // A repeated Cancel settles only once the first one's rollback has.
        await run.cancel(voice);
        expect(draft, row['afterCancel']);
        await first;
        await run.write('late', (text) => text);
        expect(draft, row['afterCancel']);
      }
    },
  );

  test('only the owner can release or resume its recorder', () {
    final recorder = RecorderOwnership();
    final owners = <String, Object>{};
    for (final row in rows('ownership')) {
      final owner = owners.putIfAbsent(row['owner'] as String, Object.new);
      if (row['release'] == true) {
        recorder.release(owner);
      } else {
        final use = RecorderUse.values.byName(row['acquire'] as String);
        expect(recorder.acquire(use, owner), row['accepted']);
      }
      expect(recorder.use?.name, row['held']);
    }
  });

  test('keep discard-only server capture or detach supported native input', () {
    for (final row in rows('responseWait')) {
      expect(
        responseCapture(
          serverHeld: row['serverHeld'] as bool,
          nativeDetached: row['nativeDetached'] as bool,
          nativeActive: row['nativeActive'] as bool,
          supportsHandoff: row['supported'] as bool,
        ).name,
        row['action'],
      );
    }
  });

  test('cancel, empty audio and missing consumers prevent upload', () {
    for (final row in rows('transcribe')) {
      expect(
        transcribeCapture(
          cancelled: row['cancelled'] as bool,
          hasSamples: row['samples'] as bool,
          hasTextConsumer: row['text'] as bool,
          hasTranscriptEventConsumer: row['events'] as bool,
        ),
        row['upload'],
      );
    }
  });

  test('temporary drafts only need PCM for a recording activity', () {
    for (final row in rows('composer')) {
      expect(
        captureComposerAudio(
          temporary: row['temporary'] as bool,
          activityNeedsAudio: row['activityNeedsAudio'] as bool,
        ),
        row['capture'],
      );
    }
  });

  test('stopped files stay available until staged or explicitly discarded', () {
    for (final row in rows('note')) {
      expect(
        noteRecordingAction(
          recording: row['recording'] as bool,
          hasFile: row['file'] as bool,
          staging: row['staging'] as bool,
          cancel: row['cancel'] as bool,
        ).name,
        row['action'],
      );
    }
  });
}
