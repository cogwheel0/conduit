part of 'note_editor_permissions_test.dart';

/// Dictation whose start is held until the test lets it go.
class _HeldVoice extends VoiceInputService {
  final ready = Completer<bool>();
  StreamController<String>? run;

  @override
  bool get isSupportedPlatform => true;

  @override
  Stream<String> get textStream => run?.stream ?? const Stream<String>.empty();

  @override
  Future<bool> initialize({bool forceLocalStt = false}) => ready.future;

  @override
  Future<Stream<String>> beginListening({
    bool iosAudioSessionManagedExternally = false,
    bool nativeAccumulateResults = true,
    bool holdServerRecorderForResponseWait = false,
    VoiceInputRecording? recording,
  }) async => (run = StreamController<String>.broadcast()).stream;

  @override
  Future<void> stopListening() async {
    final current = run;
    run = null;
    await current?.close();
  }

  @override
  Future<void> dispose() async {}
}

/// Dictation the person refused, which the device's recognizer finds before
/// it listens and a recorder once it starts.
class _RefusedVoice extends _HeldVoice {
  _RefusedVoice({required this.whileListening}) {
    ready.complete(true);
  }

  final bool whileListening;
  VoiceInputRefusal? refused;

  /// Holds the answers to what was refused.
  Completer<void>? asking;

  @override
  Future<VoiceInputRefusal?> refusal() async {
    final answer = refused;
    await asking?.future;
    return answer;
  }

  @override
  Future<Stream<String>> beginListening({
    bool iosAudioSessionManagedExternally = false,
    bool nativeAccumulateResults = true,
    bool holdServerRecorderForResponseWait = false,
    VoiceInputRecording? recording,
  }) async {
    final error = StateError('Microphone permission not granted');
    if (!whileListening) throw error;
    final run = StreamController<String>();
    scheduleMicrotask(() => run
      ..addError(error)
      ..close());
    return run.stream;
  }
}

/// Dictation that hands over its last words as it stops, as a speech engine
/// finishing its transcript does.
class _LastWordsVoice extends _HeldVoice {
  @override
  Future<void> stopListening() async {
    run?.add('spoken words, last words');
    await super.stopListening();
  }
}
