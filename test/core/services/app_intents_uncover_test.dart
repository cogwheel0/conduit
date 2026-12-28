import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit/core/services/native_sheet_bridge.dart';
import 'package:conduit/features/navigation/providers/conversation_selection_provider.dart';
import 'package:conduit/platform/app_intents_service.dart';
import 'package:conduit/platform/conduit_platform_apis.g.dart';
import 'package:conduit/platform/flutter_key_value_store.dart';
import 'package:conduit/platform/way_to_chat.dart';
import 'package:conduit/shared/services/navigation_service.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/navigation/providers/front_requests.dart';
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

import '../../support/attached_router.dart';
import '../../support/fake_time.dart';

const _model = Model(id: 'finch', name: 'Finch');

/// What Siri, Shortcuts, a widget or a quick action ask for shows in the app
/// itself: on the iPhone Settings, a sheet over it, closes first.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final dismissal = BasicMessageChannel<Object?>(
    'dev.flutter.pigeon.conduit.NativeSheetHostApi.uncover',
    NativeSheetHostApi.pigeonChannelCodec,
  );

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    PreferencesStore.debugOverride(await FlutterKeyValueStore.load());
    NativeSheetBridge.instance.debugIsIOSOverride = true;
    messenger.setMockDecodedMessageHandler<Object?>(
      dismissal,
      (_) async => <Object?>[true],
    );
    final router = GoRouter(
      initialLocation: Routes.chat,
      routes: [GoRoute(path: Routes.chat, builder: (_, _) => const SizedBox())],
    );
    addTearDown(router.dispose);
    attachRouterForTest(router);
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
      ]) {
    test('$what closes the sheet over the app before it shows', () async {
      final order = <String>[];
      messenger.setMockDecodedMessageHandler<Object?>(dismissal, (_) async {
        order.add('closed');
        return <Object?>[true];
      });
      final container = _app((_) => order.add('shown'));
      await ask(container.read(appIntentCoordinatorProvider.notifier));
      // Asked as the request comes, and again before anything shows.
      check(order.toSet()).deepEquals({'closed', 'shown'});
      check(order.indexOf('shown')).equals(order.length - 1);
    });
  }

  test('with something half written open, Shortcuts is told why at once, and '
      'asked again later the chat comes up once', () async {
    var held = true;
    bool holds() => held;
    NavigationService.unsavedHolders.add(holds);
    addTearDown(() => NavigationService.unsavedHolders.remove(holds));
    final shown = <String>[];
    final app = _app((words) => shown.add(words))
        .read(appIntentCoordinatorProvider.notifier);
    for (final (id, ask) in [
      ('ask', () => app.askChat('held-ask', 'Any herons?')),
      ('text', () => app.sendText('held-text', 'Any herons?')),
      ('link', () => app.sendUrl('held-link', 'https://tides.example/week')),
      ('call', () => app.startVoiceCall('held-call')),
    ]) {
      final answers = <PlatformAppIntentResponse>[];
      unawaited(ask().then(answers.add));
      await pumpEventQueue();
      check(because: id, answers).length.equals(1);
      check(because: id, answers.single.success).isFalse();
      check(
        because: id,
        answers.single.error,
      ).equals('Something is still open. Close it first.');
    }
    held = false;
    await pumpEventQueue();
    check(shown).isEmpty();

    check((await app.sendText('again', 'Any herons?')).success).isTrue();
    check(shown).deepEquals(['Any herons?']);
  });

  for (final (what, supersede, comes) in [
    ('the last one asked for comes up', null, ['Any owls?']),
    (
      'none comes up over a notification tapped after them',
      (ProviderContainer app) => app.read(frontRequestsProvider).ask(),
      <String>[],
    ),
    (
      'none comes up once the user opened another chat',
      (ProviderContainer app) =>
          app.read(conversationSelectionProvider.notifier).cancel(),
      <String>[],
    ),
  ]) {
    fakeTimeTest('of what cannot be told that it waits, $what', () async {
      var held = true;
      bool holds() => held;
      NavigationService.unsavedHolders.add(holds);
      addTearDown(() => NavigationService.unsavedHolders.remove(holds));
      final shown = <String>[];
      final container = _app((words) => shown.add(words));
      final app = container.read(appIntentCoordinatorProvider.notifier);
      for (final words in ['Any herons?', 'Any owls?']) {
        unawaited(app.openChatFromExternal(prompt: words));
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      supersede?.call(container);
      held = false;
      await Future<void>.delayed(const Duration(seconds: 1));
      check(shown).deepEquals(comes);
    });
  }

  fakeTimeTest('a chat put away before the wait, as by a sign-in, is no choice '
      "of the user's", () async {
    final container = _app((_) {});
    final request = askForFront(container.read);
    container.read(conversationSelectionProvider.notifier).cancel();
    check(await comesUp(container.read, request)).isTrue();
  });

  fakeTimeTest(
    'what waits comes up after a share that is on its way',
    () async {
      final shown = <String>[];
      final container = _app((words) => shown.add(words));
      final arrived = container.read(frontRequestsProvider).shareComes();
      unawaited(
        container
            .read(appIntentCoordinatorProvider.notifier)
            .openChatFromExternal(prompt: 'Any owls?'),
      );
      await Future<void>.delayed(const Duration(seconds: 1));
      check(shown).isEmpty();
      arrived();
      await Future<void>.delayed(const Duration(seconds: 1));
      check(shown).deepEquals(['Any owls?']);
    },
  );
}

ProviderContainer _app(void Function(String words) onShown) {
  final container = ProviderContainer(
    overrides: [
      apiServiceProvider.overrideWithValue(null),
      appDatabaseProvider.overrideWithValue(null),
      reviewerModeProvider.overrideWithValue(false),
      currentUserProvider2.overrideWithValue(null),
      chatEntryReadyProvider.overrideWithValue(true),
      defaultModelProvider.overrideWith((_) async => _model),
      modelsProvider.overrideWith(_NoModels.new),
    ],
  );
  addTearDown(container.dispose);
  container.listen(prefilledInputTextProvider, (_, words) {
    if (words != null) onShown(words);
  });
  return container;
}

final class _NoModels extends Models {
  @override
  Future<List<Model>> build() async => const [];
}
