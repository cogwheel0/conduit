import 'package:checks/checks.dart';
import 'package:conduit/platform/conduit_platform_apis.g.dart';
import 'package:conduit/platform/native_screens.dart';
import 'package:conduit_core/conduit_core.dart'
    show AppLifecyclePhase, CoverableAppLifecycle;
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/testing.dart' show FakeAppLifecycle;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';

class _MockScreenApi extends Mock implements NativeScreenHostApi {}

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

  setUp(() {
    api = _MockScreenApi();
    listed = [_chat('chat-ebb'), _chat('chat-flood')];
    opened = [];
    gone = 0;
    fellBack = 0;
  });

  Future<NativeScreenOutcome> present() => NativeScreens(api: api).present(
    NativeScreen.placeholder,
    // As the core's handedBackChat finds it, asked once the screen is gone.
    resolveChat: (id) => listed.where((chat) => chat.id == id).firstOrNull,
    openChat: (chat) async => opened.add(chat.id),
    cannotOpen: () => gone++,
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
