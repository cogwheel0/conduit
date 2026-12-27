import 'dart:async';
import 'dart:typed_data';

import 'package:conduit_core/features/chat/composer/composer_recording_store.dart';
import 'package:conduit_core/features/chat/voice_mode/voice_mode_ports.dart';
import 'package:uuid/uuid.dart';

import 'package:conduit_core/features/chat/composer/composer_draft_context.dart';
import 'package:conduit_core/features/chat/composer/dictation_auto_send.dart';
import 'package:conduit_core/features/chat/server_speech/server_speech.dart';
import 'package:conduit_core/network/same_origin_redirect_interceptor.dart'
    show failedForHttps;
import 'package:conduit_core/voice/voice_capture.dart';
import 'package:conduit_core/voice/capture_ports.dart';

abstract interface class RecordingActivityPort {
  Future<bool> start(
    String id,
    Future<void> Function() stop, {
    double Function()? savedSeconds,
  });
  Future<void> end(String id);
}

bool captureComposerAudio({
  required bool temporary,
  required bool activityNeedsAudio,
}) => !temporary || activityNeedsAudio;

/// A capture keeps its starting draft owner through chat/account changes.
/// Closing acknowledges durable audio before transcription needs the network.
class ComposerRecordingSession {
  ComposerRecordingSession._(
    this.id,
    this.owner,
    this.writer,
    this._activity,
    this._stop,
    this._background,
    this._captureAudio,
  );

  final String id;
  final ComposerDraftContext owner;
  final ComposerRecordingWriter? writer;
  final RecordingActivityPort _activity;
  final bool _captureAudio;
  final Future<void> Function(ComposerRecordingSession) _stop;
  final VoiceBackgroundPort? _background;
  final _stopped = Completer<void>();
  Future<void>? _closing;
  bool _activityStarted = false;
  Future<void> get stopped => _stopped.future;

  static Future<ComposerRecordingSession> begin(
    ComposerDraftContext owner, {
    required Future<void> Function(ComposerRecordingSession) stop,
    required void Function() onSaveFailure,
    required RecordingActivityPort activity,
    bool activityNeedsAudio = false,
    VoiceBackgroundPort? background,
  }) async {
    final id = const Uuid().v4();
    final store = owner.temporary ? null : owner.store?.recordings;
    final writer = await store?.begin(
      id: id,
      scope: owner.scope,
      chatId: owner.chatId,
      onFailure: onSaveFailure,
    );
    return ComposerRecordingSession._(
      id,
      owner,
      writer,
      activity,
      stop,
      background,
      captureComposerAudio(
        temporary: owner.temporary,
        activityNeedsAudio: activityNeedsAudio,
      ),
    );
  }

  late final VoiceInputRecording sink = VoiceInputRecording(
    add: (pcm) {
      if (_closing != null || pcm.isEmpty) return;
      writer?.add(pcm);
      if (_activityStarted) return;
      _activityStarted = true;
      // Permissions and model preparation can take time. Show a recording
      // Activity only once the microphone has actually delivered audio.
      unawaited(
        _activity.start(id, () async {
          // Acknowledge stopped capture and saved audio before network ASR.
          unawaited(_stop(this).catchError((Object _) {}));
          await _stopped.future;
        }, savedSeconds: () => (writer?.savedBytes ?? 0) / 32000),
      );
    },
    close: close,
    prepare: _prepare,
    capturesAudio: _captureAudio,
  );

  Future<void> _prepare() async {
    if (_closing != null) return;
    await _background?.startVoiceLease(leaseId: id, requiresMicrophone: true);
    // A stop can overtake the asynchronous foreground-service grant.
    if (_closing != null) await _background?.stopVoiceLease(id);
  }

  /// [server] wrote the recording down, where one did.
  Future<bool> noteFailure(Object error, {ServerSpeechProvider? server}) async {
    await stopped;
    if ((writer?.savedBytes ?? 0) == 0) return false;
    owner.store?.recordings.noteFailure(
      id,
      error is NativeSttException && error.code == 'AUDIO_PRESERVATION_FAILED'
          ? ComposerRecordingFailure.capture
          : _failureAt(server, error),
    );
    return true;
  }

  bool get hasUnsavedAudio => writer?.hasUnsaved ?? false;

  Future<void> flush() async {
    await writer?.flush();
  }

  Future<void> close() =>
      _closing ??= _close().onError((Object error, StackTrace stackTrace) {
        _closing = null;
        Error.throwWithStackTrace(error, stackTrace);
      });

