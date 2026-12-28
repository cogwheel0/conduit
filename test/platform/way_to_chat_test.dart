import 'dart:async';
import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:conduit/core/services/native_sheet_bridge.dart';
import 'package:conduit/features/chat/voice_call/presentation/voice_call_launcher.dart';
import 'package:conduit/features/chat/voice_mode/chat_voice_mode_controller.dart';
import 'package:conduit/features/chat/widgets/enhanced_image_attachment.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/platform/conduit_platform_apis.g.dart';
import 'package:conduit/platform/share_receiver_service.dart';
import 'package:conduit/platform/way_to_chat.dart';
import 'package:conduit/shared/services/navigation_service.dart';
import 'package:conduit/shared/widgets/adaptive_selection_sheet.dart';
import 'package:conduit/shared/widgets/discard_changes.dart';
import 'package:conduit/shared/widgets/themed_dialogs.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/voice_mode/voice_call_account.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../support/attached_router.dart';

const _model = Model(id: 'finch', name: 'Finch');
const _line = 'Something is still open. Close it first.';

void main() {
  for (final root in [true, false]) {
    final where = root ? 'over the app' : 'in the chat\'s own navigator';

    testWidgets('what holds nothing of the user\'s closes $where', (
      tester,
    ) async {
      final app = await _pumpApp(tester);
      final context = _contextOf(root);
      await tester.runAsync(
        () => showImageFile(
          context,
          fileId: 'heron',
          content: base64Encode(_pixel),
          isSvg: false,
          stillOpen: () => true,
        ),
      );
      unawaited(
        showAdaptiveSelectionSheet<void>(
          context: context,
          builder: (_) => const Text('a choice'),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      check(find.byType(FullScreenImageViewer, skipOffstage: false).evaluate())
          .isNotEmpty();
      check(find.text('a choice').evaluate()).isNotEmpty();

      final shown = revealChatForIncomingShare(app.container);
      await tester.pump(const Duration(seconds: 1));
      await tester.pump(const Duration(seconds: 1));

      check(await shown).isTrue();
      check(find.text('a choice').evaluate()).isEmpty();
      check(find.byType(FullScreenImageViewer).evaluate()).isEmpty();
      check(find.text(_line).evaluate()).isEmpty();
    });

    testWidgets('a page that does not say so stays $where, and what comes '
        'waits for it', (tester) async {
      final app = await _pumpApp(tester);
      unawaited(
        Navigator.of(_contextOf(root)).push(
          MaterialPageRoute<void>(
            builder: (_) => const Scaffold(body: Text('a made page')),
          ),
        ),
      );
      await tester.pumpAndSettle();

      check(await revealChatForIncomingShare(app.container)).isFalse();
      var clear = false;
      unawaited(untilWayToChat()!.then((_) => clear = true));
      await tester.pump(const Duration(seconds: 1));
      check(clear).isFalse();
      check(find.text(_line).evaluate()).length.equals(1);
      check(find.text('a made page').evaluate()).isNotEmpty();

      Navigator.of(_contextOf(root)).pop();
      await tester.pump(const Duration(seconds: 1));
      check(clear).isTrue();
      check(untilWayToChat()).isNull();
      await tester.pumpAndSettle(const Duration(seconds: 1));
    });
  }

  testWidgets('a call does not start under a dialog with typed words, which '
      'keeps them, and starts once it is closed', (tester) async {
    final app = await _pumpApp(tester);
    unawaited(
      ThemedDialogs.promptTextInput(
        _contextOf(true),
        title: 'Rename',
        hintText: 'Name',
      ),
    );
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(EditableText), 'Tide tab');

    Future<void> launch() => app.container
        .read(voiceCallLauncherProvider)
        .launch(startNewConversation: true);
    Object? refused;
    unawaited(launch().catchError((Object error) => refused = error));
    await tester.pumpAndSettle(const Duration(milliseconds: 100));

    check(refused)
        .isA<VoiceCallStartException>()
        .has((e) => e.refusal, 'refusal')
        .equals(VoiceCallRefusal.chatCovered);
    check(app.calls.started).equals(0);
    check(find.text('Tide tab').evaluate()).isNotEmpty();

    Navigator.of(_contextOf(true)).pop();
    await tester.pumpAndSettle();
    unawaited(launch());
    await tester.pumpAndSettle(const Duration(milliseconds: 100));
    check(app.calls.started).equals(1);
  });

  for (final unsaved in [true, false]) {
    testWidgets(
      'on the iPhone a call ${unsaved ? 'leaves Settings with '
                'unsaved changes, which says why' : 'closes Settings first'}',
      (tester) async {
        final messenger = tester.binding.defaultBinaryMessenger;
        final asked = <Object?>[];
        for (final (name, answer) in [
          ('holdsUnsaved', unsaved),
          ('dismiss', true),
        ]) {
          final channel = BasicMessageChannel<Object?>(
            'dev.flutter.pigeon.conduit.NativeSheetHostApi.$name',
            NativeSheetHostApi.pigeonChannelCodec,
          );
          messenger.setMockDecodedMessageHandler<Object?>(channel, (message) {
            asked.add((name, (message as List?)?.first));
            return Future.value(<Object?>[answer]);
          });
          addTearDown(
            () =>
                messenger.setMockDecodedMessageHandler<Object?>(channel, null),
          );
        }
        final app = await _pumpApp(tester);
        final bridge = NativeSheetBridge.instance
          ..debugIsIOSOverride = true
          ..debugSettingsSheetOpen = true;
        addTearDown(
          () => bridge
            ..debugIsIOSOverride = null
            ..debugSettingsSheetOpen = false,
        );
        Object? refused;
        unawaited(
          app.container
              .read(voiceCallLauncherProvider)
              .launch(startNewConversation: true)
              .catchError((Object error) => refused = error),
        );
        await tester.pumpAndSettle(const Duration(seconds: 3));

        check(app.calls.started).equals(unsaved ? 0 : 1);
        check(refused != null).equals(unsaved);
        check(asked.first).equals(('holdsUnsaved', _line));
        check(asked.contains(('dismiss', null))).equals(!unsaved);
      },
    );
  }

  testWidgets('a form with unsaved changes stays; a saved one does not', (
    tester,
  ) async {
    final app = await _pumpApp(tester);
    unawaited(NavigationService.pushTo(Routes.profile));
    await tester.pumpAndSettle();

    app.dirty.value = true;
    await tester.pump();
    check(await clearWayToChat(tell: false)).isFalse();
    check(NavigationService.topMatchedLocation).equals(Routes.profile);

    app.dirty.value = false;
    await tester.pump();
    final shown = revealChatForIncomingShare(app.container);
    await tester.pumpAndSettle(const Duration(milliseconds: 100));
    check(await shown).isTrue();
    check(NavigationService.topMatchedLocation).equals(Routes.chat);
  });
}

