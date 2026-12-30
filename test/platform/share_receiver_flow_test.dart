import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit/features/chat/services/file_attachment_service.dart';
import 'package:conduit/features/navigation/providers/conversation_selection_provider.dart';
import 'package:conduit/platform/flutter_key_value_store.dart';
import 'package:conduit/platform/share_receiver_service.dart';
import 'package:conduit/platform/way_to_chat.dart';
import 'package:conduit/shared/services/navigation_service.dart';
import 'package:conduit_core/features/navigation/providers/chat_opening.dart';
import 'package:conduit_core/features/navigation/providers/front_requests.dart';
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

  /// What was asked of Android, beside the plugin.
  late List<String> asked;

  /// How often a share was put into a chat, or tried to be.
  late int tries;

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
  Future<void> start(
    WidgetTester tester, {
    bool attachments = true,
    List<String> before = const [],
    Future<void>? staging,
  }) async {
    asked = [];
    android = StreamController();
    addTearDown(android.close);
    // No file is staged there, only the words shared [before] it listened.
    const staged = MethodChannel('conduit/share_receiver_text');
    final messenger = tester.binding.defaultBinaryMessenger
      ..setMockMethodCallHandler(
        staged,
        (call) async {
          asked.add(call.method);
          if (call.method == 'takeSharedTexts') return before;
          await staging;
          return null;
        },
      );
    addTearDown(() => messenger.setMockMethodCallHandler(staged, null));
    ReceiveSharingIntent.setMockValues(
      initialMedia: const [],
      mediaStream: android.stream,
    );
    final router = GoRouter(
      navigatorKey: NavigationService.navigatorKey,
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
        if (!attachments)
          fileAttachmentServiceProvider.overrideWith((_) => null),
        conversationSelectionProvider.overrideWith(
          () => _Selection(() => tries++),
        ),
      ],
    );
    addTearDown(container.dispose);
    box = [];
    tries = 0;
    container
      ..listen(prefilledInputTextProvider, (_, words) {
        if (words != null) box.add(words);
      })
      ..read(shareReceiverInitializerProvider);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: WidgetsApp.router(
          routerConfig: router,
          color: const Color(0xFF000000),
        ),
      ),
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

    // One shared later joins them, as nothing was sent.
    await share(tester, 'Third, the net list.');
    await tester.pump(const Duration(seconds: 1));
    check(box.last).endsWith('Second, the lamp list.\n\nThird, the net list.');
  });

  testWidgets('texts shared before the app listened are all in one new chat', (
    tester,
  ) async {
    final staging = Completer<void>();
    await start(
      tester,
      before: ['First, the tide list.', 'Second, the lamp list.'],
      staging: staging.future,
    );
    // As soon as the app listens, whatever it still looks for: Android keeps
    // what is shared until then.
    check(asked).contains('takeSharedTexts');
    // One that comes while it still starts goes behind them.
    await share(tester, 'Third, the net list.');
    staging.complete();
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 1));
    check(container.read(activeConversationProvider)).isNull();
    check(box.last).equals(
      'First, the tide list.\n\nSecond, the lamp list.\n\n'
      'Third, the net list.',
    );
  });

  testWidgets('a share that has to be tried again keeps its place meanwhile', (
    tester,
  ) async {
    await start(tester, attachments: false);
    final requests = container.read(frontRequestsProvider);
    android.add([
      SharedMediaFile(path: '/shared/tides.pdf', type: SharedMediaType.file),
    ]);
    // Tried every 300 ms, and never taken: nothing can take a file here.
    await tester.pump(const Duration(milliseconds: 100));
    for (var i = 0; i < 40; i++) {
      await tester.pump(const Duration(milliseconds: 50));
      check(because: 'after ${i * 50} ms', requests.sharesComing).isTrue();
    }
    check(tries).isGreaterThan(3);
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

  testWidgets('a notification tapped while a shared link opens its chat comes '
      'up after it, and not over a chat the user opens meanwhile', (
    tester,
  ) async {
    for (final chosen in [false, true]) {
      await start(tester);
      final link = Completer<SharedLinkOpening>();
      final chats =
          container.read(conversationSelectionProvider.notifier) as _Selection
            ..link = link.future;
      await share(tester, 'https://tides.example/c/11111111-2222-4333-8444-555555555555');
      bool? up;
      unawaited(
        comesUp(
          container.read,
          askForFront(container.read),
        ).then((comes) => up = comes),
      );
      await tester.pump(const Duration(milliseconds: 100));
      check(up).isNull();
      chats.cancel();
      container
          .read(activeConversationProvider.notifier)
          .set(_chat(chosen ? 'another' : 'linked'));
      link.complete(
        chosen ? SharedLinkOpening.canceled : SharedLinkOpening.opened,
      );
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      check(because: '$chosen', up).equals(!chosen);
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

/// Each share puts away a chat that is still loading before it goes on.
final class _Selection extends ConversationSelection {
  _Selection(this.onCancel);

  final void Function() onCancel;

  /// What comes of a shared link, once it is known.
  Future<SharedLinkOpening> link = Completer<SharedLinkOpening>().future;

  @override
  Future<SharedLinkOpening> selectLink(
    ChatLink _, {
    ChatOpenAttempt? page,
  }) => link;

  @override
  void cancel() {
    onCancel();
    super.cancel();
  }
}

final class _OpenChat extends ActiveConversationNotifier {
  @override
  Conversation? build() => _chat('c1');
}
