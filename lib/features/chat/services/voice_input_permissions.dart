import 'package:permission_handler/permission_handler.dart';

/// What the person refused the app that dictation needs.
enum VoiceInputRefusal {
  /// Off in Settings.
  microphone,

  /// Declined once, where the system will ask again (Android).
  microphoneThisTime,

  /// Off in Settings.
  speechRecognition,
}

/// The refusal [microphone] and [speechRecognition] hold: one the person
/// made, or a restriction, never a permission not asked yet, which iOS
/// reports as denied. With [asked], [microphone] is the answer to a request.
VoiceInputRefusal? voiceInputRefusalOf({
  required PermissionStatus microphone,
  required PermissionStatus speechRecognition,
  bool asked = false,
}) {
  bool refused(PermissionStatus status) =>
      status.isPermanentlyDenied || status.isRestricted;
  if (refused(microphone)) return VoiceInputRefusal.microphone;
  if (asked && microphone.isDenied) return VoiceInputRefusal.microphoneThisTime;
  if (refused(speechRecognition)) return VoiceInputRefusal.speechRecognition;
  return null;
}

/// What the person refused that dictation needs: the microphone, or speech
/// recognition where the device's recognizer is the one asked
/// ([deviceRecognizer]). Read without asking again; null when nothing was
/// refused or the system cannot say.
Future<VoiceInputRefusal?> readVoiceInputRefusal({
  required bool deviceRecognizer,
}) async {
  try {
    final microphone = await Permission.microphone.status;
    return voiceInputRefusalOf(
      microphone: microphone.isGranted
          ? microphone
          : _microphoneAnswer ?? microphone,
      asked: _microphoneAnswer != null,
      speechRecognition: deviceRecognizer
          ? await Permission.speech.status
          : PermissionStatus.granted,
    );
  } catch (_) {
    return null;
  }
}

/// The last answer to a request for the microphone. Android's status reads
/// a microphone refused for good as only denied; the request it answers
/// without asking says permanently denied.
PermissionStatus? _microphoneAnswer;

/// A recorder asked for the microphone itself and got it.
void noteMicrophoneGranted() => _microphoneAnswer = null;

/// A recorder asked for the microphone itself and was refused, which is all
/// it says. iOS asks once, so a refusal there is for good. On [android],
/// read right after that refusal, what the system holds is the request's
/// answer: no rationale to offer means the microphone is refused for good.
/// Before any request the same reading would mean nothing, so only a refusal
/// just made is noted.
Future<void> noteMicrophoneRefused({required bool android}) async {
  if (!android) {
    _microphoneAnswer = PermissionStatus.permanentlyDenied;
    return;
  }
  try {
    final status = await Permission.microphone.status;
    _microphoneAnswer =
        status.isDenied &&
            !await Permission.microphone.shouldShowRequestRationale
        ? PermissionStatus.permanentlyDenied
        : status;
  } catch (_) {}
}

/// Whether the microphone may be used, asking for it when it has not been
/// granted.
Future<bool> ensureMicrophonePermission() async {
  try {
    final status = await Permission.microphone.status;
    if (status.isGranted) {
      _microphoneAnswer = null;
      return true;
    }
    // On a fresh install iOS reports the "not determined" state as denied.
    // Actively request so the system permission dialog is surfaced instead
    // of silently failing the voice flow. A permanently denied permission
    // simply returns its current status without re-prompting.
    final answer = await Permission.microphone.request();
    _microphoneAnswer = answer;
    return answer.isGranted;
  } catch (_) {
    return false;
  }
}
