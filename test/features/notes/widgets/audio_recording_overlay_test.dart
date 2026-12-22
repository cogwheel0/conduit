import 'package:conduit/features/chat/services/voice_input_service.dart';
import 'package:conduit/features/notes/widgets/audio_recording_overlay.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:permission_handler_platform_interface/permission_handler_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';

/// A note recording that cannot start: the overlay closes by itself, and why
/// is said over the note.
void main() {
  for (final (name, permission, settings) in [
    ('declined once', PermissionStatus.denied, false),
    ('refused for good', PermissionStatus.permanentlyDenied, true),
    ('with the microphone granted', PermissionStatus.granted, false),
  ]) {
    testWidgets('$name, it says so, with Open Settings only where they can '
        'undo it', (tester) async {
      final granted = permission == PermissionStatus.granted;
      const recorder = MethodChannel('com.llfbandit.record/messages');
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(recorder, (call) async {
        if (call.method == 'start') throw PlatformException(code: 'record');
        return call.method == 'hasPermission' ? granted : null;
      });
      const paths = MethodChannel('plugins.flutter.io/path_provider');
      messenger.setMockMethodCallHandler(paths, (_) async => '/tmp');
      final original = PermissionHandlerPlatform.instance;
      final permissions = _Permissions(permission);
      PermissionHandlerPlatform.instance = permissions;
      addTearDown(() async {
        messenger
          ..setMockMethodCallHandler(recorder, null)
          ..setMockMethodCallHandler(paths, null);
        // The answer is kept for the app: granted, it is forgotten.
        permissions.status = PermissionStatus.granted;
        await ensureMicrophonePermission();
        PermissionHandlerPlatform.instance = original;
      });
      final voice = _Voice();
      await tester.pumpWidget(
        ProviderScope(
          overrides: [voiceInputServiceProvider.overrideWithValue(voice)],
          child: MaterialApp(
            theme: AppTheme.light(TweakcnThemes.t3Chat),
            localizationsDelegates: conduitLocalizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: const Scaffold(body: Text('Note')),
          ),
        ),
      );
      final l10n = AppLocalizations.of(tester.element(find.text('Note')))!;
      Navigator.of(tester.element(find.text('Note'))).push(
        PageRouteBuilder<void>(
          opaque: false,
          pageBuilder: (context, _, _) => AudioRecordingOverlay(
            onCancel: () => Navigator.pop(context),
            onConfirm: (_) async => true,
          ),
        ),
      );
      await tester.pump();
      for (var i = 0; i < 4; i++) {
        await tester.pump(const Duration(milliseconds: 500));
      }

      expect(find.byType(AudioRecordingOverlay), findsNothing);
      expect(
        find.text(
          granted ? l10n.recordingFailed : l10n.microphonePermissionDenied,
        ),
        findsOneWidget,
      );
      final button = find.text(l10n.openSettings);
      if (settings) {
        await tester.tap(button);
        expect(voice.settingsOpened, 1);
      } else {
        expect(button, findsNothing);
      }
      await tester.pumpAndSettle();
    }, variant: TargetPlatformVariant.only(TargetPlatform.android));
  }
}

class _Permissions extends Fake
    with MockPlatformInterfaceMixin
    implements PermissionHandlerPlatform {
  _Permissions(this.status);

  PermissionStatus status;

  @override
  Future<PermissionStatus> checkPermissionStatus(Permission permission) async =>
      status;
}

class _Voice extends Fake implements VoiceInputService {
  int settingsOpened = 0;

  /// Refused as well, which a recording does not ask for.
  @override
  Future<VoiceInputRefusal?> refusal() async =>
      VoiceInputRefusal.speechRecognition;

  @override
  Future<bool> openSystemSettings() async {
    settingsOpened++;
    return true;
  }
}
