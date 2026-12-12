import 'package:permission_handler/permission_handler.dart';

/// What the person turned off for the app in Settings that dictation needs.
enum VoiceInputRefusal { microphone, speechRecognition }

/// The refusal [microphone] and [speechRecognition] hold: one the person
/// made, or a restriction, never a permission not asked yet, which iOS
/// reports as denied.
VoiceInputRefusal? voiceInputRefusalOf({
  required PermissionStatus microphone,
  required PermissionStatus speechRecognition,
}) {
  bool refused(PermissionStatus status) =>
      status.isPermanentlyDenied || status.isRestricted;
  if (refused(microphone)) return VoiceInputRefusal.microphone;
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
    return voiceInputRefusalOf(
      microphone: await Permission.microphone.status,
      speechRecognition: deviceRecognizer
          ? await Permission.speech.status
          : PermissionStatus.granted,
    );
  } catch (_) {
    return null;
  }
}

/// Whether the microphone may be used, asking for it when it has not been
/// granted.
Future<bool> ensureMicrophonePermission() async {
  try {
    final status = await Permission.microphone.status;
    if (status.isGranted) return true;
    // On a fresh install iOS reports the "not determined" state as denied.
    // Actively request so the system permission dialog is surfaced instead
    // of silently failing the voice flow. A permanently denied permission
    // simply returns its current status without re-prompting.
    return (await Permission.microphone.request()).isGranted;
  } catch (_) {
    return false;
  }
}
