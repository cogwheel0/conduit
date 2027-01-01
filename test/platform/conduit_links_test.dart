import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit/features/chat/voice_call/presentation/voice_call_launcher.dart';
import 'package:conduit/features/navigation/providers/conversation_selection_provider.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/app_localizations_en.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/platform/conduit_links.dart';
import 'package:conduit/platform/flutter_key_value_store.dart';
import 'package:conduit/platform/home_widget_service.dart';
import 'package:conduit/platform/way_to_chat.dart';
import 'package:conduit/shared/services/navigation_service.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit_core/features/navigation/providers/chat_opening.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/composer/launch_hold.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/navigation/providers/front_requests.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/chat_entry_readiness_providers.dart';
import 'package:conduit_core/providers/chat_picks_session.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/attached_router.dart';

const _model = Model(id: 'finch', name: 'Finch');
const _server = ServerConfig(
  id: 'home',
  name: 'Home',
  url: 'https://home.example.invalid',
);

class _Selection extends ConversationSelection {
  final asked = <String>[];
  var opening = SharedLinkOpening.opened;

  @override
  Future<SharedLinkOpening> selectById(
    String chatId, {
    ChatOpenAttempt? page,
  }) async {
    asked.add(chatId);
    return opening;
  }
}

/// Whether the account's chats can be used yet.
class _Ready extends Notifier<bool> {
  _Ready(this.first);

  final bool first;

  @override
  bool build() => first;

  void now() => state = true;
}

/// A call that fails for a reason of its own, once [fails] says so.
final class _FailingCall extends VoiceCallLauncher {
  _FailingCall(super.ref) {
    fails = Completer();
  }

  static late Completer<void> fails;

  @override
  Future<void> launch({
    required bool startNewConversation,
    Object? agreed,
    FrontRequest? asked,
    bool byAssistant = false,
  }) async {
    await fails.future;
    throw StateError('No microphone.');
  }
}

class _NoModels extends Models {
  @override
  Future<List<Model>> build() async => const [];
}

