part of 'voice_capture.dart';

extension _ServerTranscription on VoiceCapture {
  /// Reports the server's words for [samples] to whoever listens. When
  /// [VoiceCapture.finishListening] takes them, this ends at once, so that the
  /// next listen need not wait for the server.
  ///
  /// A call listens again after a noise without words, and counts how often.
  Future<void> _reportServerWords(List<double> samples) async {
    final inCall = _ownership.use == RecorderUse.call;
    final words = _transcribe(samples);
    final taken = Completer<void>();
    _handOverServerWords = (to) {
      to.complete(words.then((text) => text ?? ''));
      taken.complete();
    };
    String? heard;
    Object? failure;
    await Future.any([
      words.then<void>(
        (text) => heard = text,
        onError: (Object error) => failure = error,
      ),
      taken.future,
    ]);
    _handOverServerWords = null;
    if (taken.isCompleted) return;

    if (heard case final text? when text.isNotEmpty) {
      if (_discardOnStop) return;
      _currentText = text;
      _completedTranscriptIsSendable = _endsFinal = true;
      _textStreamController?.add(text);
      _transcriptEventController?.add(
        VoiceTranscriptEvent(text: text, isFinal: true),
      );
    } else if (failure ?? (heard == null || inCall ? null : _emptyTranscript)
        case final error?) {
      _reportRecognitionError(error);
    }
  }

  static final _emptyTranscript = StateError('Empty transcription result');

  /// What the server hears in [samples], or null when it cannot transcribe.
  /// Keeps the host informed for as long as any transcription is still in
  /// flight; VAD stops can overlap.
  Future<String?> _transcribe(List<double> samples) {
    final words = _askServer(samples);
    late final Future<void> task;
    task = () async {
      try {
        await words;
      } catch (_) {
        // Whoever has [words] sees it.
      } finally {
        _activeTranscriptions.remove(task);
        onTranscribing(_activeTranscriptions.isNotEmpty);
      }
    }();
    _activeTranscriptions.add(task);
    onTranscribing(true);
    return words;
  }

  Future<String?> _askServer(List<double> samples) async {
    final speech = _listeningSpeech;
    if (speech == null || !speech.canTranscribe) return null;
    final transcript = await speech.transcribe(
      _samplesToWav(samples),
      fileName: 'conduit_voice_${DateTime.now().millisecondsSinceEpoch}.wav',
      mimeType: 'audio/wav',
      language: _languageForServer(),
    );
    return transcript.trim();
  }

  Uint8List _samplesToWav(List<double> samples) {
    if (samples.isEmpty) {
      return Uint8List(0);
    }
    final dataLength = samples.length * 2; // 2 bytes per sample (16-bit)
    final bytesPerSample = 2;
    final numChannels = 1;
    final byteRate = VoiceCapture._vadSampleRate * numChannels * bytesPerSample;
    final blockAlign = numChannels * bytesPerSample;
    const headerSize = 44;

    final totalSize = headerSize + dataLength;
    final buffer = Uint8List(totalSize);
    final view = ByteData.view(buffer.buffer);

    // RIFF chunk
    buffer.setRange(0, 4, ascii.encode('RIFF'));
    view.setUint32(4, 36 + dataLength, Endian.little);
    buffer.setRange(8, 12, ascii.encode('WAVE'));

    // fmt chunk
    buffer.setRange(12, 16, ascii.encode('fmt '));
    view.setUint32(16, 16, Endian.little); // PCM chunk size
    view.setUint16(20, 1, Endian.little); // AudioFormat (1 = PCM)
    view.setUint16(22, numChannels, Endian.little);
    view.setUint32(24, VoiceCapture._vadSampleRate, Endian.little);
    view.setUint32(28, byteRate, Endian.little);
    view.setUint16(32, blockAlign, Endian.little);
    view.setUint16(34, 16, Endian.little); // BitsPerSample

    // data chunk
    buffer.setRange(36, 40, ascii.encode('data'));
    view.setUint32(40, dataLength, Endian.little);

    // Write samples
    var offset = 44;
    for (var i = 0; i < samples.length; i++) {
      final clamped = samples[i].clamp(-1.0, 1.0);
      // Convert float to 16-bit PCM
      final pcm = (clamped * 32767).round().clamp(-32768, 32767);
      view.setInt16(offset, pcm, Endian.little);
      offset += 2;
    }

    return buffer;
  }

  String? _languageForServer() {
    final settings = _ref?.read(appSettingsProvider);
    return VoiceCapture.resolveServerLanguageHint(
      configuredLanguageCode: settings?.sttLanguageCode,
    );
  }
}
