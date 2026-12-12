import 'package:checks/checks.dart';
import 'package:conduit/features/chat/services/voice_input_permissions.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:permission_handler/permission_handler.dart';

void main() {
  test('only a refusal the person made, or a restriction, is said; a '
      'permission not asked yet, which iOS reports as denied, is not', () {
    VoiceInputRefusal? of(
      PermissionStatus microphone,
      PermissionStatus speech,
    ) => voiceInputRefusalOf(microphone: microphone, speechRecognition: speech);
    const granted = PermissionStatus.granted;
    const notAsked = PermissionStatus.denied;
    const refused = PermissionStatus.permanentlyDenied;
    check(of(refused, granted)).equals(VoiceInputRefusal.microphone);
    check(of(PermissionStatus.restricted, granted))
        .equals(VoiceInputRefusal.microphone);
    check(of(refused, refused)).equals(VoiceInputRefusal.microphone);
    check(of(notAsked, refused)).equals(VoiceInputRefusal.speechRecognition);
    check(of(notAsked, notAsked)).isNull();
    check(of(granted, granted)).isNull();
  });
}
