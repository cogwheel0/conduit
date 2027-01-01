import 'dart:async';

import 'package:conduit/l10n/app_localizations_en.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/voice/voice_session.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit/platform/app_intents_service.dart';
import 'package:conduit/platform/home_widget_service.dart';
import 'package:conduit/platform/quick_actions_service.dart';
import 'package:conduit/platform/android_assistant_handler.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit/features/chat/voice_call/presentation/voice_call_launcher.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:conduit/platform/flutter_key_value_store.dart';

const _assistantChannel = 'app.cogwheel.conduit/assistant';
const _codec = StandardMethodCodec();

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    PreferencesStore.debugOverride(await FlutterKeyValueStore.load());
  });

  tearDown(() {
    AndroidAssistantHandler.platform.setMethodCallHandler(null);
    PreferencesStore.debugReset();
  });

  test('Android Assistant delegates signed-out Hermes voice calls', () async {
    late _RecordingVoiceCallLauncher launcher;
    final container = _buildContainer((ref) {
      return launcher = _RecordingVoiceCallLauncher(ref);
    });
    addTearDown(container.dispose);
    container.read(androidAssistantProvider);

    await _invokeAndroidAssistant('startVoiceCall', {'byAssistant': true});
    // The Quick Settings tile's.
    await _invokeAndroidAssistant('startVoiceCall', {'byAssistant': false});

    expect(launcher.startNewConversationCalls, [isTrue, isTrue]);
    expect(launcher.byAssistantCalls, [isTrue, isFalse]);
  });

  test('Siri intent delegates signed-out Hermes voice calls', () async {
    late _RecordingVoiceCallLauncher launcher;
    final container = _buildContainer((ref) {
      return launcher = _RecordingVoiceCallLauncher(ref);
    });
    addTearDown(container.dispose);

    final response = await container
        .read(appIntentCoordinatorProvider.notifier)
        .startVoiceCall('signed-out-hermes-voice');

    expect(response.success, isTrue);
    expect(launcher.startNewConversationCalls, [isTrue]);
    expect(launcher.byAssistantCalls, [isTrue]);
  });

  test(
    "Siri says why a call did not start in the phone's language, whatever the "
    "app's is",
    () async {
      await PreferencesStore.put(PreferenceKeys.localeCode, 'de');
      final phone = AppLocalizationsEn();
      final cases = <(Object, String)>[
        (
          VoiceCallStartException.refused(VoiceCallRefusal.signInRequired),
          phone.voiceCallSignInRequired,
        ),
        (
          const VoiceCallStartException(
            kind: ChatVoiceModeError.message,
            message: 'Für dieses Modell gibt es keine Anrufe.',
          ),
          phone.appIntentUnableStartVoiceCall,
        ),
        (
          const VoiceCallStartException(
            kind: ChatVoiceModeError.timeout,
            message: 'TimeoutException',
          ),
          phone.voiceCallStartTimeout,
        ),
        (StateError('App not ready'), phone.appIntentUnableStartVoiceCall),
      ];
      for (final (index, (error, text)) in cases.indexed) {
        final container = _buildContainer(
          (ref) => _RecordingVoiceCallLauncher(ref, error: error),
        );
        addTearDown(container.dispose);

        final response = await container
            .read(appIntentCoordinatorProvider.notifier)
            .startVoiceCall('refused-voice-$index');

        expect(response.success, isFalse);
        expect(response.error, text);
      }
    },
  );

  test('voice quick action bypasses a queue head that is not chat-ready', () {
    expect(
      quickActionDispatchIndex(
        queuedTypes: const ['conduit_voice_call'],
        chatReady: false,
        voiceCanBypassAuthLoading: false,
      ),
      isNull,
    );
    expect(
      quickActionDispatchIndex(
        queuedTypes: const ['conduit_new_chat', 'conduit_voice_call'],
        chatReady: false,
        voiceCanBypassAuthLoading: false,
      ),
      isNull,
    );
    expect(
      quickActionDispatchIndex(
        queuedTypes: const ['conduit_new_chat', 'conduit_voice_call'],
        chatReady: false,
        voiceCanBypassAuthLoading: true,
      ),
      1,
    );
    expect(
      quickActionDispatchIndex(
        queuedTypes: const ['conduit_voice_call'],
        chatReady: false,
        voiceCanBypassAuthLoading: true,
      ),
      0,
    );
    expect(
      quickActionDispatchIndex(
        queuedTypes: const ['conduit_voice_call'],
        chatReady: true,
        voiceCanBypassAuthLoading: false,
      ),
      0,
    );
  });

  test('voice home widget is not gated by OpenWebUI auth', () {
    expect(
      homeWidgetVoiceActionCanDispatch(
        Uri.parse('conduit://mic'),
        canBypassOpenWebUiAuth: true,
      ),
      isTrue,
    );
    expect(
      homeWidgetVoiceActionCanDispatch(
        Uri.parse('conduit://mic'),
        canBypassOpenWebUiAuth: false,
      ),
      isFalse,
    );
    expect(
      homeWidgetVoiceActionCanDispatch(
        Uri.parse('conduit://new_chat'),
        canBypassOpenWebUiAuth: true,
      ),
      isFalse,
    );
    expect(homeWidgetActionOf(Uri.parse('conduit://mic')), WidgetActions.mic);
    expect(homeWidgetActionOf(Uri.parse('conduit:///mic')), WidgetActions.mic);
    expect(homeWidgetActionOf(Uri.parse('conduit:///')), isNull);
  });
}

ProviderContainer _buildContainer(
  VoiceCallLauncher Function(Ref ref) createLauncher,
) {
  return ProviderContainer(
    overrides: [
      authNavigationStateProvider.overrideWithValue(
        AuthNavigationState.needsLogin,
      ),
      selectedModelProvider.overrideWithValue(hermesSyntheticModel()),
      voiceCallLauncherProvider.overrideWith(createLauncher),
    ],
  );
}

Future<void> _invokeAndroidAssistant(
  String method, [
  Object? arguments,
]) async {
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final data = _codec.encodeMethodCall(MethodCall(method, arguments));
  final completer = Completer<ByteData?>();
  await messenger.handlePlatformMessage(
    _assistantChannel,
    data,
    completer.complete,
  );
  await completer.future;
}

final class _RecordingVoiceCallLauncher extends VoiceCallLauncher {
  _RecordingVoiceCallLauncher(super.ref, {this.error});

  final Object? error;

  final startNewConversationCalls = <bool>[];
  final byAssistantCalls = <bool>[];

  @override
  Future<void> launch({
    required bool startNewConversation,
    Object? agreed,
    Object? asked,
    bool byAssistant = false,
  }) async {
    startNewConversationCalls.add(startNewConversation);
    byAssistantCalls.add(byAssistant);
    if (error case final error?) throw error;
  }
}
