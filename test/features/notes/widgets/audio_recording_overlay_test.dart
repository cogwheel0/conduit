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

/// A note recording the person refused the microphone: the overlay closes by
/// itself, and what was refused is said over the note.
void main() {
  for (final refusal in [
    VoiceInputRefusal.microphoneThisTime,
    VoiceInputRefusal.microphone,
  ]) {
    testWidgets('refused ($refusal), it says so, with Open Settings only where '
        'they can undo it', (tester) async {
      const recorder = MethodChannel('com.llfbandit.record/messages');
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        recorder,
        (call) async => call.method == 'hasPermission' ? false : null,
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          recorder,
          null,
        ),
      );
      final original = PermissionHandlerPlatform.instance;
      PermissionHandlerPlatform.instance = _Declined();
      addTearDown(() => PermissionHandlerPlatform.instance = original);
      final voice = _RefusedVoice(refusal);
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
      expect(find.text(l10n.microphonePermissionDenied), findsOneWidget);
      final button = find.text(l10n.openSettings);
      if (refusal == VoiceInputRefusal.microphone) {
        await tester.tap(button);
        expect(voice.settingsOpened, 1);
      } else {
        expect(button, findsNothing);
      }
      await tester.pumpAndSettle();
    }, variant: TargetPlatformVariant.only(TargetPlatform.android));
  }
}

class _Declined extends Fake
    with MockPlatformInterfaceMixin
    implements PermissionHandlerPlatform {
  @override
  Future<PermissionStatus> checkPermissionStatus(Permission permission) async =>
      PermissionStatus.denied;
}

class _RefusedVoice extends Fake implements VoiceInputService {
  _RefusedVoice(this.refused);

  final VoiceInputRefusal refused;
  int settingsOpened = 0;

  @override
  Future<VoiceInputRefusal?> refusal() async => refused;

  @override
  Future<bool> openSystemSettings() async {
    settingsOpened++;
    return true;
  }
}
