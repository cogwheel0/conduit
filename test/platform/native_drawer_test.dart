import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit/platform/conduit_platform_apis.g.dart';
import 'package:conduit/platform/native_drawer.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter/foundation.dart' show ValueNotifier;
import 'package:flutter/widgets.dart' show RouteInformation, TextDirection;
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:mocktail/mocktail.dart';

class _MockDrawerApi extends Mock implements NativeDrawerHostApi {}

Conversation _chat(String id) => Conversation(
  id: id,
  title: 'Tide tables',
  createdAt: DateTime.utc(2026, 1, 1),
  updatedAt: DateTime.utc(2026, 1, 1),
);

typedef _Outcome = PlatformNativeDrawerHandOffOutcome;
typedef _Kind = PlatformNativeDrawerHandOffKind;

void main() {
  setUpAll(() {
    registerFallbackValue(
      PlatformNativeDrawerRequest(
        content: PlatformNativeDrawerContent.placeholder,
        rightToLeft: false,
      ),
    );
  });

  late _MockDrawerApi api;
  late NativeDrawer drawer;
  late List<String> did;

  setUp(() {
    api = _MockDrawerApi();
    when(() => api.open(any())).thenAnswer((_) async => true);
    when(() => api.dragStarted(any())).thenAnswer((_) async => true);
    when(() => api.close()).thenAnswer((_) async {});
    drawer = NativeDrawer(api: api);
    did = [];
  });

  NativeDrawerHandOffs handOffs({
    FutureOr<Conversation?> Function(String id)? resolveChat,
    _Outcome opened = _Outcome.committed,
    Future<bool> Function()? newChat,
    Object? Function()? whereShown,
  }) => NativeDrawerHandOffs(
    resolveChat:
        resolveChat ?? (id) => id == 'chat-ebb' ? _chat('chat-ebb') : null,
    openChat: (chat) async {
      did.add('open ${chat.id}');
      return opened;
    },
    cannotOpen: () => did.add('cannot open'),
    newChat:
        newChat ??
        () async {
          did.add('new chat');
          return true;
        },
    openSettings: () => did.add('settings'),
    whereShown: whereShown,
  );

  Future<_Outcome> handOff(_Kind kind, [String? id]) =>
      drawer.handOff(PlatformNativeDrawerHandOff(kind: kind, id: id));

  group('hand-offs', () {
    test('a chat opens and answers as the selection went; one not here '
        'fails and says so', () async {
      for (final outcome in [
        _Outcome.committed,
        _Outcome.cancelled,
        _Outcome.failed,
      ]) {
        drawer.handOffs = handOffs(opened: outcome);
        check(await handOff(_Kind.openChat, 'chat-ebb')).equals(outcome);
      }
      check(await handOff(_Kind.openChat, 'chat-gone')).equals(_Outcome.failed);
      check(did).deepEquals([
        'open chat-ebb',
        'open chat-ebb',
        'open chat-ebb',
        'cannot open',
      ]);
    });

    test(
      'a lookup that waits is dropped once the person went elsewhere',
      () async {
        final lookup = Completer<Conversation?>();
        var shown = 'chat page';
        drawer.handOffs = handOffs(
          resolveChat: (_) => lookup.future,
          whereShown: () => shown,
        );

        final answer = handOff(_Kind.openChat, 'chat-far');
        shown = 'notes page';
        lookup.complete(_chat('chat-far'));

        check(await answer).equals(_Outcome.cancelled);
        check(did).isEmpty();
      },
    );

    test('New Chat commits, and fails when none started; a throw fails and '
        'says so', () async {
      drawer.handOffs = handOffs();
      check(await handOff(_Kind.newChat)).equals(_Outcome.committed);
      drawer.handOffs = handOffs(newChat: () async => false);
      check(await handOff(_Kind.newChat)).equals(_Outcome.failed);
      drawer.handOffs = handOffs(newChat: () async => throw StateError('x'));
      check(await handOff(_Kind.newChat)).equals(_Outcome.failed);
      // A lookup that throws fails the same way: the drawer goes, so the
      // app says why.
      drawer.handOffs = handOffs(resolveChat: (_) => throw StateError('x'));
      check(await handOff(_Kind.openChat, 'chat-ebb')).equals(_Outcome.failed);
      check(did).deepEquals(['new chat', 'cannot open', 'cannot open']);
    });

    test('Settings opens once the drawer has gone, unless the person went '
        'elsewhere meanwhile', () async {
      var shown = 'chat page';
      drawer.handOffs = handOffs(whereShown: () => shown);
      for (final elsewhere in [false, true]) {
        drawer.open(TextDirection.ltr);

        final answer = handOff(_Kind.openSettings);
        await untilCalled(() => api.close());
        check(did).length.equals(elsewhere ? 1 : 0);
        // A notification opened another page while the drawer slid away.
        if (elsewhere) shown = 'notes page';
        drawer.closed();

        check(await answer)
            .equals(elsewhere ? _Outcome.cancelled : _Outcome.committed);
        clearInteractions(api);
      }
      check(did).deepEquals(['settings']);
    });

    test('a folder and a destination are not supported yet, and nothing '
        'happens without a page to hand off to', () async {
      drawer.handOffs = handOffs();
      check(await handOff(_Kind.openFolder, 'folder-1'))
          .equals(_Outcome.unsupported);
      check(await handOff(_Kind.openDestination, 'notes'))
          .equals(_Outcome.unsupported);
      drawer.handOffs = null;
      check(await handOff(_Kind.newChat)).equals(_Outcome.failed);
      check(did).isEmpty();
    });
  });

  test('a drawer iOS cannot show is not open, and its drag sends nothing', () {
    fakeAsync((async) {
      when(() => api.dragStarted(any())).thenAnswer((_) async => false);

      drawer.dragStarted(TextDirection.ltr);
      check(drawer.isOpen).isTrue();
      async.flushMicrotasks();

      check(drawer.isOpen).isFalse();
      drawer.dragMoved(40, Duration.zero);
      drawer.dragEnded(0);
      verifyNever(() => api.dragMoved(any(), any()));
      verifyNever(() => api.dragEnded(any()));
    });
  });

  test('going somewhere while it is up closes it, and the router redrawing '
      'its pages does not', () async {
    final routes = _Routes(RouteInformation(uri: Uri.parse('/chat')));
    addTearDown(routes.dispose);
    drawer.followRoutes(routes);
    drawer.open(TextDirection.ltr);

    routes.value = RouteInformation(
      uri: Uri.parse('/chat'),
      state: RouteInformationState<void>(
        type: NavigatingType.restore,
        baseRouteMatchList: RouteMatchList.empty,
      ),
    );
    routes.refresh();
    verifyNever(() => api.close());

    routes.value = RouteInformation(uri: Uri.parse('/chat'));
    verify(() => api.close()).called(1);

    drawer.closed();
    routes.value = RouteInformation(uri: Uri.parse('/notes'));
    verifyNever(() => api.close());
  });
}

/// The router's route information, which also notifies when it only
/// refreshes.
class _Routes extends ValueNotifier<RouteInformation> {
  _Routes(super.value);

  void refresh() => notifyListeners();
}
