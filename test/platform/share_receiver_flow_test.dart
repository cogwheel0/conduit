import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit/platform/flutter_key_value_store.dart';
import 'package:conduit/platform/share_receiver_service.dart';
import 'package:conduit/platform/way_to_chat.dart';
import 'package:conduit/shared/services/navigation_service.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/chat_entry_readiness_providers.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:receive_sharing_intent/receive_sharing_intent.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/attached_router.dart';

const _model = Model(id: 'finch', name: 'Finch');

/// What is shared to the app, from Android's hand to the message box.
void main() {
  late StreamController<List<SharedMediaFile>> android;
  late ProviderContainer container;
  late List<String> box;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    PreferencesStore.debugOverride(await FlutterKeyValueStore.load());
    debugShareReceiverOnAndroid = true;
  });
  tearDown(() {
    PreferencesStore.debugReset();
    debugShareReceiverOnAndroid = false;
  });

  /// The app in an open chat, listening for shares.
  Future<void> start(WidgetTester tester) async {
    android = StreamController();
    addTearDown(android.close);
    // Nothing is staged there: shared words come by the plugin alone.
    const staged = MethodChannel('conduit/share_receiver_text');
    final messenger = tester.binding.defaultBinaryMessenger
      ..setMockMethodCallHandler(staged, (_) async => null);
    addTearDown(() => messenger.setMockMethodCallHandler(staged, null));
    ReceiveSharingIntent.setMockValues(
      initialMedia: const [],
      mediaStream: android.stream,
    );
    final router = GoRouter(
      initialLocation: Routes.chat,
      routes: [GoRoute(path: Routes.chat, builder: (_, _) => const SizedBox())],
    );
    addTearDown(router.dispose);
    attachRouterForTest(router);
    container = ProviderContainer(
      overrides: [
        apiServiceProvider.overrideWithValue(null),
        appDatabaseProvider.overrideWithValue(null),
        reviewerModeProvider.overrideWithValue(false),
        currentUserProvider2.overrideWithValue(null),
        chatEntryReadyProvider.overrideWithValue(true),
        selectedModelProvider.overrideWithValue(_model),
        defaultModelProvider.overrideWith((_) async => _model),
        activeConversationProvider.overrideWith(_OpenChat.new),
      ],
    );
    addTearDown(container.dispose);
    box = [];
    container
      ..listen(prefilledInputTextProvider, (_, words) {
        if (words != null) box.add(words);
      })
      ..read(shareReceiverInitializerProvider);
    await tester.pumpWidget(
      WidgetsApp.router(routerConfig: router, color: const Color(0xFF000000)),
    );
    await tester.pump(const Duration(seconds: 1));
  }

  Future<void> share(WidgetTester tester, String words) async {
    android.add([SharedMediaFile(path: words, type: SharedMediaType.text)]);
    await tester.pump(const Duration(milliseconds: 500));
  }

  /// A dialog with typed words, until the function returned is called.
  void Function() dialog() {
    var open = true;
    bool holds() => open;
    NavigationService.unsavedHolders.add(holds);
    addTearDown(() => NavigationService.unsavedHolders.remove(holds));
    return () => open = false;
  }

  testWidgets('two texts shared behind a dialog are both in one new chat', (
    tester,
  ) async {
    await start(tester);
    final close = dialog();
    await share(tester, 'First, the tide list.');
    await share(tester, 'Second, the lamp list.');
    check(box).isEmpty();
    check(container.read(activeConversationProvider)).isNotNull();

    close();
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 1));
    check(container.read(activeConversationProvider)).isNull();
    check(box.last).equals('First, the tide list.\n\nSecond, the lamp list.');

    // One shared later, on its own, has a new chat of its own.
    await share(tester, 'Third, the net list.');
    await tester.pump(const Duration(seconds: 1));
    check(box.last).equals('Third, the net list.');
  });

  testWidgets('a notification tapped after two shares comes up after them, and '
      'not over another chat the user chose first', (tester) async {
    for (final chosen in [false, true]) {
      await start(tester);
      final close = dialog();
      await share(tester, 'First, the tide list.');
      await share(tester, 'Second, the lamp list.');
      bool? up;
      List<String>? before;
      unawaited(
        comesUp(container.read, askForFront(container.read)).then((comes) {
          up = comes;
          before = [...box];
        }),
      );
      await tester.pump(const Duration(milliseconds: 500));
      check(up).isNull();
      if (chosen) {
        container
            .read(activeConversationProvider.notifier)
            .set(_chat('another'));
      }
      close();
      for (var i = 0; i < 40; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      check(because: '$chosen', up).equals(!chosen);
      check(before!.last).endsWith('Second, the lamp list.');
      await tester.pumpWidget(const SizedBox());
      container.dispose();
    }
  });
}

Conversation _chat(String id) => Conversation(
  id: id,
  title: 'Harbour',
  createdAt: DateTime.utc(2026, 12, 1),
  updatedAt: DateTime.utc(2026, 12, 1),
);

final class _OpenChat extends ActiveConversationNotifier {
  @override
  Conversation? build() => _chat('c1');
}
