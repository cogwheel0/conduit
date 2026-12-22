part of 'voice_capture.dart';

extension _NativeRecognition on VoiceCapture {
  /// iOS can have a recognizer for the language and not be able to offer it
  /// at the moment.
  Object _withoutRecognizerNow(Object error) => switch (error) {
    NativeSttException(code: 'IOS_SPEECH_UNAVAILABLE') =>
      VoiceInputUnavailableException(error.toString()),
    _ => error,
  };

  /// Ends a start that cannot listen. Nobody listens to the streams it
  /// opened yet, and they are closed: the caller gets [error] from what it is
  /// handed.
  Future<Stream<String>> _failStart(Object error) async {
    await _stopListening();
    _startFailure = error;
    return Stream<String>.error(error);
  }

  /// Whether [code] says this device cannot recognize speech: Android's
  /// recognizer gave up before any words of this listen. The bridge has already retried the errors that only mean silence
  /// or a busy recognizer; 9 is a refused permission. iOS reports silence
  /// like any other failure, so its errors do not say this.
  bool _deviceRecognizerFailed(String? code) =>
      _currentText.isEmpty &&
      code != null &&
      code != 'ANDROID_SPEECH_9' &&
      (code.startsWith('ANDROID_SPEECH_') || code.startsWith('MLKIT_ERROR'));

  void _handleLocalRecognizerError(Object? error) {
    if (!_isListening) {
      return;
    }
    // Don't permanently disable _localSttAvailable on transient errors
    // The next session should still try local STT
    final message = error?.toString().trim();
    final exception = Exception(
      (message == null || message.isEmpty)
          ? 'Speech recognition failed'
          : message,
    );
    final reported = switch (error) {
      NativeSttException(code: 'ANDROID_SPEECH_POWER_SAVE') =>
        VoiceInputPowerSaveException(
          error.toString(),
          serverTakesSpeech: hasServerStt,
        ),
      NativeSttException(:final code) when _deviceRecognizerFailed(code) =>
        VoiceInputDeviceFailedException(
          error.toString(),
          serverTakesSpeech: hasServerStt,
        ),
      NativeSttException() => error,
      _ => exception,
    };
    _reportRecognitionError(reported);
    unawaited(_stopListening());
  }

  Future<void> _startLocalRecognition({
    required bool allowOnlineFallback,
    bool iosAudioSessionManagedExternally = false,
    bool nativeAccumulateResults = true,
  }) async {
    if (_startingLocalStt != null) {
      await _startingLocalStt;
    }
    final completer = Completer<void>();
    _startingLocalStt = completer.future;
    _localSttActive = false;

    if (_usingNativeLocalStt || _localSttActive) {
      await _ensureLocalSttReset();
      await Future.delayed(const Duration(milliseconds: 100));
    }

    try {
      if (!_nativeLocalSttAvailable) {
        throw Exception('On-device speech recognition unavailable');
      }
      await _startNativeLocalRecognition(
        preserveAudioSession: iosAudioSessionManagedExternally,
        accumulateResults: nativeAccumulateResults,
        allowOnlineFallback: allowOnlineFallback,
      );
      _localSttActive = true;
    } catch (error) {
      _localSttActive = false;
      await _ensureLocalSttReset();
      rethrow;
    } finally {
      completer.complete();
      _startingLocalStt = null;
    }
  }

  Future<void> _startNativeLocalRecognition({
    required bool preserveAudioSession,
    required bool accumulateResults,
    required bool allowOnlineFallback,
  }) async {
    await _nativeSttSub?.cancel();
    _nativeSttSub = null;
    _usingNativeLocalStt = true;
    final stream = await _nativeStt.startListening(
      localeId: _selectedLocaleId,
      preserveAudioSession: preserveAudioSession,
      emitPartialResults: true,
      accumulateResults: accumulateResults,
      allowOnlineFallback: allowOnlineFallback,
      emitAudio: _recording?.capturesAudio ?? false,
    );
    _nativeCaptureDetachedForResponseWait = false;
    _nativeSttSub = stream.listen(
      _handleNativeSttEvent,
      onError: (Object error, StackTrace stackTrace) {
        if (!_isListening || !_usingNativeLocalStt) return;
        _handleLocalRecognizerError(error);
      },
      onDone: () {
        if (_isListening && _usingNativeLocalStt && !_usingServerStt) {
          unawaited(_stopListening());
        }
      },
    );
  }

  void _handleNativeSttEvent(NativeSttEvent event) {
    if (event.type == 'audio') {
      final pcm = event.pcm;
      if (pcm != null) _recording?.add(pcm);
      return;
    }
    if (event.type == 'error' &&
        event.code == 'AUDIO_PRESERVATION_FAILED' &&
        _recording != null) {
      _reportRecognitionError(
        NativeSttException(
          event.message ?? 'Unable to preserve dictation audio',
          code: event.code,
        ),
      );
      if (_usingNativeLocalStt) unawaited(_stopListening());
      return;
    }
    if (!_isListening || !_usingNativeLocalStt || _discardOnStop) return;

    switch (event.type) {
      case 'status':
        if (event.message == 'listening') {
          _localSttActive = true;
        }
      case 'result':
        final text = event.text;
        if (text == null) return;
        _handleNativeSttResult(text, event.isFinal, event.stillCaption);
      case 'error':
        _handleLocalRecognizerError(
          NativeSttException(
            event.message ?? 'Native speech recognition failed',
            code: event.code,
          ),
        );
      case 'done':
        if (_isListening && !_usingServerStt) {
          unawaited(_stopListening());
        }
    }
  }

  void _handleNativeSttResult(String text, bool isFinal, bool stillCaption) {
    final prevLen = _currentText.length;
    _currentText = text;
    if (_currentText.isNotEmpty) {
      _textStreamController?.add(_currentText);
      _transcriptEventController?.add(
        VoiceTranscriptEvent(
          text: _currentText,
          isFinal: isFinal,
          stillCaption: stillCaption,
        ),
      );
    }
    if (isFinal) {
      _receivedFinalResult = true;
      if (shouldSettleNativeDictation(
        isFinal: true,
        nativeAccumulateResults: _nativeAccumulateResultsForCurrentListen,
        usingServerStt: _usingServerStt,
      )) {
        _scheduleNativeDictationSettle();
      }
    } else {
      _cancelNativeDictationSettle();
    }
    final delta = (_currentText.length - prevLen).clamp(0, 50);
    final mapped = (delta / 5.0).ceil();
    _lastIntensity = mapped.clamp(0, 10);
    try {
      _intensityController?.add(_lastIntensity);
    } catch (_) {}
  }

  void _scheduleNativeDictationSettle() {
    _nativeDictationSettleTimer?.cancel();
    _nativeDictationSettleTimer = Timer(
      VoiceCapture._nativeDictationFinalSettleDelay,
      () {
        if (!_isListening ||
            !_usingNativeLocalStt ||
            !_nativeAccumulateResultsForCurrentListen ||
            _usingServerStt) {
          return;
        }
        unawaited(_stopListening());
      },
    );
  }

  void _cancelNativeDictationSettle() {
    _nativeDictationSettleTimer?.cancel();
    _nativeDictationSettleTimer = null;
  }
}
