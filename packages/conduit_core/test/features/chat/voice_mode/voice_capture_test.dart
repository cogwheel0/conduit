import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:conduit_core/features/chat/composer/composer_recording_session.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_context.dart';
import 'package:conduit_core/features/chat/server_speech/server_speech.dart';
import 'package:conduit_core/features/notes/services/audio_recording_service.dart';
import 'package:conduit_core/models/backend_config.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/ports/audio_capture_port.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/settings_service.dart'
    show SttPreference;
import 'package:conduit_core/voice/capture_ports.dart';
import 'package:conduit_core/voice/recorder_ownership.dart';
import 'package:conduit_core/voice/voice_capture.dart';
import 'package:conduit_core/voice/voice_events.dart';
import 'package:conduit_core/voice/voice_routing.dart';
import 'package:mocktail/mocktail.dart';
import 'package:fake_async/fake_async.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';
import '../../../support/on_fake_time.dart';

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
    starts++;
    if (startError case final error?) throw error;
    final gate = startGate;
    if (gate != null) {
      _waiting = gate;
      await gate.future;
      _waiting = null;
    }
    return events.stream;
  }
  Completer<void>? _waiting;
  int stops = 0;
  int starts = 0;
  Completer<void>? startGate;
  Completer<void>? stopGate;
  Completer<void>? detachGate;
  @override
  Future<void> stopListening() async {
    stops++;
    // As the phone's: a start that is still waiting is refused.
    if (_waiting case final waiting? when !waiting.isCompleted) {
      waiting.completeError(const NativeSttException('Stopped as it started'));
    }
    await stopGate?.future;
  }

  @override
  Future<void> detachListeningEvents() async => detachGate?.future;
}

class _ServerSpeech extends Fake implements ServerSpeechProvider {
  _ServerSpeech(this.source, {this.canTranscribe = true});

  @override
  final ServerSpeechSource source;
  @override
  final bool canTranscribe;

  /// What the server hears, one for each request; a test completes them.
  final heard = <Completer<String>>[];

  /// The bytes of each recording it was sent.
  final sizes = <int>[];
  @override
  dynamic noSuchMethod(Invocation invocation) {
    if (invocation.memberName != #transcribe) {
      return super.noSuchMethod(invocation);
    }
    for (final argument in [
      ...invocation.positionalArguments,
      ...invocation.namedArguments.values,
    ]) {
      if (argument is Uint8List) sizes.add(argument.length);
    }
    heard.add(Completer<String>());
    return heard.last.future;
  }
}

class _Config extends BackendConfigNotifier {
  _Config(this._config);

  final BackendConfig? _config;

  @override
  Future<BackendConfig?> build() async => _config;
}

class _Capture extends VoiceCapture {
  _Capture(Ref ref) : this._(ref, _Speech(), server: () => true);
  _Capture.server(
    Ref ref,
    bool Function() server, [
    ServerSpeechSource source = ServerSpeechSource.direct,
  ]) : this._(ref, _Speech(), server: server, source: source);
  _Capture.recording(Ref ref, _Recorder recorder)
    : this._(ref, _Speech(), server: () => true, recorder: recorder);
  _Capture.hearing(Ref ref, _Vad vad, _ServerSpeech server)
    : this._(
        ref,
        _Speech(),
        server: () => true,
        recorder: _Recorder()..started.complete(),
        vad: vad,
        serverSpeech: server,
      );
  _Capture._(
    Ref ref,
    this.speech, {
    required bool Function() server,
    ServerSpeechSource source = ServerSpeechSource.direct,
    _Recorder? recorder,
    _Vad? vad,
    _ServerSpeech? serverSpeech,
  })
    : super(
        ref: ref,
        nativeStt: speech,
        serverSpeech: () =>
            server() ? serverSpeech ?? _ServerSpeech(source) : null,
        // Closing waits for it on the real clock.
        vadDisposeCooldown: Duration.zero,
        serverVadRecorderFactory: () => recorder ?? fail('no recorder'),
        vadHandlerFactory: () =>
            recorder == null
            ? fail('unexpected server capture')
            : vad ?? _Vad(),
      );
  final _Speech speech;
  final requested = Completer<void>();
  Future<bool>? permission;

