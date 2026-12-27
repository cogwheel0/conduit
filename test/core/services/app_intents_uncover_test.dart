import 'package:checks/checks.dart';
import 'package:conduit/core/services/native_sheet_bridge.dart';
import 'package:conduit/features/chat/voice_call/presentation/voice_call_launcher.dart';
import 'package:conduit/platform/app_intents_service.dart';
import 'package:conduit/platform/conduit_platform_apis.g.dart';
import 'package:conduit/platform/flutter_key_value_store.dart';
import 'package:conduit/shared/services/navigation_service.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/chat_entry_readiness_providers.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _model = Model(id: 'finch', name: 'Finch');

/// What Siri, Shortcuts, a widget or a quick action ask for shows in the app
/// itself: on the iPhone Settings, a sheet over it, closes first.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final dismissal = BasicMessageChannel<Object?>(
    'dev.flutter.pigeon.conduit.NativeSheetHostApi.dismiss',
    NativeSheetHostApi.pigeonChannelCodec,
  );

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    PreferencesStore.debugOverride(await FlutterKeyValueStore.load());
    NativeSheetBridge.instance.debugIsIOSOverride = true;
    final router = GoRouter(
      initialLocation: Routes.chat,
      routes: [
        GoRoute(path: Routes.chat, builder: (_, _) => const SizedBox()),
      ],
    );
    addTearDown(router.dispose);
    NavigationService.attachRouter(router);
    addTearDown(NavigationService.detachRouter);
  });
  tearDown(() {
    PreferencesStore.debugReset();
    NativeSheetBridge.instance.debugIsIOSOverride = null;
    messenger.setMockDecodedMessageHandler<Object?>(dismissal, null);
  });

  for (final (what, ask)
      in <(String, Future<void> Function(AppIntentCoordinator))>[
        ('a question', (app) => app.askChat('uncover-ask', 'Any herons?')),
        ('a text', (app) => app.sendText('uncover-text', 'Any herons?')),
        (
          'a link',
          (app) => app.sendUrl('uncover-link', 'https://tides.example/week'),
        ),
        ('a voice call', (app) => app.startVoiceCall('uncover-call')),
      ]) {
    test('$what closes the sheet over the app before it shows', () async {
      final order = <String>[];
      messenger.setMockDecodedMessageHandler<Object?>(dismissal, (_) async {
        order.add('closed');
        return <Object?>[true];
      });
      final container = ProviderContainer(
        overrides: [
          apiServiceProvider.overrideWithValue(null),
          appDatabaseProvider.overrideWithValue(null),
          reviewerModeProvider.overrideWithValue(false),
          currentUserProvider2.overrideWithValue(null),
          chatEntryReadyProvider.overrideWithValue(true),
          defaultModelProvider.overrideWith((_) async => _model),
          modelsProvider.overrideWith(_NoModels.new),
          voiceCallLauncherProvider.overrideWith(
            (ref) => _Launcher(ref, () => order.add('shown')),
          ),
        ],
      );
      addTearDown(container.dispose);
      container.listen(prefilledInputTextProvider, (_, words) {
        if (words != null) order.add('shown');
      });
      await ask(container.read(appIntentCoordinatorProvider.notifier));
      check(order).deepEquals(['closed', 'shown']);
    });
  }
}

final class _Launcher extends VoiceCallLauncher {
  _Launcher(super.ref, this.onLaunch);

  final void Function() onLaunch;

  @override
  Future<void> launch({
    required bool startNewConversation,
    Object? agreed,
  }) async => onLaunch();
}

final class _NoModels extends Models {
  @override
  Future<List<Model>> build() async => const [];
}
