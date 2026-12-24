import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit/platform/conduit_platform_apis.g.dart';
import 'package:conduit/platform/native_screens.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:fake_async/fake_async.dart';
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
    resolveChat: (id, {required sharing}) =>
        listed.where((chat) => chat.id == id).firstOrNull,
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

  test('is finished once the chat it hands back is open', () async {
    answer(PlatformNativeScreenExit.openChat, chatId: 'chat-flood');
    final screens = NativeScreens(api: api);
    final events = <String>[];
    screens.pushed.addListener(() => events.add('${screens.pushed.value}'));
    screens.finished.addListener(() => events.add('finished'));
    await screens.present(
      NativeScreen.placeholder,
      resolveChat: (id, {required sharing}) =>
          listed.where((chat) => chat.id == id).firstOrNull,
      openChat: (chat) async => events.add('open'),
      cannotOpen: () {},
    );
    check(events).deepEquals(['true', 'false', 'open', 'finished']);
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
      check(
        because: 'the router reporting the page it shows',
        routeChangeClosesNativeScreen(to('/chat', <Object?, Object?>{})),
      ).isFalse();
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
        resolveChat: (_, {required sharing}) => null,
        openChat: (_) async {},
        cannotOpen: () {},
      );
      // A second tap while the screen is up asks iOS for nothing and falls
      // back to nothing, and the screen it left up can still be taken away.
      var secondFellBack = 0;
      final second = await screens.present(
        NativeScreen.archivedChats,
        resolveChat: (_, {required sharing}) => null,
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
      check(because: 'pushed until iOS answers', screens.pushed.value).isTrue();

      shownBy.complete(
        PlatformNativeScreenResult(exit: PlatformNativeScreenExit.closed),
      );
      check(await showing).isA<NativeScreenClosed>();
      check(screens.pushed.value).isFalse();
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

  group('a chat read after the screen has gone', () {
    // What Flutter shows: its route and how many chats were picked.
    var shownNow = ('/chat', 0);
    var asked = Completer<bool>();
    var reading = Completer<Conversation?>();

    void reset() {
      shownNow = ('/chat', 0);
      asked = Completer<bool>();
      reading = Completer<Conversation?>();
    }

    setUp(reset);

    // A chat past the loaded list, read while the test holds the answer.
    Future<NativeScreenOutcome> presentReading() =>
        NativeScreens(api: api).present(
          NativeScreen.placeholder,
          resolveChat: (id, {required sharing}) {
            asked.complete(sharing);
            return reading.future;
          },
          whereShown: () => shownNow,
          openChat: (chat) async => opened.add(chat.id),
          cannotOpen: () => gone++,
          shareChat: (chat) async => shared.add(chat.id),
        );

    final moves = <String, (String, int) Function((String, int))>{
      'another chat is picked': (at) => (at.$1, at.$2 + 1),
      'the router moves': (at) => ('/notes', at.$2),
    };
    for (final MapEntry(key: moved, value: move) in moves.entries) {
      test('opens and shares nothing, and says nothing, when $moved '
          'meanwhile', () async {
        for (final exit in [
          PlatformNativeScreenExit.openChat,
          PlatformNativeScreenExit.shareChat,
        ]) {
          for (final found in [_chat('chat-deep'), null]) {
            reset();
            answer(exit, chatId: 'chat-deep');
            final presenting = presentReading();
            await asked.future;
            shownNow = move(shownNow);
            reading.complete(found);
            await presenting;
          }
        }
        check(because: 'no "cannot open" over where they are', gone)
            .equals(0);
        check(opened).isEmpty();
        check(shared).isEmpty();
      });
    }

    test('opens, shares, or says it cannot, when nothing moved', () async {
      answer(PlatformNativeScreenExit.openChat, chatId: 'chat-deep');
      reading.complete(_chat('chat-deep'));
      await presentReading();
      check(opened).deepEquals(['chat-deep']);
      check(await asked.future).isFalse();

      reset();
      answer(PlatformNativeScreenExit.shareChat, chatId: 'chat-deep');
      reading.complete(_chat('chat-deep'));
      await presentReading();
      check(shared).deepEquals(['chat-deep']);
      check(because: 'read for sharing', await asked.future).isTrue();

      reset();
      answer(PlatformNativeScreenExit.openChat, chatId: 'chat-gone');
      reading.complete(null);
      await presentReading();
      check(gone).equals(1);
    });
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

  test('says a screen is pushed from the request until iOS answers, once '
      'per request, a refused or second one included', () async {
    final screens = NativeScreens(api: api);
    final seen = <bool>[];
    screens.pushed.addListener(() => seen.add(screens.pushed.value));
    final shown = Completer<PlatformNativeScreenResult>();
    when(() => api.present(any())).thenAnswer((_) => shown.future);
    Future<NativeScreenOutcome> show() => screens.present(
      NativeScreen.archivedChats,
      resolveChat: (_, {required sharing}) => null,
      openChat: (_) async {},
      cannotOpen: () {},
    );

    final first = show();
    check(screens.pushed.value).isTrue();
    // A second tap while it is up changes nothing.
    await show();
    check(seen).deepEquals([true]);
    shown.complete(
      PlatformNativeScreenResult(exit: PlatformNativeScreenExit.closed),
    );
    await first;
    check(seen).deepEquals([true, false]);

    // iOS refuses, or has no handler.
    answer(PlatformNativeScreenExit.unavailable);
    await show();
    when(() => api.present(any()))
        .thenThrow(PlatformException(code: 'channel-error'));
    await show();
    check(seen).deepEquals([true, false, true, false, true, false]);
  });

  test('lets Dart collect under a screen once the host has stopped sending '
      'to it: one frame per pause, none without a screen', () {
    fakeAsync((async) {
      var frames = 0;
      final shown = Completer<PlatformNativeScreenResult>();
      when(() => api.present(any())).thenAnswer((_) => shown.future);
      final screens = NativeScreens(api: api, forceFrame: () => frames++);
      void sends(int count) {
        for (var i = 0; i < count; i++) {
          screens.hostSent();
          async.elapse(NativeScreens.settleAfter ~/ 2);
        }
      }

      sends(1);
      async.elapse(NativeScreens.settleAfter);
      check(because: 'no screen is up', frames).equals(0);

      unawaited(
        screens.present(
          NativeScreen.placeholder,
          resolveChat: (_, {required sharing}) => null,
          openChat: (_) async {},
          cannotOpen: () {},
        ),
      );
      async.flushMicrotasks();
      sends(4);
      check(because: 'still sending', frames).equals(0);
      async.elapse(NativeScreens.settleAfter);
      check(frames).equals(1);
      async.elapse(NativeScreens.settleAfter * 3);
      check(because: 'once per pause', frames).equals(1);

      sends(2);
      async.elapse(NativeScreens.settleAfter);
      check(because: 'the next batch', frames).equals(2);

      screens.hostSent();
      shown.complete(
        PlatformNativeScreenResult(exit: PlatformNativeScreenExit.closed),
      );
      async.flushMicrotasks();
      async.elapse(NativeScreens.settleAfter * 2);
      check(because: 'the screen went before the pause', frames).equals(2);
    });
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