  @override
  PhoneVoiceHost host = PhoneVoiceHost.android;
  @override
  bool get isSimulator => false;
  @override
  String get deviceLocaleTag => 'en';
  @override
  bool isDisposedRecorderError(Object error) => error == _recorderDisposed;
  var vibrations = 0;
  @override
  void onCaptureStarted() => vibrations++;
  @override
  void onTranscribing(bool value) {}
  @override
  Future<bool> checkPermissions() {
    if (!requested.isCompleted) requested.complete();
    return permission ?? Future.value(true);
  }
}

class _Vad extends Fake implements VoiceActivityPort {
  @override
  Stream<List<double>> get onSpeechEnd => speech.stream;
  final speech = StreamController<List<double>>.broadcast(sync: true);

  /// Speech still going on, which a stop hands over.
  List<double>? unfinished;
  @override
  Stream<({double isSpeech, double notSpeech, List<double> frame})>
  get onFrameProcessed => frames.stream;
  final frames =
      StreamController<
        ({double isSpeech, double notSpeech, List<double> frame})
      >.broadcast();
  @override
  Stream<String> get onError => const Stream.empty();
  StreamSubscription<Uint8List>? _audio;
  @override
  dynamic noSuchMethod(Invocation invocation) {
    if (invocation.memberName != #startListening) {
      return super.noSuchMethod(invocation);
    }
    final audio = invocation.namedArguments[#audioStream] as Stream<Uint8List>;
    _audio = audio.listen((_) {});
    return Future<void>.value();
  }

  @override
  Future<void> stopListening() async {
    if (unfinished case final samples?) speech.add(samples);
    unfinished = null;
    await _audio?.cancel();
  }

  @override
  Future<void> dispose() async {}
}

const _recorderDisposed = 'The recorder is disposed';

/// Records once [started] completes, as one that waits for a headset.
class _Recorder extends NullAudioCapture {
  final started = Completer<void>();
  @override
  Future<bool> hasPermission() async => true;
  @override
  Future<Stream<Uint8List>> startStream(AudioCaptureConfig config) async {
    await started.future;
    return StreamController<Uint8List>().stream;
  }
}

/// What a listen reports when the device's recognizer fails with [code].
Future<Object> _nativeError(
  String code, {
  bool server = true,
  bool serverFoundLate = false,
  String? heard,
  ServerSpeechSource source = ServerSpeechSource.direct,
  BackendConfig? config,
}) async {
  final container = ProviderContainer(
    overrides: [
      backendConfigProvider.overrideWith(() => _Config(config)),
      activeServerProvider.overrideWith(
        (ref) async => const ServerConfig(
          id: 'harbour',
          name: 'Harbour',
          url: 'https://harbour.example',
        ),
      ),
    ],
  );
  addTearDown(container.dispose);
  await container.read(backendConfigProvider.future);
  await container.read(activeServerProvider.future);
  var serverFound = server && !serverFoundLate;
  final capture = container.read(
    Provider((ref) => _Capture.server(ref, () => serverFound, source)),
  );
  addTearDown(capture.dispose);
  if (serverFoundLate) capture.updatePreference(SttPreference.serverOnly);
  final errors = <Object>[];
  (await capture.beginListeningEvents()).listen((_) {}, onError: errors.add);
  serverFound = server;
  if (heard != null) {
    // Android's recognizers can clear their caption before they fail.
    for (final text in [heard, '']) {
      capture.speech.events.add(NativeSttEvent(type: 'result', text: text));
    }
  }
  capture.speech.events.add(NativeSttEvent(type: 'error', code: code));
  await pumpEventQueue();
  return errors.single;
}

const _loud = (isSpeech: 1.0, notSpeech: 0.0, frame: <double>[0.5]);

/// How a finger leaves the button after the limit: on it, beside it, or with
/// the page that shows it.
Future<void> _let(_Capture capture, StreamSubscription<Object?> words) async =>
    capture.listensThroughPauses = false;
Future<void> _cancel(
  _Capture capture,
  StreamSubscription<Object?> words,
) async {
  unawaited(capture.cancelListening());
  capture.listensThroughPauses = false;
}

/// Cancel, the finger still on the button.
Future<void> _cancelHeld(
  _Capture capture,
  StreamSubscription<Object?> words,
) => capture.cancelListening();

Future<void> _leave(_Capture capture, StreamSubscription<Object?> words) async {
  await words.cancel();
  capture.listensThroughPauses = false;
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

  for (final (moment, detaching) in [
    ('as it begins', false),
    ('while events detach', true),
  ]) {
    test('a stop during the hand-over to the wait for a reply, $moment, stops '
        "the iPhone's recognizer", () async {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final capture = container.read(Provider(_Capture.new))
        ..host = PhoneVoiceHost.ios;
      addTearDown(capture.dispose);
      await capture.beginListeningEvents();
      expect(capture.isUsingNativeLocalStt, isTrue);
      final gate = capture.speech.detachGate = Completer<void>();

      final handing = capture.prepareResponseWaitHandoff();
      if (detaching) await pumpEventQueue();
      expect(capture.speech.stops, 0);
      await capture.stopListening();
      expect(capture.speech.stops, 1);

      gate.complete();
      expect(await handing, isFalse);
      await capture.stopListening();
      expect(capture.speech.stops, 1);
      expect(container.read(recorderOwnershipProvider).use, isNull);
    });
  }

  test('a listen waits for the recognizer the wait for a reply was given to '
      'stop', () async {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final capture = container.read(Provider(_Capture.new))
      ..host = PhoneVoiceHost.ios;
    addTearDown(capture.dispose);
    await capture.beginListeningEvents();
    await capture.prepareResponseWaitHandoff();
    final gate = capture.speech.stopGate = Completer<void>();
    final stopping = capture.stopListening();
    final starting = capture.beginListeningEvents();
    await pumpEventQueue();
    expect(capture.speech.starts, 1);

    gate.complete();
    await stopping;
    await starting;
    expect(capture.speech.starts, 2);
    expect(capture.isListening, isTrue);
    await capture.stopListening();
  });

  const listening = NativeSttEvent(type: 'status', message: 'listening');

  for (final (host, server, early) in [
    (PhoneVoiceHost.android, false, 0),
    (PhoneVoiceHost.android, true, 0),
    (PhoneVoiceHost.ios, false, 1),
    (PhoneVoiceHost.ios, true, 1),
  ]) {
    test('${host == PhoneVoiceHost.android ? 'Android' : 'the iPhone'} '
        'vibrates ${early == 0 ? 'once' : 'before'} it records, '
        '${server ? 'for the server' : 'on the device'}', () async {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final recorder = _Recorder();
      final capture = container.read(
        Provider(
          (ref) => server ? _Capture.recording(ref, recorder) : _Capture(ref),
        ),
      )..host = host;
      addTearDown(capture.dispose);
      if (server) capture.updatePreference(SttPreference.serverOnly);
      final gate = server
          ? recorder.started
          : capture.speech.startGate = Completer<void>();

      final starting = capture.beginListeningEvents();
      await pumpEventQueue();
      expect(capture.vibrations, early);
      gate.complete();
      await starting;
      await pumpEventQueue();
      if (!server) {
        // Asked to listen, its microphone opens a moment later.
        expect(capture.vibrations, early);
        expect(capture.isListening, isTrue);
        capture.speech.events.add(listening);
        await pumpEventQueue();
      }
      expect(capture.vibrations, 1);
      await capture.stopListening();
      expect(capture.vibrations, 1);
    });
  }

  test('Android vibrates once when the device takes over from a server '
      'recorder that fails', () async {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final recorder = _Recorder();
    final capture = container.read(
      Provider((ref) => _Capture.recording(ref, recorder)),
    );
    addTearDown(capture.dispose);
    await capture.initialize();
    capture.updatePreference(SttPreference.serverOnly);
    await capture.beginListeningEvents();
    await pumpEventQueue();
    capture.updatePreference(SttPreference.deviceOnly);
    expect(capture.vibrations, 0);

    recorder.started.completeError(_recorderDisposed);
    await pumpEventQueue();
    expect(capture.speech.starts, 1);
    capture.speech.events.add(listening);
    await pumpEventQueue();
    expect(capture.vibrations, 1);
    await capture.stopListening();
  });

  test('cancelling while Android waits for a headset ends the start, and it is '
      'no failure', () async {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final capture = container.read(Provider(_Capture.new));
    addTearDown(capture.dispose);
    final gate = capture.speech.startGate = Completer<void>();
    final sink = VoiceInputRecording(add: (_) {}, close: () async {});
    final starting = capture.beginComposer(sink);
    await pumpEventQueue();
    expect(capture.speech.starts, 1);

    var cancelled = false;
    unawaited(
      capture.endComposer(sink, cancel: true).then((_) => cancelled = true),
    );
    await pumpEventQueue();
    expect(gate.isCompleted, isTrue);
    expect(cancelled, isTrue);
    expect(await (await starting).isEmpty, isTrue);
    expect(capture.vibrations, 0);
    expect(capture.isListening, isFalse);
    expect(container.read(recorderOwnershipProvider).use, isNull);
  });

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

  for (final (chosen, host, language) in const [
    ('de-AT', PhoneVoiceHost.android, 'de-AT'),
    ('de-AT', PhoneVoiceHost.ios, 'de-AT'),
    // Android finds the language itself, and does not say which it heard.
    (null, PhoneVoiceHost.android, 'en'),
    (null, PhoneVoiceHost.ios, 'en'),
  ]) {
    test('a call is told that ${host.name} listens in $language, with '
        '${chosen ?? 'no language'} chosen', () async {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final capture = container.read(Provider(_Capture.new))..host = host;
      addTearDown(capture.dispose);
      capture.setLocale(chosen);
      final heard = <String?>[];
      (await capture.beginListeningEvents()).listen(
        (event) => heard.add(event.language),
      );
      capture.speech.events.add(
        const NativeSttEvent(type: 'result', text: 'Oh.', isFinal: true),
      );
      await pumpEventQueue();
      expect(heard, [language]);
    });
  }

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

  test('a start the device refuses is named by its code; one with no known '
      'code stays as it is', () async {
    for (final (code, reason) in [
      ('IOS_SPEECH_UNAVAILABLE', isA<VoiceInputUnavailableException>()),
      ('ANDROID_SPEECH_START_FAILED', isA<VoiceInputDeviceFailedException>()),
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

  const failed = 'VoiceInputDeviceFailedException';
  const powerSaving = 'VoiceInputPowerSaveException';
  const noLanguage = 'VoiceInputLanguageMissingException';
  const general = 'NativeSttException';
  for (final (code, meaning, named) in const [
    ('ANDROID_SPEECH_1', 'network timeout', general),
    ('ANDROID_SPEECH_2', 'network', general),
    ('ANDROID_SPEECH_3', 'audio recording', general),
    ('ANDROID_SPEECH_4', 'recognizer error', failed),
    ('ANDROID_SPEECH_5', 'recognizer client', failed),
    ('ANDROID_SPEECH_6', 'no speech', general),
    ('ANDROID_SPEECH_7', 'no match', general),
    ('ANDROID_SPEECH_8', 'busy', general),
    ('ANDROID_SPEECH_9', 'permission', general),
    ('ANDROID_SPEECH_10', 'too many requests', general),
    ('ANDROID_SPEECH_11', 'recognizer disconnected', failed),
    // Android says of this one only that the recognizer cannot use it.
    ('ANDROID_SPEECH_12', 'language not supported', general),
    ('ANDROID_SPEECH_13', 'language not downloaded', noLanguage),
    ('ANDROID_SPEECH_14', 'support check', general),
    ('ANDROID_SPEECH_15', 'download events', general),
    ('ANDROID_SPEECH_99', 'not known yet', general),
    ('ANDROID_SPEECH_POWER_SAVE', 'Power saving', powerSaving),
    ('MLKIT_ERROR', 'any exception', general),
    // ML Kit sends this for silence and a refused microphone too.
    ('MLKIT_ERROR_0', 'unknown', general),
    ('MLKIT_ERROR_4', 'request refused', general),
    ('MLKIT_ERROR_7', 'cancelled', general),
    ('MLKIT_ERROR_8', 'not available on this device', failed),
    ('MLKIT_ERROR_9', 'busy', general),
    ('MLKIT_ERROR_20', 'permission', general),
    ('MLKIT_ERROR_27', 'battery quota', general),
    ('MLKIT_ERROR_30', 'in the background', general),
    ('MLKIT_ERROR_34', 'Power saving', powerSaving),
    ('MLKIT_ERROR_-101', 'AICore missing or too old', failed),
    ('SPEECH_ANALYZER_ERROR', "iOS's analyzer stopped", failed),
    ('IOS_SPEECH_FAILED', "iOS's recognizer or microphone failed", failed),
    // iOS reports silence this way too.
    ('SFSPEECH_ERROR', 'any iOS failure', general),
  ]) {
    test('$code ($meaning) before any words is a $named', () async {
      for (final server in [true, false]) {
        final error = await _nativeError(code, server: server);
        expect('${error.runtimeType}', named);
        final names = switch (error) {
          VoiceInputDeviceFailedException(:final serverTakesSpeech) ||
          VoiceInputPowerSaveException(
            :final serverTakesSpeech,
          ) => serverTakesSpeech,
          _ => server,
        };
        expect(names, server, reason: 'Server is named only where there is one');
      }
    });
  }

  // The device listens while the server's speech is still being looked up.
  test('Server is not named where it is chosen already', () async {
    expect(
      await _nativeError('ANDROID_SPEECH_5', serverFoundLate: true),
      isA<VoiceInputDeviceFailedException>().having(
        (error) => error.serverTakesSpeech,
        'serverTakesSpeech',
        isFalse,
      ),
    );
    expect(
      await _nativeError('ANDROID_SPEECH_POWER_SAVE', serverFoundLate: true),
      isA<VoiceInputPowerSaveException>().having(
        (error) => error.serverTakesSpeech,
        'serverTakesSpeech',
        isFalse,
      ),
    );
  });

  // Its audio endpoints are there whatever its admin chose.
  test('Server is named for Open WebUI only where it transcribes', () async {
    for (final (config, named) in [
      (const BackendConfig(serverId: 'harbour'), true),
      (const BackendConfig(serverId: 'harbour', sttProvider: 'openai'), true),
      (
        const BackendConfig(serverId: 'harbour', enableAudioInput: false),
        false,
      ),
      (
        BackendConfig.fromJson(const {
          'server_id': 'harbour',
          'audio': {
            'stt': {'engine': 'web'},
          },
        }),
        false,
      ),
      // Still the settings of the server used before.
      (const BackendConfig(serverId: 'lighthouse'), false),
      (null, false),
    ]) {
      final error = await _nativeError(
        'ANDROID_SPEECH_5',
        source: ServerSpeechSource.openWebUi,
        config: config,
      );
      expect(
        (error as VoiceInputDeviceFailedException).serverTakesSpeech,
        named,
        reason: '${config?.enableAudioInput} ${config?.sttProvider}',
      );
    }
  });

  for (final (what, results, complete) in [
    ('its last words final', [('two', false), ('two herons', true)], true),
    ('words never final', [('two', false)], false),
    (
      'more words after final ones',
      [('two herons', true), ('two herons and', false)],
      false,
    ),
  ]) {
    test('a listen the recognizer ends with $what is ${complete ? '' : 'not '}'
        'heard to the end', () async {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final capture = container.read(Provider(_Capture.new));
      addTearDown(capture.dispose);
      final ended = Completer<void>();
      (await capture.beginListeningEvents()).listen(
        (_) {},
        onDone: ended.complete,
      );
      for (final (text, isFinal) in results) {
        capture.speech.events.add(
          NativeSttEvent(type: 'result', text: text, isFinal: isFinal),
        );
      }
      capture.speech.events.add(const NativeSttEvent(type: 'done'));
      await ended.future;
      expect(capture.heardToTheEnd, complete);
    });
  }

  // Neither phone's recognizer finishes the last words when it is stopped.
  for (final (what, text, cancelled, complete) in [
    ('words never final', 'two herons', false, true),
    ('nothing heard', '', false, false),
    ('a Cancel', 'two herons', true, false),
  ]) {
    test('a listen stopped by hand with $what is ${complete ? '' : 'not '}'
        'heard to the end, and nothing comes after', () async {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final capture = container.read(Provider(_Capture.new));
      addTearDown(capture.dispose);
      final heard = <String>[];
      (await capture.beginListeningEvents()).listen((e) => heard.add(e.text));
      void hears(String text) => capture.speech.events.add(
        NativeSttEvent(type: 'result', text: text, isFinal: false),
      );
      if (text.isNotEmpty) hears(text);
      await pumpEventQueue();

      final stopping = cancelled
          ? capture.cancelListening()
          : capture.stopListening();
      hears('two herons and an egret');
      await stopping;

      expect(capture.heardToTheEnd, complete);
      expect(heard.toSet(), {if (text.isNotEmpty) text});
    });
  }

  for (final ended in [false, true]) {
    test('a listen finished for a mute ${ended ? 'after' : 'before'} its '
        'speech ended gives the server\'s words once, and the next listen '
        'does not wait for them', () async {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final vad = _Vad();
      final server = _ServerSpeech(ServerSpeechSource.direct);
      final capture = container.read(
        Provider((ref) => _Capture.hearing(ref, vad, server)),
      )..updatePreference(SttPreference.serverOnly);
      final events = <String>[];
      final words = (await capture.beginListeningEvents()).listen(
        (event) => events.add(event.text),
      );
      await pumpEventQueue();
      final speech = List.filled(512, 0.5);
      if (ended) {
        vad.speech.add(speech);
        await pumpEventQueue();
        expect(server.heard, hasLength(1));
      } else {
        vad.unfinished = speech;
      }

      final last = capture.finishListening();
      await words.cancel();
      await last.closed;
      expect(server.heard, hasLength(1));
      (await capture.beginListeningEvents()).listen(
        (event) => events.add(event.text),
      );
      await pumpEventQueue();
      expect(capture.isListening, isTrue);

      server.heard.single.complete(' two herons ');
      expect(await last.words, 'two herons');
      await pumpEventQueue();
      expect(events, isEmpty);
      expect(capture.isListening, isTrue);
      await capture.stopListening();
      await capture.dispose();
    });
  }

  test('a listen kept through pauses sends the server all of it, once it is '
      'finished', () async {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final vad = _Vad();
    final server = _ServerSpeech(ServerSpeechSource.direct);
    final capture = container.read(
      Provider((ref) => _Capture.hearing(ref, vad, server)),
    )..updatePreference(SttPreference.serverOnly);
    addTearDown(capture.dispose);
    capture.listensThroughPauses = true;
    (await capture.beginListeningEvents()).listen((_) {});
    await pumpEventQueue();
    vad.speech.add(List.filled(512, 0.5));
    await pumpEventQueue();
    expect(server.heard, isEmpty);
    expect(capture.isListening, isTrue);

    vad.unfinished = List.filled(256, 0.5);
    final last = capture.finishListening();
    await last.closed;
    // Both stretches: 768 samples of 16 bits, and the WAV header.
    expect(server.sizes, [768 * 2 + 44]);
    server.heard.single.complete('two herons and an egret');
    expect(await last.words, 'two herons and an egret');
  });

  for (final (what, held, inCall, end, before, after) in [
    ('held, then let go of', true, false, _let, 0, 1),
    ('held, then slid off', true, false, _cancel, 0, 0),
    ('held, then left', true, false, _leave, 0, 0),
    ('held, then cancelled', true, false, _cancelHeld, 0, 0),
    ('not held', false, false, _let, 1, 1),
    ('held in a call', true, true, _let, 1, 1),
  ]) {
    test(
      'a recording at its time limit, $what: the transcription service has '
      '$before before the button is let go of, and $after after it',
      () async {
        // A stream's end completes on the real clock: both take turns.
        final time = FakeAsync();
        Future<void> go([Duration by = Duration.zero]) async {
          time.elapse(by);
          for (var turn = 0; turn < 20; turn++) {
            await pumpEventQueue(times: 2);
            time.elapse(Duration.zero);
          }
        }

        final container = ProviderContainer();
        addTearDown(container.dispose);
        final vad = _Vad()..unfinished = List.filled(512, 0.5);
        final server = _ServerSpeech(ServerSpeechSource.direct);
        final heard = <String>[];
        var told = 0;
        late final _Capture capture;
        late final StreamSubscription<Object?> words;
        time.run((_) async {
          capture = container.read(
            Provider((ref) => _Capture.hearing(ref, vad, server)),
          )..updatePreference(SttPreference.serverOnly);
          capture
            ..listensThroughPauses = held
            ..onHeldAtLimit = () => told++;
          words = inCall
              ? (await capture.beginListeningEvents()).listen(
                  (event) => heard.add(event.text),
                )
              : (await capture.beginListening()).listen(heard.add);
        });
        await go();
        // Speech goes on, so that no silence ends it.
        for (var minute = 0; minute < 10; minute++) {
          expect(capture.isListening, isTrue);
          vad.frames.add(_loud);
          await go(const Duration(minutes: 1));
        }
        expect(capture.isListening, isFalse);
        expect(server.heard, hasLength(before));
        expect(told, held && !inCall ? 1 : 0);

        var ended = false;
        time.run(
          (_) => unawaited(end(capture, words).then((_) => ended = true)),
        );
        await go();
        expect(ended, isTrue);
        expect(server.heard, hasLength(after));
        for (final request in server.heard) {
          request.complete('two herons');
        }
        await go();
        expect(heard, [if (after > 0) 'two herons']);
        time.run((_) => unawaited(capture.dispose()));
        await go();
      },
    );
  }

  for (final held in [true, false]) {
    test('a silence of ${held ? 'any length leaves a listen kept through pauses '
        'open' : 'ninety seconds ends any other listen'}', () {
      onFakeTime(() async {
        final container = ProviderContainer();
        addTearDown(container.dispose);
        final capture = container.read(
          Provider(
            (ref) => _Capture.hearing(
              ref,
              _Vad(),
              _ServerSpeech(ServerSpeechSource.direct),
            ),
          ),
        )..updatePreference(SttPreference.serverOnly);
        capture.listensThroughPauses = held;
        (await capture.beginListeningEvents()).listen((_) {}, onError: (_) {});
        await Future<void>.delayed(const Duration(seconds: 200));
        expect(capture.isListening, held);
        // Its end is not on fake time.
        unawaited(capture.dispose());
      });
    });
  }

  for (final inCall in [true, false]) {
    test('a recording without words ends ${inCall ? 'a call\'s listen with '
        'nothing' : 'dictation with an error'}, and a failed request both',
        () async {
      for (final fails in [false, true]) {
        final container = ProviderContainer();
        addTearDown(container.dispose);
        final vad = _Vad();
        final server = _ServerSpeech(ServerSpeechSource.direct);
        final capture = container.read(
          Provider((ref) => _Capture.hearing(ref, vad, server)),
        )..updatePreference(SttPreference.serverOnly);
        addTearDown(capture.dispose);
        final owner = Object();
        if (inCall) {
          container
              .read(recorderOwnershipProvider)
              .acquire(RecorderUse.call, owner);
        }
        final said = <Object?>[];
        final errors = <Object>[];
        var over = false;
        (inCall
                ? await capture.beginListeningEvents()
                : await capture.beginListening())
            .listen(said.add, onError: errors.add, onDone: () => over = true);
        await pumpEventQueue();
        vad.speech.add(List.filled(512, 0.5));
        await pumpEventQueue();
        fails
            ? server.heard.single.completeError(StateError('synthetic'))
            : server.heard.single.complete(' ');
        await pumpEventQueue();
        expect(said, isEmpty);
        expect(errors, hasLength(inCall && !fails ? 0 : 1));
        expect(over, isTrue);
        expect(capture.lastCompletedTranscriptSendable, isFalse);
      }
    });
  }

  for (final (isFinal, last) in [(false, 'two herons'), (true, '')]) {
    test('a device listen finished for a mute gives its '
        '${isFinal ? 'finished words no second time' : 'unfinished words'}',
        () async {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final capture = container.read(Provider(_Capture.new));
      addTearDown(capture.dispose);
      (await capture.beginListeningEvents()).listen((_) {});
      capture.speech.events.add(
        NativeSttEvent(type: 'result', text: 'two herons', isFinal: isFinal),
      );
      await pumpEventQueue();
      expect(await capture.finishListening().words, last);
    });
  }

  test('a stop asked for after the recognizer ended by itself finishes none of '
      'its words', () async {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final capture = container.read(Provider(_Capture.new));
    addTearDown(capture.dispose);
    final gate = capture.speech.stopGate = Completer<void>();
    final ended = Completer<void>();
    (await capture.beginListeningEvents()).listen(
      (_) {},
      onDone: ended.complete,
    );
    capture.speech.events
      ..add(const NativeSttEvent(type: 'result', text: 'two', isFinal: false))
      ..add(const NativeSttEvent(type: 'done'));
    // Still shown as recording while the first stop takes its time.
    await pumpEventQueue();
    expect((capture.speech.stops, ended.isCompleted), (1, false));
    final stopping = capture.stopListening();
    gate.complete();
    await stopping;
    await ended.future;
    expect(capture.heardToTheEnd, isFalse);
  });

  for (final (what, heard, transcribes, named) in [
    ('', null, true, isA<VoiceInputDeviceFailedException>()),
    (', also after words', 'two', true, isA<VoiceInputDeviceFailedException>()),
    (
      ', where it stood in for a Voice Provider that is not set up',
      null,
      false,
      isA<VoiceProviderNotSetUpException>(),
    ),
    (
      ', where it stood in and heard words',
      'two',
      false,
      isA<VoiceProviderNotSetUpException>(),
    ),
  ]) {
    test('a listen whose recognizer did not begin again says why$what',
        () async {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final server = _ServerSpeech(
        ServerSpeechSource.direct,
        canTranscribe: transcribes,
      );
      final capture = container.read(
        Provider((ref) => _Capture._(
              ref,
              _Speech(),
              server: () => true,
              serverSpeech: server,
            )),
      );
      if (!transcribes) capture.updatePreference(SttPreference.serverOnly);
      addTearDown(capture.dispose);
      Future<void> listen(NativeSttEvent ends) async {
        final errors = <Object>[];
        (await capture.beginListeningEvents()).listen(
          (_) {},
          onError: errors.add,
        );
        if (heard != null) {
          capture.speech.events.add(
            NativeSttEvent(type: 'result', text: heard, isFinal: false),
          );
        }
        capture.speech.events.add(ends);
        await pumpEventQueue();
        expect(errors, isEmpty);
        expect(capture.isListening, isFalse);
      }

      await listen(
        const NativeSttEvent(type: 'done', code: 'ANDROID_SPEECH_NOT_AGAIN'),
      );
      expect(capture.lastListenFailure, named);
      await listen(const NativeSttEvent(type: 'done'));
      expect(capture.lastListenFailure, isNull);
    });
  }

  test('a recognizer that heard words works, so its failure is another',
      () async {
    expect(
      await _nativeError('ANDROID_SPEECH_5', heard: 'two'),
      isA<NativeSttException>(),
    );
  });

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
