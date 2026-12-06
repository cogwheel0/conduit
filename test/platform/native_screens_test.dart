import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit/platform/conduit_platform_apis.g.dart';
import 'package:conduit/platform/native_screens.dart';
import 'package:conduit_core/conduit_core.dart'
    show AppLifecyclePhase, CoverableAppLifecycle;
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/testing.dart' show FakeAppLifecycle;
import 'package:flutter/foundation.dart' show ValueNotifier;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' show RouteInformation;
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:mocktail/mocktail.dart';

class _MockScreenApi extends Mock implements NativeScreenHostApi {}

/// The router's route information, which also notifies when it only
/// refreshes.
class _Routes extends ValueNotifier<RouteInformation> {
  _Routes(super.value);

  void refresh() => notifyListeners();
}

Conversation _chat(String id) => Conversation(
  id: id,
  title: 'Tide tables',
  createdAt: DateTime.utc(2026, 1, 1),
  updatedAt: DateTime.utc(2026, 1, 1),
);

void main() {
  setUpAll(() {
    registerFallbackValue(
      PlatformNativeScreenRequest(screen: PlatformNativeScreen.placeholder),
    );
  });

  late _MockScreenApi api;
  late List<Conversation> listed;
  late List<String> opened;
  late int gone;
  late int fellBack;
  late List<String> shared;

  setUp(() {
    api = _MockScreenApi();
    listed = [_chat('chat-ebb'), _chat('chat-flood')];
    opened = [];
    gone = 0;
    fellBack = 0;
    shared = [];
  });

  Future<NativeScreenOutcome> present() => NativeScreens(api: api).present(
    NativeScreen.placeholder,
    // As the core's resolveHandedBackChat finds a listed one, asked once the
    // screen is gone.
    resolveChat: (id) => listed.where((chat) => chat.id == id).firstOrNull,
    openChat: (chat) async => opened.add(chat.id),
    cannotOpen: () => gone++,
    shareChat: (chat) async => shared.add(chat.id),
    orElse: () async => fellBack++,
  );

  void answer(PlatformNativeScreenExit exit, {String? chatId}) {
    when(() => api.present(any())).thenAnswer(
      (_) async => PlatformNativeScreenResult(exit: exit, chatId: chatId),
    );
  }

  test('asks for the screen by name and opens the chat it picks', () async {
    answer(PlatformNativeScreenExit.openChat, chatId: 'chat-flood');

    final outcome = await present();

    final request =
        verify(() => api.present(captureAny())).captured.single
            as PlatformNativeScreenRequest;
    check(request.screen).equals(PlatformNativeScreen.placeholder);
    check(outcome)
        .isA<NativeScreenOpensChat>()
        .has((it) => it.chatId, 'chatId')
        .equals('chat-flood');
    check(opened).deepEquals(['chat-flood']);
    check(gone).equals(0);
    check(fellBack).equals(0);
  });

  test('a chat handed back to share is shared once the screen has gone, '
      'and opens nothing', () async {
    answer(PlatformNativeScreenExit.shareChat, chatId: 'chat-ebb');

    check(await present())
        .isA<NativeScreenSharesChat>()
        .has((it) => it.chatId, 'chatId')
        .equals('chat-ebb');
    check(shared).deepEquals(['chat-ebb']);
    check(opened).isEmpty();

    // Gone meanwhile: nothing to share, and Flutter says so.
    answer(PlatformNativeScreenExit.shareChat, chatId: 'chat-gone');
    await present();
    check(shared).deepEquals(['chat-ebb']);
    check(gone).equals(1);
  });

  group('Flutter going somewhere while a screen is up', () {
    RouteInformation to(String location, [Object? state]) =>
        RouteInformation(uri: Uri.parse(location), state: state);

    test('takes the screen away for a go, a push or a location the platform '
        'reports, the page already shown included, and not for the router '
        'redrawing its pages', () {
      final restore = RouteInformationState<void>(
        type: NavigatingType.restore,
        baseRouteMatchList: RouteMatchList.empty,
      );
      final push = RouteInformationState<void>(
        type: NavigatingType.push,
        baseRouteMatchList: RouteMatchList.empty,
        completer: Completer<void>(),
      );

      check(
        routeChangeClosesNativeScreen(to('/chat', RouteInformationState.go())),
      ).isTrue();
      check(routeChangeClosesNativeScreen(to('/notes/n1', push))).isTrue();
      check(
        because: 'a link the platform delivers',
        routeChangeClosesNativeScreen(to('/chat')),
      ).isTrue();
      check(routeChangeClosesNativeScreen(to('/chat', restore))).isFalse();
    });

    test('dismisses only while a screen is up', () async {
      final routes = _Routes(to('/chat', RouteInformationState.go()));
      addTearDown(routes.dispose);
      when(() => api.dismiss()).thenAnswer((_) async {});
      final shownBy = Completer<PlatformNativeScreenResult>();
      var asked = 0;
      // iOS shows one screen at a time and refuses a second request.
      when(() => api.present(any())).thenAnswer(
        (_) => asked++ == 0
            ? shownBy.future
            : Future.value(
                PlatformNativeScreenResult(
                  exit: PlatformNativeScreenExit.unavailable,
                ),
              ),
      );
      final screens = NativeScreens(api: api)..followRoutes(routes);

      // Before any screen: nothing to take away.
      routes.value = to('/chat', RouteInformationState.go());
      verifyNever(() => api.dismiss());

      final showing = screens.present(
        NativeScreen.archivedChats,
        resolveChat: (_) => null,
        openChat: (_) async {},
        cannotOpen: () {},
      );
      // A second tap while the screen is up asks iOS for nothing and falls
      // back to nothing, and the screen it left up can still be taken away.
      var secondFellBack = 0;
      final second = await screens.present(
        NativeScreen.archivedChats,
        resolveChat: (_) => null,
        openChat: (_) async {},
        cannotOpen: () {},
        orElse: () async => secondFellBack++,
      );
      check(second).isA<NativeScreenClosed>();
      check((asked, secondFellBack)).equals((1, 0));

      // The router refreshing (a redirect check) notifies with the route
      // it already had: nothing went anywhere.
      routes.refresh();
      verifyNever(() => api.dismiss());

      // A notification opens a chat on the chat page under the screen.
      routes.value = to('/chat', RouteInformationState.go());
      verify(() => api.dismiss()).called(1);

      shownBy.complete(
        PlatformNativeScreenResult(exit: PlatformNativeScreenExit.closed),
      );
      check(await showing).isA<NativeScreenClosed>();
      routes.value = to('/notes', RouteInformationState.go());
      verifyNever(() => api.dismiss());
    });
  });

  test('a chat that cannot open once the screen has gone opens nothing '
      'and says so', () async {
    when(() => api.present(any())).thenAnswer((_) async {
      // Deleted elsewhere while the native screen was up.
      listed = [_chat('chat-ebb')];
      return PlatformNativeScreenResult(
        exit: PlatformNativeScreenExit.openChat,
        chatId: 'chat-flood',
      );
    });

    check(await present()).isA<NativeScreenOpensChat>();
    check(opened).isEmpty();
    check(gone).equals(1);
  });

  test(
    'going back, or a pick without a chat, leaves Flutter as it was',
    () async {
      answer(PlatformNativeScreenExit.closed);
      check(await present()).isA<NativeScreenClosed>();

      answer(PlatformNativeScreenExit.openChat);
      check(await present()).isA<NativeScreenClosed>();

      check(opened).isEmpty();
      check(gone).equals(0);
      check(fellBack).equals(0);
    },
  );

  test('the app stays in front under the screen, and hears from iOS how '
      'the window stands meanwhile', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    final view = FakeAppLifecycle();
    final app = CoverableAppLifecycle(view);
    final screens = NativeScreens(api: api)..attach(app);
    addTearDown(() async {
      NativeScreenFlutterApi.setUp(null);
      await app.dispose();
      await view.dispose();
    });
    final seen = <AppLifecyclePhase>[];
    app.changes.listen(seen.add);
    when(() => api.present(any())).thenAnswer((_) async {
      check(app.isCovered).isTrue();
      // Flutter's view leaves the window, the window goes to the background
      // and comes back, then the screen goes and Flutter has its view back.
      view.emit(AppLifecyclePhase.paused);
      check(app.current).equals(AppLifecyclePhase.resumed);
      screens
        ..sceneActivationChanged(PlatformSceneActivation.foregroundInactive)
        ..sceneActivationChanged(PlatformSceneActivation.background)
        ..sceneActivationChanged(PlatformSceneActivation.foregroundInactive)
        ..sceneActivationChanged(PlatformSceneActivation.foregroundActive);
      view.emit(AppLifecyclePhase.resumed);
      return PlatformNativeScreenResult(exit: PlatformNativeScreenExit.closed);
    });

    await screens.present(
      NativeScreen.placeholder,
      resolveChat: (_) => null,
      openChat: (_) async {},
      cannotOpen: () {},
    );

    check(app.isCovered).isFalse();
    check(seen).deepEquals([
      AppLifecyclePhase.inactive,
      AppLifecyclePhase.paused,
      AppLifecyclePhase.inactive,
      AppLifecyclePhase.resumed,
    ]);
  });

  test('a build without the screen, or no platform side, is unavailable, '
      'and the Flutter screen opens instead', () async {
    answer(PlatformNativeScreenExit.unavailable);
    check(await present()).isA<NativeScreenUnavailable>();
    check(fellBack).equals(1);

    when(() => api.present(any()))
        .thenThrow(PlatformException(code: 'channel-error'));
    check(await present()).isA<NativeScreenUnavailable>();
    check(fellBack).equals(2);

    check(opened).isEmpty();
    check(gone).equals(0);
  });
}
