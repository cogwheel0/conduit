/// What the speech recognizer and the speech synthesizer report to a voice
/// session.
///
/// Plain values, so the voice-mode controller can live in the core and each
/// app's recognizer and speech engine can feed it. They moved here from the
/// Flutter app's `voice_input_service.dart` and `tts_manager.dart`, which
/// re-export them under their old names.
library;

/// A transcript update from the recognizer: the text so far, and whether the
/// recognizer considers it finished.
class VoiceTranscriptEvent {
  const VoiceTranscriptEvent({
    required this.text,
    required this.isFinal,
    this.stillCaption = false,
    this.language,
  });

  final String text;
  final bool isFinal;

  /// Final only because the caption stood still: the recognizer never said
  /// the sentence was over. It comes later than a recognizer's own final, and
  /// may stop anywhere in what was said.
  final bool stillCaption;

  /// The language this device's recognizer was asked to listen in, or the
  /// device's own where the recognizer finds it by itself. Null for words
  /// from anywhere else.
  final String? language;
}

/// Thrown when Android's on-device speech recognizer fails while Power saving
/// mode is active, so the voice-call UI can explain the likely cause.
final class VoiceInputPowerSaveException implements Exception {
  const VoiceInputPowerSaveException(
    this.message, {
    this.serverTakesSpeech = false,
  });

  final String message;

  /// Whether the chat's server could take the speech instead, and is not
  /// chosen already.
  final bool serverTakesSpeech;

  @override
  String toString() => message;
}

/// Thrown when a call or a dictation is refused the microphone.
final class VoiceInputMicrophoneRefusedException implements Exception {
  const VoiceInputMicrophoneRefusedException();

  @override
  String toString() => 'Microphone permission denied.';
}

/// Thrown when this device's recognizer fails before it heard any words.
final class VoiceInputDeviceFailedException implements Exception {
  const VoiceInputDeviceFailedException(
    this.message, {
    this.serverTakesSpeech = false,
  });

  final String message;

  /// Whether the chat's server could take the speech instead, and is not
  /// chosen already.
  final bool serverTakesSpeech;

  @override
  String toString() => message;
}

/// Thrown when this device's recognizer knows the language but does not have
/// it: it was not downloaded.
final class VoiceInputLanguageMissingException implements Exception {
  const VoiceInputLanguageMissingException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// Thrown when the system refused this device's recognizer speech
/// recognition.
final class VoiceInputSpeechRefusedException implements Exception {
  const VoiceInputSpeechRefusedException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// Thrown when a Direct or Apple chat should be heard by a server, but no Voice
/// Provider is set up to transcribe, and this device could not listen instead.
final class VoiceProviderNotSetUpException implements Exception {
  const VoiceProviderNotSetUpException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// Thrown when neither this device nor the chat's server can recognize
/// speech with the current settings.
final class VoiceInputUnavailableException implements Exception {
  const VoiceInputUnavailableException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// Base class for all text-to-speech events.
sealed class TtsEvent {
  const TtsEvent();
}

/// Emitted when TTS playback starts.
class TtsStarted extends TtsEvent {
  const TtsStarted();
}

/// Emitted when a new chunk starts playing.
class TtsChunkStarted extends TtsEvent {
  const TtsChunkStarted(this.chunkIndex);
  final int chunkIndex;
}

/// Emitted for word-level progress (device TTS only).
class TtsWordProgress extends TtsEvent {
  const TtsWordProgress(this.start, this.end);
  final int start;
  final int end;
}

/// Emitted when all chunks have finished playing.
class TtsCompleted extends TtsEvent {
  const TtsCompleted();
}

/// Emitted when playback is cancelled; [unasked] when nobody stopped a call's
/// reply, and nothing more is heard of it.
class TtsCancelled extends TtsEvent {
  const TtsCancelled({this.unasked = false});

  final bool unasked;
}

/// Emitted when playback is paused.
class TtsPaused extends TtsEvent {
  const TtsPaused();
}

/// Emitted when playback resumes from pause.
class TtsResumed extends TtsEvent {
  const TtsResumed();
}

/// Emitted when an error occurs.
class TtsError extends TtsEvent {
  const TtsError(this.message);
  final String message;
}
