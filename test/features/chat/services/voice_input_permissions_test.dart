import 'package:checks/checks.dart';
import 'package:conduit/features/chat/services/voice_input_permissions.dart';
import 'package:conduit/features/chat/services/voice_input_service.dart';
import 'package:conduit_core/voice/voice_routing.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:permission_handler_platform_interface/permission_handler_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';

class _MockPermissions extends Mock
    with MockPlatformInterfaceMixin
    implements PermissionHandlerPlatform {}

final class _IPhoneVoiceInput extends VoiceInputService {
  @override
  PhoneVoiceHost get host => PhoneVoiceHost.ios;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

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

  group('the microphone refused for good', () {
    late _MockPermissions permissions;
    late PermissionHandlerPlatform original;

    setUpAll(() => registerFallbackValue(<Permission>[Permission.microphone]));

    setUp(() {
      original = PermissionHandlerPlatform.instance;
      permissions = _MockPermissions();
      PermissionHandlerPlatform.instance = permissions;
    });

    // The answer the service keeps is cleared by a granted microphone.
    tearDown(() async {
      when(() => permissions.checkPermissionStatus(Permission.microphone))
          .thenAnswer((_) async => PermissionStatus.granted);
      await ensureMicrophonePermission();
      PermissionHandlerPlatform.instance = original;
    });

    void microphone({
      required PermissionStatus status,
      PermissionStatus? answer,
    }) {
      when(() => permissions.checkPermissionStatus(Permission.microphone))
          .thenAnswer((_) async => status);
      when(() => permissions.requestPermissions(any()))
          .thenAnswer((_) async => {Permission.microphone: answer ?? status});
    }

    // Android reads a microphone refused for good as only denied; the
    // request it answered without asking says so.
    test('is said from the request\'s answer where the status reads only '
        'denied, and no longer once the microphone is granted', () async {
      microphone(
        status: PermissionStatus.denied,
        answer: PermissionStatus.permanentlyDenied,
      );
      check(await ensureMicrophonePermission()).isFalse();
      check(await readVoiceInputRefusal(deviceRecognizer: false))
          .equals(VoiceInputRefusal.microphone);

      microphone(status: PermissionStatus.granted);
      check(await ensureMicrophonePermission()).isTrue();
      check(await readVoiceInputRefusal(deviceRecognizer: false)).isNull();
    });

    test('a request the person only declined this time is said as that, until '
        'the microphone is granted', () async {
      microphone(status: PermissionStatus.denied);
      check(await readVoiceInputRefusal(deviceRecognizer: false)).isNull();
      check(await ensureMicrophonePermission()).isFalse();
      check(await readVoiceInputRefusal(deviceRecognizer: false))
          .equals(VoiceInputRefusal.microphoneThisTime);

      microphone(status: PermissionStatus.granted);
      check(await readVoiceInputRefusal(deviceRecognizer: false)).isNull();
    });

    // Server-only dictation: the recorder asks for the microphone itself
    // and says only whether it got it. Right after it was refused, Android
    // offers no rationale for a microphone refused for good.
    void rationale(bool shows) => when(
      () => permissions.shouldShowRequestPermissionRationale(
        Permission.microphone,
      ),
    ).thenAnswer((_) async => shows);

    test('refused for good to the recorder\'s own request on Android, it is '
        'said', () async {
      microphone(status: PermissionStatus.denied);
      rationale(false);
      await noteMicrophoneAnswer(granted: false, android: true);
      check(await readVoiceInputRefusal(deviceRecognizer: false))
          .equals(VoiceInputRefusal.microphone);
    });

    // permission_handler built without the microphone (an Archive made in
    // Xcode.app) refuses for good and never asks iOS (#1424).
    test('on an iPhone the recorder asks iOS, whatever permission_handler was '
        'built with, and its refusal is said until it is granted', () async {
      microphone(
        status: PermissionStatus.denied,
        answer: PermissionStatus.permanentlyDenied,
      );
      const recorder = MethodChannel('com.llfbandit.record/messages');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      var allowed = true;
      messenger.setMockMethodCallHandler(
        recorder,
        (call) async => call.method == 'hasPermission' ? allowed : null,
      );
      addTearDown(() => messenger.setMockMethodCallHandler(recorder, null));
      final voice = _IPhoneVoiceInput();
      addTearDown(voice.dispose);

      check(await voice.checkPermissions()).isTrue();
      check(await voice.refusal()).isNull();

      allowed = false;
      check(await voice.checkPermissions()).isFalse();
      check(await voice.refusal()).equals(VoiceInputRefusal.microphone);

      allowed = true;
      check(await voice.checkPermissions()).isTrue();
      check(await voice.refusal()).isNull();
    });

    test('declined to the recorder only this time, it is said as that; not '
        'asked yet and then granted, it is not', () async {
      microphone(status: PermissionStatus.denied);
      rationale(true);
      await noteMicrophoneAnswer(granted: false, android: true);
      check(await readVoiceInputRefusal(deviceRecognizer: false))
          .equals(VoiceInputRefusal.microphoneThisTime);

      microphone(status: PermissionStatus.granted);
      check(await readVoiceInputRefusal(deviceRecognizer: false)).isNull();
    });
  });
}