  Future<void> _close() async {
    try {
      await writer?.close();
      if (writer?.savedBytes == 0) await owner.store?.recordings.discard(id);
    } finally {
      try {
        await Future.wait<void>([
          _activity.end(id),
          if (_background != null) _background.stopVoiceLease(id),
        ]);
      } finally {
        if (!_stopped.isCompleted) _stopped.complete();
      }
    }
  }
}

/// Why [server] did not write a recording down. That it takes files at https
/// only sends the user to the accounts' addresses, where nothing but an Open
/// WebUI server's is.
ComposerRecordingFailure _failureAt(
  ServerSpeechProvider? server,
  Object error,
) => server?.source == ServerSpeechSource.openWebUi && failedForHttps(error)
    ? ComposerRecordingFailure.needsHttps
    : ComposerRecordingFailure.transcription;

/// Recovery always reads the original draft. Recheck ownership after disk I/O
/// before handing any audio to a recognizer, and again before inserting text.
Future<void> transcribeComposerRecording({
  required ComposerRecordingStore store,
  required String id,
  required bool Function() current,
  required void Function(String text) insert,
  required Future<String> Function(Uint8List pcm)? device,
  required ServerSpeechProvider? server,
  required String? language,
}) async {
  try {
    final String text;
    if (device != null) {
      final pcm = await store.readPcm(id);
      if (!current()) return;
      text = await device(pcm);
    } else {
      if (server == null || !server.canTranscribe) {
        throw StateError('STT unavailable');
      }
      final wav = await store.readWav(id);
      if (!current()) return;
      text = await server.transcribe(
        wav,
        fileName: 'recording.wav',
        mimeType: 'audio/wav',
        language: language,
      );
    }
    if (text.trim().isEmpty) throw StateError('Empty transcription');
    if (current()) {
      insert(text.trim());
      store.clearFailure(id);
    }
  } catch (error) {
    if (current()) {
      store.noteFailure(id, _failureAt(server, error));
    }
  }
}

/// The draft snapshot contains host-specific formatting. Only the host
/// serializes it, and applies changes by comparing against the expected one.
final class ComposerDictation {
  ComposerDictation({
    required this.origin,
    required this.base,
    required this.baseText,
    required this.apply,
    this.target,
  }) : _expected = base;

  final ComposerDraftContext origin;
  final String base;
  final String baseText;
  final Future<bool> Function(ComposerDraftContext, String, String) apply;
  ComposerRecordingSession? recording;

  /// What the words were spoken for, for a composer that sends them itself.
  final DictationTarget? target;

  String _expected;
  String? _written;
  bool _failed = false;
  Future<void>? _writing;
  Future<void>? _cancelling;
  bool _cancelled = false;

  Future<void> write(String transcript, String Function(String) snapshot) {
    if (_cancelled) return Future.value();
    final text = baseText.isEmpty
        ? transcript
        : '${baseText.trimRight()} $transcript';
    final next = snapshot(text);
    return _writing = apply(origin, _expected, next).then((changed) {
      // Refused, the box holds something else than was said.
      _written = changed ? text : null;
      if (changed) _expected = next;
    });
  }

  /// It broke off: what was heard until then stays, and is not sent.
  void noteFailure() => _failed = true;

  /// Whether the message goes out by itself now that this has ended
  /// ([sendsDictation]). Never to another chat, account or model than it was
  /// spoken for ([now]), nor once the box holds anything but its words, nor
  /// unless they are [complete] ([VoiceCapture.heardToTheEnd]).
  bool sends(
    DictationTarget now, {
    required String text,
    required bool complete,
    required bool autoSend,
  }) =>
      complete &&
      !_failed &&
      target == now &&
      now.modelId != null &&
      text == _written &&
      sendsDictation(
        base: baseText,
        text: text,
        cancelled: _cancelled,
        autoSend: autoSend,
      );

  /// Shut down the microphone before waiting on storage. A write may
  /// already have changed the field while its save is still in progress.
  /// Every call waits for the same cancellation.
  Future<void> cancel(VoiceCapture voice) => _cancelling ??= _cancel(voice);

  Future<void> _cancel(VoiceCapture voice) async {
    // Set before any await, so a transcript arriving now is not written.
    _cancelled = true;
    final session = recording;
    try {
      if (session != null) await voice.endComposer(session.sink, cancel: true);
    } finally {
      await session?.close().catchError((Object _) {});
      await _writing?.catchError((Object _) {});
      try {
        await apply(origin, _expected, base);
      } finally {
        if (session != null) {
          await origin.store?.recordings
              .discard(session.id)
              .catchError((Object _) {});
        }
      }
    }
  }
}