void main() {
  late _Selection selection;
  late ProviderContainer container;
  late NotifierProvider<_Ready, bool> ready;
  late ConduitLinks links;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    PreferencesStore.debugOverride(await FlutterKeyValueStore.load());
  });
  tearDown(PreferencesStore.debugReset);

  /// The app with Settings over the chat, its account signed in or not yet.
  Future<void> start(
    WidgetTester tester, {
    required bool signedIn,
    VoiceCallLauncher Function(Ref ref)? launcher,
  }) async {
    ready = NotifierProvider(() => _Ready(signedIn));
    final router = GoRouter(
      navigatorKey: NavigationService.navigatorKey,
      initialLocation: Routes.profile,
      routes: [
        for (final path in [Routes.chat, Routes.profile, Routes.notes])
          GoRoute(
            path: path,
            builder: (_, _) => const Scaffold(body: SizedBox.expand()),
          ),
      ],
    );
    addTearDown(router.dispose);
    attachRouterForTest(router);
    container = ProviderContainer(
      overrides: [
        apiServiceProvider.overrideWithValue(null),
        activeServerProvider.overrideWith((_) async => _server),
        appDatabaseProvider.overrideWithValue(null),
        reviewerModeProvider.overrideWithValue(false),
        currentUserProvider2.overrideWithValue(null),
        chatEntryReadyProvider.overrideWith((ref) => ref.watch(ready)),
        defaultModelProvider.overrideWith((_) async => _model),
        modelsProvider.overrideWith(_NoModels.new),
        if (launcher != null) voiceCallLauncherProvider.overrideWith(launcher),
        conversationSelectionProvider.overrideWith(
          () => selection = _Selection(),
        ),
      ],
    );
    addTearDown(container.dispose);
    container
      ..listen(prefilledInputTextProvider, (_, _) {})
      ..read(conversationSelectionProvider);
    await container.read(activeServerProvider.future);
    links = container.read(conduitLinksProvider);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp.router(
          theme: AppTheme.light(TweakcnThemes.conduit),
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          routerConfig: router,
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  testWidgets('a link that starts the app opens its chat once the account is '
      'there', (tester) async {
    await start(tester, signedIn: false);
    links.open('conduit://chat/c1');
    await settle(tester);
    check(selection.asked).isEmpty();
    container.read(ready.notifier).now();
    await settle(tester);
    check(selection.asked).deepEquals(['c1']);
    check(NavigationService.currentRoute).equals(Routes.chat);
  });

  testWidgets('a link opens its chat with another page open, and one that '
      'came before the account waits for it', (tester) async {
    await start(tester, signedIn: true);
    links.open('conduit://chat/c1');
    await settle(tester);
    check(selection.asked).deepEquals(['c1']);
    check(NavigationService.currentRoute).equals(Routes.chat);
    check(container.read(launchHoldProvider).lasts).isFalse();

    await start(tester, signedIn: false);
    links.open('conduit://chat/c2');
    await settle(tester);
    check(selection.asked).isEmpty();
    container.read(ready.notifier).now();
    await settle(tester);
    check(selection.asked).deepEquals(['c2']);
  });

  testWidgets('a link to a chat waits for something half written', (
    tester,
  ) async {
    await start(tester, signedIn: true);
    var held = true;
    bool holds() => held;
    NavigationService.unsavedHolders.add(holds);
    addTearDown(() => NavigationService.unsavedHolders.remove(holds));
    links.open('conduit://chat/c1');
    await settle(tester);
    check(selection.asked).isEmpty();
    held = false;
    await settle(tester);
    check(selection.asked).deepEquals(['c1']);

    // Another chat chosen after the dialog closed is not taken away again.
    held = true;
    links.open('conduit://chat/c2');
    await settle(tester);
    held = false;
    selection.cancel();
    await settle(tester);
    check(selection.asked).deepEquals(['c1']);
    // The line about it goes by itself.
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
  });

  testWidgets('a link waits for a sign-in up to ten minutes, and gives way to '
      'a chat or page somebody opens meanwhile', (tester) async {
    void show(String id) => container
        .read(activeConversationProvider.notifier)
        .set(
          Conversation(
            id: id,
            title: 'Finches',
            createdAt: DateTime.utc(2026, 12, 1),
            updatedAt: DateTime.utc(2026, 12, 1),
          ),
        );
    void nothing() {}
    for (final (what, before, after, minutes, opens) in [
      ('nine minutes', nothing, nothing, 9, true),
      ('eleven minutes', nothing, nothing, 11, false),
      (
        'the notes',
        nothing,
        () => NavigationService.router.go(Routes.notes),
        1,
        false,
      ),
      ('a chat', nothing, () => show('c2'), 1, false),
      ('a chat open before', () => show('c2'), nothing, 1, true),
    ]) {
      await start(tester, signedIn: false);
      before();
      links.open('conduit://chat/c1');
      await tester.pump(Duration(minutes: minutes));
      after();
      await settle(tester);
      container.read(ready.notifier).now();
      await settle(tester);
      check(because: what, selection.asked).deepEquals([if (opens) 'c1']);
      await tester.pumpWidget(const SizedBox());
    }
  });

  testWidgets('opens its chat, and not what the widget asked for before, when '
      'both waited for the account', (tester) async {
    await start(tester, signedIn: false);
    container
        .read(homeWidgetCoordinatorProvider.notifier)
        .openOnceReady(Uri.parse('conduit://new_chat?homeWidget'));
    links.open('conduit://chat/c1');
    await settle(tester);
    container.read(ready.notifier).now();
    await settle(tester);
    check(selection.asked).deepEquals(['c1']);
    // A new chat of the widget's asks for the keyboard.
    check(container.read(inputFocusTriggerProvider)).equals(0);
  });

  testWidgets('opens its chat, and not what the widget pastes, when it came '
      'while the clipboard was read', (tester) async {
    for (final waited in [false, true]) {
      await start(tester, signedIn: !waited);
      final clipboard = Completer<Object?>();
      final messenger = tester.binding.defaultBinaryMessenger
        ..setMockMethodCallHandler(
          SystemChannels.platform,
          (call) async =>
              call.method == 'Clipboard.getData' ? await clipboard.future : null,
        );
      addTearDown(
        () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
      );
      final widget = container.read(homeWidgetCoordinatorProvider.notifier);
      final paste = Uri.parse('conduit://clipboard?homeWidget');
      unawaited(waited ? widget.openOnceReady(paste) : widget.open(paste));
      if (waited) container.read(ready.notifier).now();
      await settle(tester);
      links.open('conduit://chat/c1');
      await settle(tester);
      clipboard.complete({'text': 'Pasted words'});
      await settle(tester);
      check(because: '$waited', selection.asked).deepEquals(['c1']);
      check(
        because: '$waited',
        container.read(prefilledInputTextProvider),
      ).isNull();
      await tester.pumpWidget(const SizedBox());
    }
  });

  testWidgets('opens its chat, and not the new one for a call of the widget\'s '
      'that fails after it came', (tester) async {
    await start(tester, signedIn: true, launcher: _FailingCall.new);
    unawaited(
      container
          .read(homeWidgetCoordinatorProvider.notifier)
          .open(Uri.parse('conduit://mic?homeWidget')),
    );
    await settle(tester);
    links.open('conduit://chat/c1');
    await settle(tester);
    _FailingCall.fails.complete();
    await settle(tester);
    check(selection.asked).deepEquals(['c1']);
    // A new chat for the widget asks for the keyboard.
    check(container.read(inputFocusTriggerProvider)).equals(0);
    // Nor is the call that nobody waits for any more talked about.
    expect(
      find.text('No microphone.'),
      findsNothing,
    );
  });

  testWidgets('an address nobody takes takes nobody\'s place', (tester) async {
    await start(tester, signedIn: true);
    final widget = container.read(homeWidgetCoordinatorProvider.notifier);
    final waiting = askForFront(container.read);
    final nothing = Uri.parse('conduit://settings?homeWidget');
    await widget.open(nothing);
    unawaited(widget.openOnceReady(nothing));
    await settle(tester);
    check(waiting.isNewest).isTrue();
    links.open('conduit://chat/c1');
    check(waiting.isNewest).isFalse();
    await settle(tester);
  });

  testWidgets('says why its chat does not open, and leaves the page', (
    tester,
  ) async {
    final l10n = AppLocalizationsEn();
    for (final (opening, words) in [
      (SharedLinkOpening.unavailable, l10n.chatLinkUnavailable),
      (
        SharedLinkOpening.offline,
        l10n.chatLinkNotOnDevice('home.example.invalid'),
      ),
    ]) {
      await start(tester, signedIn: true);
      selection.opening = opening;
      links.open('conduit://chat/c1');
      await settle(tester);
      expect(find.text(words), findsOneWidget);
      check(NavigationService.currentRoute).equals(Routes.profile);
      await tester.pumpWidget(const SizedBox());
    }
  });

  testWidgets('a new chat gets the text in its message box, and nothing is '
      'sent', (tester) async {
    for (final cold in [true, false]) {
      await start(tester, signedIn: !cold);
      links.open('conduit://new?q=Hello%20there');
      await settle(tester);
      if (cold) {
        check(container.read(prefilledInputTextProvider)).isNull();
        container.read(ready.notifier).now();
        await settle(tester);
      }
      check(container.read(prefilledInputTextProvider)).equals('Hello there');
      // What another brings goes below it, and into the same new chat.
      final picks = container.read(chatPicksSessionProvider.notifier);
      final chat = picks.conversation;
      links.open('conduit://new?q=Any%20herons');
      await settle(tester);
      check(container.read(prefilledInputTextProvider))
          .equals('Hello there\n\nAny herons');
      check(picks.conversation).identicalTo(chat);
      check(container.read(chatMessagesProvider)).isEmpty();
      check(NavigationService.currentRoute).equals(Routes.chat);
    }
  });

  testWidgets('a link that names something else starts no new chat', (
    tester,
  ) async {
    await start(tester, signedIn: true);
    for (final link in [
      'conduit://settings',
      'conduit://chat/a/b',
      'conduit://chat/../new',
    ]) {
      links.open(link);
      await settle(tester);
      check(
        because: link,
        NavigationService.currentRoute,
      ).equals(Routes.profile);
    }
    check(selection.asked).isEmpty();
    // The widget itself, tapped beside its buttons, still does.
    container
        .read(homeWidgetCoordinatorProvider.notifier)
        .open(Uri.parse('conduit:///'));
    await settle(tester);
    check(NavigationService.currentRoute).equals(Routes.chat);
  });
}
