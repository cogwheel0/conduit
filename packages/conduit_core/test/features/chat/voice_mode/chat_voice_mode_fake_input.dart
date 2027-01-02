part of 'chat_voice_mode_controller_test.dart';

class _FakeVoiceInputService implements VoiceModeInput {
  _FakeVoiceInputService();

  int beginCalls = 0;
  int initializeCalls = 0;
  int permissionCalls = 0;
  Completer<bool>? initializeGate;

  /// The answer to the microphone's question, while it is open.
  Completer<bool>? permissionGate;
  bool permissionsGranted = true;
  bool localSttAvailable = true;
  bool serverSttAvailable = false;
  SttPreference sttPreference = SttPreference.deviceOnly;
  bool completedTranscriptSendable = false;
  bool nativeLocalStt = false;
  bool? willUseNativeLocalSttOverride;
  bool nativeCaptureDetachedForResponseWait = false;
  bool holdServerRecorderForResponse = false;
  bool holdServerRecorderOnComplete = false;
  bool throwOnResponseCaptureFailureCancel = false;
  bool responseCaptureFailureSubscriptionCancelled = false;
  bool listening = false;
  int stopCalls = 0;
  int responseWaitHandoffCalls = 0;
  Completer<void>? nextStopListeningGate;
  Future<void>? _stopping;
  Completer<void>? nextResponseWaitHandoffGate;
  Completer<void>? nextBeginListeningGate;
  Object? beginListeningError;
  Object? bufferedErrorWhenIntensityStarts;
  String? bufferedFinalWhenIntensityStarts;
  bool _emittedBufferedTranscriptSignal = false;
  final managedAudioFlags = <bool>[];
  final _responseCaptureFailures = StreamController<Object>.broadcast();
  StreamController<VoiceTranscriptEvent>? _transcriptController;
  StreamController<int>? _intensityController;

  @override
  bool get hasLocalStt => localSttAvailable;

  @override
  bool get hasServerStt => serverSttAvailable;

  @override
  bool get prefersServerOnly => sttPreference == SttPreference.serverOnly;

  /// The Flutter service only hands native capture to the response wait on
  /// iOS, which a test host is not.
  @override
  bool get willUseNativeLocalStt => willUseNativeLocalSttOverride ?? false;

  @override
  bool get lastCompletedTranscriptSendable => completedTranscriptSendable;

  @override
  Object? lastListenFailure;

  @override
  bool get isUsingNativeLocalStt => nativeLocalStt;

  @override
  bool get isHoldingServerRecorderForResponse => holdServerRecorderForResponse;

  @override
  bool get isListening => listening;

  @override
  bool listensThroughPauses = false;

  @override
  Stream<Object> get responseCaptureFailures {
    final stream = _cancelledInZone(_responseCaptureFailures.stream);
    if (!throwOnResponseCaptureFailureCancel) return stream;
    return _FailingCancelStream<Object>(stream, () {
      responseCaptureFailureSubscriptionCancelled = true;
    });
  }

  @override
  Future<bool> initialize({bool forceLocalStt = false}) async {
    initializeCalls += 1;
    return await initializeGate?.future ?? true;
  }

  @override
  Future<bool> checkPermissions() async {
    permissionCalls += 1;
    return await permissionGate?.future ?? permissionsGranted;
  }

  @override
  Future<Stream<VoiceTranscriptEvent>> beginListeningEvents({
    bool iosAudioSessionManagedExternally = false,
  }) async {
    beginCalls += 1;
    final gate = nextBeginListeningGate;
    nextBeginListeningGate = null;
    final stops = stopCalls;
    await _stopping;
    await gate?.future;
    final error = beginListeningError;
    if (error != null) {
      Error.throwWithStackTrace(error, StackTrace.current);
    }
    // As the real recorder: a start waits for a stop still under way, and a
    // later stop drops it.
    if (stops != stopCalls) return const Stream.empty();
    listening = true;
    nativeCaptureDetachedForResponseWait = false;
    holdServerRecorderForResponse = false;
    completedTranscriptSendable = false;
    managedAudioFlags.add(iosAudioSessionManagedExternally);
    _transcriptController = StreamController<VoiceTranscriptEvent>.broadcast(
      sync:
          bufferedErrorWhenIntensityStarts != null ||
          bufferedFinalWhenIntensityStarts != null,
    );
    _intensityController = StreamController<int>.broadcast();
    return _cancelledInZone(_transcriptController!.stream);
  }

  @override
  Stream<int> get intensityStream {
    final error = bufferedErrorWhenIntensityStarts;
    final finalTranscript = bufferedFinalWhenIntensityStarts;
    if (!_emittedBufferedTranscriptSignal &&
        (error != null || finalTranscript != null)) {
      _emittedBufferedTranscriptSignal = true;
      final controller = _transcriptController;
      if (error != null) {
        controller?.addError(error, StackTrace.current);
      }
      if (controller != null && finalTranscript != null) {
        controller.add(
          VoiceTranscriptEvent(text: finalTranscript, isFinal: true),
        );
        completedTranscriptSendable = true;
      }
    }
    return _cancelledInZone(
      _intensityController?.stream ?? const Stream<int>.empty(),
    );
  }

  Future<void> completeCurrent(
    String transcript, {
    bool finalResult = true,
    bool stillCaption = false,
    bool close = true,
  }) async {
    final controller = _transcriptController;
    if (controller == null) return;
    controller.add(
      VoiceTranscriptEvent(
        text: transcript,
        isFinal: finalResult,
        stillCaption: stillCaption,
      ),
    );
    completedTranscriptSendable = finalResult;
    if (close) {
      listening = false;
      holdServerRecorderForResponse = holdServerRecorderOnComplete;
      await controller.close();
    }
  }

  /// The recognizer ends by itself, with nothing more to say.
  Future<void> closeCurrent() async {
    listening = false;
    await _transcriptController?.close();
  }

  void emitError(Object error) {
    _transcriptController?.addError(error, StackTrace.current);
  }

  void emitResponseCaptureFailure(Object error) {
    _responseCaptureFailures.add(error);
  }

  Future<void> closeResponseCaptureFailures() =>
      _responseCaptureFailures.close();

  @override
  Future<bool> prepareResponseWaitHandoff() async {
    responseWaitHandoffCalls += 1;
    if (holdServerRecorderForResponse) return true;
    await stopListening();
    final gate = nextResponseWaitHandoffGate;
    nextResponseWaitHandoffGate = null;
    await gate?.future;
    nativeCaptureDetachedForResponseWait = true;
    return false;
  }

  @override
  Future<void> stopListening() async {
    stopCalls += 1;
    final stopGate = nextStopListeningGate;
    nextStopListeningGate = null;
    if (stopGate != null) _stopping = stopGate.future;
    await stopGate?.future;
    listening = false;
    nativeCaptureDetachedForResponseWait = false;
    holdServerRecorderForResponse = false;
    final controller = _transcriptController;
    _transcriptController = null;
    if (controller != null && !controller.isClosed) {
      await controller.close();
    }
  }

  /// What [finishListening] hands over. Held, it is a server that takes its
  /// time.
  Future<String> lastWords = Future.value('');

  @override
  ({Future<void> closed, Future<String> words}) finishListening() {
    final words = lastWords;
    lastWords = Future.value('');
    return (closed: stopListening(), words: words);
  }
}
