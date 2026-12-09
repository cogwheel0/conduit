import 'dart:async';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit/platform/conduit_platform_apis.g.dart';
import 'package:conduit/platform/native_drawer.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart'
    show hermesOnlyModeProvider;
import 'package:conduit_core/features/native_screens/native_screen_choice.dart';
import 'package:conduit_core/features/navigation/models/sidebar_navigation_model.dart'
    show SidebarTabId;
import 'package:conduit_core/models/conversation.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter/foundation.dart' show ValueNotifier;
import 'package:flutter/widgets.dart'
    show Color, RouteInformation, SizedBox, TextDirection, WidgetsApp;
import 'package:flutter_riverpod/flutter_riverpod.dart' show ProviderContainer;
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
    registerFallbackValue(_shown());
    registerFallbackValue(
      PlatformNativeDrawerRequest(
        content: PlatformNativeDrawerContent.chatList,
        rightToLeft: false,
        shown: _shown(),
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
    when(() => api.update(any())).thenAnswer((_) async {});
    drawer = NativeDrawer(api: api);
    did = [];
  });

  NativeDrawerHandOffs handOffs({
    FutureOr<Conversation?> Function(String id)? resolveChat,
    FutureOr<Conversation?> Function(String id)? resolveSharedChat,
    _Outcome opened = _Outcome.committed,
    Future<_Outcome> Function()? newChat,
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
          return _Outcome.committed;
        },
    openSettings: () => did.add('settings'),
    openFolder: (id) {
      did.add('folder $id');
      return _Outcome.committed;
    },
    openDestination: (destination) {
      did.add('destination ${destination.name}');
      return _Outcome.committed;
    },
    resolveSharedChat:
        resolveSharedChat ??
        (id) => id == 'chat-ebb' ? _chat('chat-ebb') : null,
    shareChat: (chat) => did.add('share ${chat.id}'),
    openHermesSession: (id) async {
      did.add('hermes $id');
      return opened;
    },
    newHermesChat: () async {
      did.add('new hermes chat');
      return _Outcome.committed;
    },
    selectHistory: (history) => did.add('history ${history.name}'),
    openScheduledAgents: () => did.add('scheduled agents'),
    openHermesBot: (name) async {
      did.add('bot $name');
      return name == 'fern' ? opened : null;
    },
    openHermesRoom: (id) {
      did.add('room $id');
      return _Outcome.committed;
    },
    newHermesRoom: () => did.add('new room'),
    whereShown: whereShown,
  );

  Future<_Outcome> handOff(_Kind kind, [String? id]) =>
      drawer.handOff(PlatformNativeDrawerHandOff(kind: kind, id: id));

  test(
    'the native drawer is the sidebar wherever it is chosen, Hermes as the '
    'only backend too',
    () {
      for (final (hermesOnly, chosen) in [
        (false, true),
        (true, true),
        (false, false),
        (true, false),
      ]) {
        final container = ProviderContainer(
          overrides: [
            hermesOnlyModeProvider.overrideWithValue(hermesOnly),
            nativeScreenChosenProvider(
              chatListScreen,
            ).overrideWithValue(chosen),
          ],
        );
        addTearDown(container.dispose);
        check(
          because: 'Hermes only: $hermesOnly, chosen: $chosen',
          container.read(nativeDrawerChosenProvider),
        ).equals(chosen);
      }
    },
    // The choice is compiled out of a build without native screens.
    skip: kNativeScreensBuilt
        ? false
        : 'needs --dart-define=CONDUIT_NATIVE_SCREENS=true',
  );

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

    test('New Chat commits, and a throw fails and says so', () async {
      drawer.handOffs = handOffs();
      check(await handOff(_Kind.newChat)).equals(_Outcome.committed);
      drawer.handOffs = handOffs(newChat: () async => throw StateError('x'));
      check(await handOff(_Kind.newChat)).equals(_Outcome.failed);
      // A lookup that throws fails the same way: the drawer goes, so the
      // app says why.
      drawer.handOffs = handOffs(resolveChat: (_) => throw StateError('x'));
      check(await handOff(_Kind.openChat, 'chat-ebb')).equals(_Outcome.failed);
      check(did).deepEquals(['new chat', 'cannot open', 'cannot open']);
    });

    // Their sheets present over whatever is on top, and would leave with
    // the drawer: nothing opens until it has gone.
    for (final (kind, opened) in [
      (_Kind.openSettings, 'settings'),
      (_Kind.openScheduledAgents, 'scheduled agents'),
      (_Kind.newHermesRoom, 'new room'),
    ]) {
      test('$opened opens once the drawer has gone, unless the person went '
          'elsewhere meanwhile', () async {
        var shown = 'chat page';
        drawer.handOffs = handOffs(whereShown: () => shown);
        for (final elsewhere in [false, true]) {
          drawer.open(TextDirection.ltr);

          final answer = handOff(kind);
          await untilCalled(() => api.close());
          check(did).length.equals(elsewhere ? 1 : 0);
          // A notification opened another page while the drawer slid away.
          if (elsewhere) shown = 'notes page';
          drawer.closed();

          check(await answer)
              .equals(elsewhere ? _Outcome.cancelled : _Outcome.committed);
          clearInteractions(api);
        }
        check(did).deepEquals([opened]);
      });
    }

    test('Share shows once the drawer has gone, unless the person went '
        'elsewhere meanwhile; a chat the drawer cannot name fails', () async {
      var shown = 'chat page';
      drawer.handOffs = handOffs(whereShown: () => shown);
      for (final elsewhere in [false, true]) {
        drawer.open(TextDirection.ltr);

        final answer = handOff(_Kind.shareChat, 'chat-ebb');
        await untilCalled(() => api.close());
        check(did).length.equals(elsewhere ? 1 : 0);
        if (elsewhere) shown = 'notes page';
        drawer.closed();

        check(await answer)
            .equals(elsewhere ? _Outcome.cancelled : _Outcome.committed);
        clearInteractions(api);
      }
      check(await handOff(_Kind.shareChat)).equals(_Outcome.failed);
      check(did).deepEquals(['share chat-ebb', 'cannot open']);

      // Nor over a page gone to while the chat is looked up.
      final lookup = Completer<Conversation?>();
      shown = 'chat page';
      drawer.handOffs = handOffs(
        resolveSharedChat: (_) {
          shown = 'notes page';
          return lookup.future;
        },
        whereShown: () => shown,
      );
      final late = handOff(_Kind.shareChat, 'chat-far');
      lookup.complete(_chat('chat-far'));
      check(await late).equals(_Outcome.cancelled);
      check(did).deepEquals(['share chat-ebb', 'cannot open']);
    });

    test('a folder and a destination open their pages; one the drawer '
        'cannot name fails and says so, and nothing happens without a page '
        'to hand off to', () async {
      drawer.handOffs = handOffs();
      check(await handOff(_Kind.openFolder, 'folder-1'))
          .equals(_Outcome.committed);
      check(await handOff(_Kind.openDestination, 'notes'))
          .equals(_Outcome.committed);
      check(await handOff(_Kind.openFolder)).equals(_Outcome.failed);
      check(await handOff(_Kind.openDestination, 'chats'))
          .equals(_Outcome.failed);
      check(await handOff(_Kind.openDestination, 'gallery'))
          .equals(_Outcome.failed);
      drawer.handOffs = null;
      check(await handOff(_Kind.newChat)).equals(_Outcome.failed);
      check(did).deepEquals([
        'folder folder-1',
        'destination notes',
        'cannot open',
        'cannot open',
        'cannot open',
      ]);
    });
  });

  group('the Hermes history', () {
    test('a session opens and answers as the open went; one with no id '
        'fails and says so', () async {
      for (final outcome in [_Outcome.committed, _Outcome.cancelled]) {
        drawer.handOffs = handOffs(opened: outcome);
        check(
          await handOff(_Kind.openHermesSession, 'session-tide'),
        ).equals(outcome);
      }
      check(await handOff(_Kind.openHermesSession)).equals(_Outcome.failed);
      check(await handOff(_Kind.newHermesChat)).equals(_Outcome.committed);
      check(did).deepEquals([
        'hermes session-tide',
        'hermes session-tide',
        'cannot open',
        'new hermes chat',
      ]);
    });

    test('the switcher\'s choice reaches the sidebar; a name it does not '
        'know changes nothing', () {
      drawer.handOffs = handOffs();
      drawer.historySelected('hermes');
      drawer.historySelected('chats');
      drawer.historySelected('notes');
      check(did).deepEquals(['history hermes', 'history chats']);
    });

    test('the drawer opens on the history the sidebar shows, and hears '
        'when it changes', () {
      drawer
        ..showDestinations([SidebarTabId.chats, SidebarTabId.hermes])
        ..showHistory(SidebarTabId.hermes)
        ..open(TextDirection.ltr);
      final opened =
          verify(() => api.open(captureAny())).captured.single
              as PlatformNativeDrawerRequest;
      check(opened.shown).equals(
        _shown(
          destinations: ['hermes'],
          histories: ['chats', 'hermes'],
          history: 'hermes',
        ),
      );

      drawer.showHistory(SidebarTabId.chats);
      check(
        verify(() => api.update(captureAny())).captured.single,
      ).equals(
        _shown(destinations: ['hermes'], histories: ['chats', 'hermes']),
      );
    });

    test('a bot, a room, a new room and the Scheduled Agents open as the '
        'Hermes tab opens them; a bot not on the roster, or one or a room '
        'with no name, fails and says so', () async {
      drawer.handOffs = handOffs();
      check(await handOff(_Kind.openHermesBot, 'fern'))
          .equals(_Outcome.committed);
      check(await handOff(_Kind.openHermesBot, 'gone'))
          .equals(_Outcome.failed);
      check(await handOff(_Kind.openHermesBot)).equals(_Outcome.failed);
      check(await handOff(_Kind.openHermesRoom, 'room-1'))
          .equals(_Outcome.committed);
      check(await handOff(_Kind.openHermesRoom)).equals(_Outcome.failed);
      check(await handOff(_Kind.openScheduledAgents))
          .equals(_Outcome.committed);
      check(await handOff(_Kind.newHermesRoom)).equals(_Outcome.committed);
      check(did).deepEquals([
        'bot fern',
        'bot gone',
        'cannot open',
        'cannot open',
        'room room-1',
        'cannot open',
        'scheduled agents',
        'new room',
      ]);
    });

    test('the drawer hears which histories there are and which room is '
        'open', () {
      drawer
        ..showDestinations([SidebarTabId.hermes])
        ..showRoom('room-1')
        ..open(TextDirection.ltr);
      final opened =
          verify(() => api.open(captureAny())).captured.single
              as PlatformNativeDrawerRequest;
      // Hermes alone: no chats history to switch to.
      check(opened.shown).equals(
        _shown(destinations: ['hermes'], histories: ['hermes'], roomId: 'room-1'),
      );

      drawer.showRoom(null);
      check(
        verify(() => api.update(captureAny())).captured.single,
      ).equals(_shown(destinations: ['hermes'], histories: ['hermes']));

      // An account signs in while it is up, and out again.
      drawer
        ..showDestinations([SidebarTabId.chats, SidebarTabId.hermes])
        ..showDestinations([SidebarTabId.hermes]);
      check(verify(() => api.update(captureAny())).captured).deepEquals([
        _shown(destinations: ['hermes'], histories: ['chats', 'hermes']),
        _shown(destinations: ['hermes'], histories: ['hermes']),
      ]);
    });
  });

  test('the archived chats showing in the drawer are said until they go, '
      'or the drawer does', () {
    final heard = <bool>[];
    drawer.archivedShowing.addListener(
      () => heard.add(drawer.archivedShowing.value),
    );
    drawer.open(TextDirection.ltr);
    drawer.archivedShown(true);
    drawer.archivedShown(false);
    drawer.archivedShown(true);
    drawer.closed();
    check(heard).deepEquals([true, false, true, false]);
  });

  group('what Flutter shows', () {
    late _Routes routes;

    setUp(() {
      routes = _Routes(RouteInformation(uri: Uri.parse('/chat')));
      addTearDown(routes.dispose);
      drawer.followRoutes(routes);
    });

    PlatformNativeDrawerShown opened() =>
        (verify(() => api.open(captureAny())).captured.single
                as PlatformNativeDrawerRequest)
            .shown;

    List<PlatformNativeDrawerShown> updates() => [
      for (final shown in verify(() => api.update(captureAny())).captured)
        shown as PlatformNativeDrawerShown,
    ];

    test('the drawer opens knowing the open chat, the destinations, the '
        'profile button\'s image and how the pushed page looks', () {
      drawer
        ..showChat('chat-ebb')
        ..showDestinations([
          SidebarTabId.chats,
          SidebarTabId.hermes,
          SidebarTabId.notes,
        ])
        ..showProfile(Uint8List.fromList([1, 2, 3]))
        ..showPage(cornerRadius: 55, color: 0xFFF7F7F7, textColor: 0xFF141414);
      verifyNever(() => api.update(any()));

      drawer.open(TextDirection.ltr);

      check(opened()).equals(
        _shown(
          chatId: 'chat-ebb',
          destinations: ['hermes', 'notes'],
          histories: ['chats', 'hermes'],
          profileImage: Uint8List.fromList([1, 2, 3]),
          cornerRadius: 55,
          color: 0xFFF7F7F7,
          textColor: 0xFF141414,
        ),
      );
    });

    test('while it is up it hears each change once, and nothing after it '
        'has gone', () {
      drawer
        ..showDestinations([SidebarTabId.chats, SidebarTabId.notes])
        ..open(TextDirection.ltr);

      drawer.showChat('chat-flood');
      drawer.showChat('chat-flood');
      routes.value = RouteInformation(uri: Uri.parse('/folder/folder-kites'));
      routes.value = RouteInformation(uri: Uri.parse('/notes'));
      drawer.showDestinations([SidebarTabId.notes]);
      // The photo arrives after the drawer opened.
      drawer.showProfile(Uint8List.fromList([7]));
      drawer.showProfile(Uint8List.fromList([7]));

      check(updates()).deepEquals([
        _shown(
          chatId: 'chat-flood',
          destinations: ['notes'],
          histories: ['chats'],
        ),
        _shown(
          chatId: 'chat-flood',
          folderId: 'folder-kites',
          destinations: ['notes'],
          histories: ['chats'],
        ),
        _shown(
          chatId: 'chat-flood',
          destination: 'notes',
          destinations: ['notes'],
          histories: ['chats'],
        ),
        // No chats history any more: the destinations alone stay the same.
        _shown(
          chatId: 'chat-flood',
          destination: 'notes',
          destinations: ['notes'],
        ),
        _shown(
          chatId: 'chat-flood',
          destination: 'notes',
          destinations: ['notes'],
          profileImage: Uint8List.fromList([7]),
        ),
      ]);

      drawer.closed();
      drawer.showChat('chat-ebb');
      verifyNever(() => api.update(any()));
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

  testWidgets('the router refreshing after it showed a page leaves it up '
      '(a Hermes connection switched under a Hermes chat), and going '
      'somewhere still closes it', (tester) async {
    final router = GoRouter(
      initialLocation: '/notes',
      routes: [
        for (final path in ['/chat', '/notes'])
          GoRoute(path: path, builder: (_, _) => const SizedBox()),
      ],
    );
    addTearDown(router.dispose);
    await tester.pumpWidget(
      WidgetsApp.router(routerConfig: router, color: const Color(0xFF000000)),
    );
    drawer.followRoutes(router.routeInformationProvider);

    // A Hermes chat opens from the drawer, which has gone, and the router
    // reports the page it now shows.
    router.go('/chat');
    await tester.pump();

    drawer.open(TextDirection.ltr);
    // The connection changes: the router checks its redirects again.
    router.refresh();
    await tester.pump();
    verifyNever(() => api.close());

    router.go('/notes');
    verify(() => api.close()).called(1);
  });
}

/// What the drawer is told Flutter shows; the page's look is the drawer's
/// own until the shell says otherwise.
PlatformNativeDrawerShown _shown({
  String? chatId,
  String? folderId,
  String? destination,
  List<String> destinations = const [],
  List<String> histories = const [],
  String history = 'chats',
  String? roomId,
  Uint8List? profileImage,
  double cornerRadius = 36,
  int color = 0xFFFFFFFF,
  int textColor = 0xFF000000,
}) => PlatformNativeDrawerShown(
  chatId: chatId,
  folderId: folderId,
  destination: destination,
  destinations: destinations,
  histories: histories,
  history: history,
  roomId: roomId,
  profileImage: profileImage,
  pageCornerRadius: cornerRadius,
  pageColor: color,
  pageTextColor: textColor,
);

/// The router's route information, which also notifies when it only
/// refreshes.
class _Routes extends ValueNotifier<RouteInformation> {
  _Routes(super.value);

  void refresh() => notifyListeners();
}
