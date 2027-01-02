part of 'voice_capture.dart';

extension _NativeRecognition on VoiceCapture {
  /// What [error] of this device's recognizer says, by its code: Android's
  /// `SpeechRecognizer.ERROR_*`, ML Kit's `GenAiException.ErrorCode`, or one
  /// of the bridges' own. A code that is not listed says nothing for certain
  /// and stays as it is; ML Kit's 0, for one, also stands for silence and a
  /// refused microphone.
  Object _nameNativeFailure(Object error) => switch (error) {
    // iOS has a recognizer for the language and cannot offer it now.
    NativeSttException(code: 'IOS_SPEECH_UNAVAILABLE') =>
      VoiceInputUnavailableException(error.toString()),
    NativeSttException(code: 'ANDROID_SPEECH_POWER_SAVE' || 'MLKIT_ERROR_34') =>
      VoiceInputPowerSaveException(
        error.toString(),
        serverTakesSpeech: _canSwitchToServer,
      ),
    // ERROR_LANGUAGE_UNAVAILABLE. A language the recognizer cannot use at all
    // is ERROR_LANGUAGE_NOT_SUPPORTED (12): no download may help there.
    NativeSttException(code: 'ANDROID_SPEECH_13') =>
      VoiceInputLanguageMissingException(error.toString()),
    NativeSttException(
      code: 'ANDROID_SPEECH_START_FAILED' ||
          'ANDROID_SPEECH_NOT_AGAIN' ||
          'ANDROID_SPEECH_4' || // ERROR_SERVER
          'ANDROID_SPEECH_5' || // ERROR_CLIENT
          'ANDROID_SPEECH_11' || // ERROR_SERVER_DISCONNECTED
          'MLKIT_ERROR_8' || // NOT_AVAILABLE
          'MLKIT_ERROR_-101' || // AICORE_INCOMPATIBLE
          // iOS's two recognizers, or the microphone under them.
          'SPEECH_ANALYZER_ERROR' ||
          'IOS_SPEECH_FAILED',
    )
        // One that heard words works.
        when !_heardWords =>
      VoiceInputDeviceFailedException(
        error.toString(),
        serverTakesSpeech: _canSwitchToServer,
      ),
    _ => error,
  };

  /// Whether choosing Server would help. The device can be listening although
  /// it is chosen, when the server's speech was still being looked up.
  /// Open WebUI's audio endpoints are always there; whether they transcribe
  /// is in its config.
  bool get _canSwitchToServer =>
      hasServerStt &&
      !prefersServerOnly &&
      (_serverSpeech()?.source != ServerSpeechSource.openWebUi ||
          _ref?.read(serverTranscribesProvider) == true);

  /// Ends a start that cannot listen. Nobody listens to the streams it
  /// opened yet, and they are closed: the caller gets [error] from what it is
  /// handed.
  Future<Stream<String>> _failStart(Object error) async {
    final reported = _orNoVoiceProvider(error);
    await _stopListening();
    _startFailure = reported;
    return Stream<String>.error(reported);
  }

  /// [error] of this device's recognizer, unless it only stood in for a Voice
  /// Provider that is not set up: that is what there is to put right. One that
  /// heard words did its part.
  Object _orNoVoiceProvider(Object error) {
    final speech = _serverSpeech();
    return switch (error) {
      VoiceInputUnavailableException() ||
      VoiceInputSpeechRefusedException() ||
      VoiceInputDeviceFailedException() ||
      VoiceInputLanguageMissingException() ||
      // ERROR_LANGUAGE_NOT_SUPPORTED.
      NativeSttException(code: 'ANDROID_SPEECH_12')
          when !_heardWords &&
              _preference == SttPreference.serverOnly &&
              speech?.source == ServerSpeechSource.direct &&
              !speech!.canTranscribe =>
        VoiceProviderNotSetUpException(error.toString()),
      _ => error,
    };
  }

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
    final reported = error is NativeSttException
        ? _nameNativeFailure(error)
        : exception;
    _reportRecognitionError(_orNoVoiceProvider(reported));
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

  Future<void> _stopNativeLocalStt() async {
    final pendingStart = _startingLocalStt;
    if (pendingStart != null) {
      // Android's may be waiting for a headset, and is told not to listen.
      if (host == PhoneVoiceHost.android) {
        try {
          await _nativeStt.stopListening();
        } catch (_) {}
      }
      try {
        await pendingStart;
      } catch (_) {}
    }

    _localSttActive = false;
    _usingNativeLocalStt = false;
    _nativeCaptureDetachedForResponseWait = false;
    final subscription = _nativeSttSub;
    _nativeSttSub = null;
    if (_recording == null) await subscription?.cancel();
    try {
      await _nativeStt.stopListening();
    } catch (_) {
    } finally {
      await subscription?.cancel();
    }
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
          // Android's bridge says so once, when the microphone is open.
          if (host == PhoneVoiceHost.android) onCaptureStarted();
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
        if (event.code case final code?) {
          // It doesn't work, whatever it heard before.
          _heardWords = false;
          lastListenFailure = _orNoVoiceProvider(
            _nameNativeFailure(
              NativeSttException('The recognizer did not begin', code: code),
            ),
          );
        }
        if (_isListening && !_usingServerStt) {
          unawaited(_stopListening());
        }
    }
  }

  void _handleNativeSttResult(String text, bool isFinal, bool stillCaption) {
    final prevLen = _currentText.length;
    _currentText = text;
    _endsFinal = isFinal;
    if (_currentText.isNotEmpty) {
      _heardWords = true;
      _textStreamController?.add(_currentText);
      _transcriptEventController?.add(
        VoiceTranscriptEvent(
          text: _currentText,
          isFinal: isFinal,
          stillCaption: stillCaption,
          language: _selectedLocaleId ?? deviceLocaleTag,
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
    if (listensThroughPauses) return;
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