BuildContext _contextOf(bool root) =>
    (root ? NavigationService.navigatorKey : NavigationService.chatNavigatorKey)
        .currentState!
        .overlay!
        .context;

typedef _App = ({
  ProviderContainer container,
  _Calls calls,
  ValueNotifier<bool> dirty,
});

Future<_App> _pumpApp(WidgetTester tester) async {
  final calls = _Calls();
  final dirty = ValueNotifier(false);
  addTearDown(dirty.dispose);
  final container = ProviderContainer(
    overrides: [
      authNavigationStateProvider.overrideWithValue(
        AuthNavigationState.authenticated,
      ),
      reviewerModeProvider.overrideWithValue(true),
      apiServiceProvider.overrideWithValue(null),
      selectedModelProvider.overrideWith(_Selected.new),
      socketServiceProvider.overrideWithValue(null),
      chatVoiceModeControllerProvider.overrideWith(() => calls),
    ],
  );
  addTearDown(container.dispose);
  final router = GoRouter(
    navigatorKey: NavigationService.navigatorKey,
    initialLocation: Routes.chat,
    routes: [
      StatefulShellRoute.indexedStack(
        builder: (_, _, shell) => shell,
        branches: [
          StatefulShellBranch(
            navigatorKey: NavigationService.chatNavigatorKey,
            routes: [
              GoRoute(
                path: Routes.chat,
                builder: (_, _) => const Scaffold(body: Text('the chat')),
              ),
            ],
          ),
        ],
      ),
      GoRoute(
        path: Routes.profile,
        builder: (_, _) => ValueListenableBuilder(
          valueListenable: dirty,
          builder: (_, dirty, _) => DiscardChangesScope(
            dirty: dirty,
            child: const Scaffold(body: Text('a form')),
          ),
        ),
      ),
    ],
  );
  addTearDown(router.dispose);
  attachRouterForTest(router);
  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: container,
      child: MaterialApp.router(
        routerConfig: router,
        localizationsDelegates: conduitLocalizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
      ),
    ),
  );
  await tester.pumpAndSettle();
  return (container: container, calls: calls, dirty: dirty);
}

final class _Selected extends SelectedModel {
  @override
  Model? build() => _model;
}

final class _Calls extends ChatVoiceModeController {
  int started = 0;

  @override
  ChatVoiceModeSnapshot build() => const ChatVoiceModeSnapshot();

  @override
  Future<ChatVoiceModeStartResult> start({
    required bool startNewConversation,
    bool Function()? shouldStart,
    Model? admittedModel,
    ChatAccounts? accounts,
    bool? temporary,
    Object? agreed,
  }) async {
    started++;
    state = const ChatVoiceModeSnapshot(phase: ChatVoiceModePhase.listening);
    return ChatVoiceModeStartResult.started;
  }
}

/// A picture of one point.
final _pixel = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==',
);
