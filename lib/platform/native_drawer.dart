import 'dart:async';

import 'package:conduit_core/features/hermes/providers/hermes_providers.dart'
    show hermesOnlyModeProvider;
import 'package:conduit_core/features/native_screens/native_screen_choice.dart';
import 'package:conduit_core/features/navigation/models/sidebar_navigation_model.dart'
    show SidebarTabId;
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show PlatformException;
import 'package:flutter/widgets.dart' show RouteInformation, TextDirection;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../features/navigation/widgets/sidebar_tab_registry.dart'
    show sidebarTabForLocation;
import '../shared/widgets/sidebar_layout_contract.dart' show ExternalDrawer;
import 'conduit_platform_apis.g.dart';
import 'native_screens.dart' show routeChangeClosesNativeScreen;

/// Whether the phone's sidebar is the native drawer with the native chat
/// list: in a build with native screens, on an iPhone where the person chose
/// it in Labs, and not while Hermes is the only backend, which has no Chats
/// list and keeps Flutter's sidebar.
final nativeDrawerChosenProvider = Provider<bool>(
  (ref) =>
      kNativeScreensBuilt &&
      !ref.watch(hermesOnlyModeProvider) &&
      ref.watch(nativeScreenChosenProvider(chatListScreen)),
);

/// What Flutter does when the native drawer hands something off, given by
/// the page under the drawer.
class NativeDrawerHandOffs {
  const NativeDrawerHandOffs({
    required this.resolveChat,
    required this.openChat,
    required this.cannotOpen,
    required this.newChat,
    required this.openSettings,
    required this.openFolder,
    required this.openDestination,
    required this.resolveSharedChat,
    required this.shareChat,
    required this.openHermesSession,
    required this.newHermesChat,
    required this.selectHistory,
    required this.openScheduledAgents,
    required this.openHermesBot,
    required this.openHermesRoom,
    required this.newHermesRoom,
    this.whereShown,
  });

  /// The chat the drawer names, as the core's `resolveHandedBackChat` finds
  /// it; null when it cannot open here.
  final FutureOr<Conversation?> Function(String chatId) resolveChat;

  /// Opens [chat] as the sidebar's Chats list does, saying how it went.
  final Future<PlatformNativeDrawerHandOffOutcome> Function(Conversation chat)
  openChat;

  /// Shows the app's usual error: the chat named cannot open, or a hand-off
  /// failed on its way.
  final void Function() cannotOpen;

  /// Starts a new chat: committed, cancelled when something newer came
  /// first, failed when none could start (the person was told).
  final Future<PlatformNativeDrawerHandOffOutcome> Function() newChat;

  final void Function() openSettings;

  /// Opens the folder page of the folder with this id, as the sidebar's
  /// folder row does.
  final PlatformNativeDrawerHandOffOutcome Function(String folderId) openFolder;

  /// Opens the full page of [destination], as the sliding sidebar's rows do:
  /// failed (the person told) when the sidebar no longer offers it.
  final PlatformNativeDrawerHandOffOutcome Function(SidebarTabId destination)
  openDestination;

  /// The chat with this id as the sidebar's Share finds it, or null when it
  /// cannot be found here. A lookup that has to wait is a future.
  final FutureOr<Conversation?> Function(String chatId) resolveSharedChat;

  /// Shows the share sheet for [chat], as the sidebar's menu does.
  final void Function(Conversation chat) shareChat;

  /// Opens the Hermes session with this id, as its row in the sidebar's
  /// Hermes history does: committed, cancelled when a newer open came first,
  /// failed when it did not open (the person was told).
  final Future<PlatformNativeDrawerHandOffOutcome> Function(String sessionId)
  openHermesSession;

  /// Starts a chat with Hermes, as the Hermes history's New Chat does.
  final Future<PlatformNativeDrawerHandOffOutcome> Function() newHermesChat;

  /// Shows [history], [SidebarTabId.chats] or [SidebarTabId.hermes], in
  /// the sliding sidebar, as its switcher does.
  final void Function(SidebarTabId history) selectHistory;

  /// Shows the Scheduled Agents sheet, as the Hermes tab's row does. Asked
  /// once the drawer has gone: the sheet presents over what is on top.
  final void Function() openScheduledAgents;

  /// Opens the Bot Chat of the bot named [name], as its row in the Hermes
  /// tab does: committed, cancelled when something newer came first,
  /// failed when it did not open (the person was told); null when the
  /// roster has no such bot.
  final Future<PlatformNativeDrawerHandOffOutcome?> Function(String name)
  openHermesBot;

  /// Opens the Hermes room with this id, as its row does.
  final PlatformNativeDrawerHandOffOutcome Function(String roomId)
  openHermesRoom;

  /// Shows the sheet that makes a room, as the Rooms header's "+" does.
  /// Asked once the drawer has gone.
  final void Function() newHermesRoom;

  /// What Flutter shows, compared by `==`: a lookup that has to wait is
  /// dropped when this changed meanwhile, as `NativeScreens.present` does.
  final Object? Function()? whereShown;
}

/// The native drawer over the live Flutter view (`NativeDrawerHostApi`): the
/// drawer layout's [ExternalDrawer] on an iPhone where it is chosen.
///
/// Flutter's view stays in the window and keeps drawing, so none of a
/// cover's bookkeeping applies: the app's lifecycle is not covered, no
/// forced frame is needed (`NativeScreens.hostSent` acts only while a cover
/// is up), and `viewLifecycleProvider` stays resumed, as under Flutter's own
/// drawer.
class NativeDrawer implements ExternalDrawer, NativeDrawerFlutterApi {
  NativeDrawer({NativeDrawerHostApi? api})
    : _api = api ?? NativeDrawerHostApi();

  static final NativeDrawer instance = NativeDrawer();

  final NativeDrawerHostApi _api;

  /// Set by the page under the drawer while it is shown.
  NativeDrawerHandOffs? handOffs;

  /// From the request to show until iOS says it has gone.
  bool _shown = false;

  /// A drag of Flutter's drives the drawer.
  bool _dragging = false;

  Completer<void>? _gone;

  ValueListenable<RouteInformation>? _routes;
  RouteInformation? _route;

  /// The chat open in Flutter, and the destinations the sidebar offers.
  String? _chatId;
  List<SidebarTabId> _destinations = const [];

  /// The history the sliding sidebar shows, which the switcher shows too.
  SidebarTabId _history = SidebarTabId.chats;

  /// The histories the sidebar has (Chats, Hermes), by the core's tab rule.
  List<SidebarTabId> _histories = const [];

  /// The Hermes room Flutter shows.
  String? _roomId;

  /// The profile button's image, and the pushed page's look, until the
  /// shell says otherwise: the layout's own fallback radius, white and black.
  Uint8List? _profileImage;
  double _pageCornerRadius = 36;
  int _pageColor = 0xFFFFFFFF;
  int _pageTextColor = 0xFF000000;

  /// What the drawer was last told Flutter shows.
  PlatformNativeDrawerShown? _told;

  /// Whether the drawer shows the archived chats, which page into the list
  /// the sidebar shares: the sidebar leaves that list's archived chats to
  /// them meanwhile.
  final ValueNotifier<bool> archivedShowing = ValueNotifier(false);

  @override
  bool get isOpen => _shown;

  /// Listens for what the drawer says.
  void attach() => NativeDrawerFlutterApi.setUp(this);

  PlatformNativeDrawerRequest _request(TextDirection direction) {
    final shown = _told = _shownNow();
    return PlatformNativeDrawerRequest(
      content: PlatformNativeDrawerContent.chatList,
      rightToLeft: direction == TextDirection.rtl,
      shown: shown,
    );
  }

  /// The chat Flutter has open, which the drawer tints and never marks
  /// unread; null on a new chat.
  void showChat(String? chatId) {
    _chatId = chatId;
    _tellShown();
  }

  /// The sidebar's tabs by the core's tab rule: its destinations besides
  /// its chats, and which histories it has.
  void showDestinations(List<SidebarTabId> destinations) {
    _destinations = [
      for (final destination in destinations)
        if (destination != SidebarTabId.chats) destination,
    ];
    // Which histories there are, in the sidebar's order: Hermes alone has
    // no chats to switch to.
    _histories = [
      for (final destination in destinations)
        if (destination == SidebarTabId.chats ||
            destination == SidebarTabId.hermes)
          destination,
    ];
    _tellShown();
  }

  /// The history the sliding sidebar shows: [SidebarTabId.chats] or
  /// [SidebarTabId.hermes].
  void showHistory(SidebarTabId history) {
    _history = history;
    _tellShown();
  }

  /// The Hermes room Flutter shows, or null.
  void showRoom(String? roomId) {
    _roomId = roomId;
    _tellShown();
  }

  /// The sidebar profile button's image, as its native glass button draws
  /// it; null while it loads or with no account to show.
  void showProfile(Uint8List? image) {
    _profileImage = image;
    _tellShown();
  }

  /// How the page the drawer pushes aside looks, as the sliding sidebar
  /// draws it (`pushedContentCornerRadius`, the page's and its text's
  /// colours).
  void showPage({
    required double cornerRadius,
    required int color,
    required int textColor,
  }) {
    _pageCornerRadius = cornerRadius;
    _pageColor = color;
    _pageTextColor = textColor;
    _tellShown();
  }

  /// What Flutter shows now: the open chat, and the folder or destination
  /// page from where the router is.
  PlatformNativeDrawerShown _shownNow() {
    final location = _route?.uri;
    final segments = location?.pathSegments ?? const <String>[];
    final destination = location == null
        ? SidebarTabId.chats
        : sidebarTabForLocation(location.path);
    return PlatformNativeDrawerShown(
      chatId: _chatId,
      folderId: segments.length == 2 && segments.first == 'folder'
          ? segments[1]
          : null,
      destination: destination == SidebarTabId.chats ? null : destination.name,
      destinations: [for (final destination in _destinations) destination.name],
      histories: [for (final history in _histories) history.name],
      history: _history.name,
      roomId: _roomId,
      profileImage: _profileImage,
      pageCornerRadius: _pageCornerRadius,
      pageColor: _pageColor,
      pageTextColor: _pageTextColor,
    );
  }

  /// Tells the drawer, while it is up, what Flutter shows, when that
  /// changed since it was last told.
  void _tellShown() {
    if (!_shown) return;
    final shown = _shownNow();
    if (shown == _told) return;
    _told = shown;
    unawaited(
      _api.update(shown).catchError((Object error, StackTrace stackTrace) {
        _logFailure('update', error, stackTrace);
      }),
    );
  }

  @override
  void open(TextDirection direction) {
    if (_shown) return;
    _shown = true;
    unawaited(_show('open', () => _api.open(_request(direction))));
  }

  @override
  void dragStarted(TextDirection direction) {
    if (_shown) return;
    _shown = true;
    _dragging = true;
    unawaited(
      _show('drag-started', () => _api.dragStarted(_request(direction))),
    );
  }

  Future<void> _show(String event, Future<bool> Function() ask) async {
    try {
      if (await ask()) return;
    } on PlatformException catch (error, stackTrace) {
      _logFailure(event, error, stackTrace);
    }
    // Not shown: Flutter's drags and button go on asking.
    closed();
  }

  /// Sent on every move of the finger: nothing else happens here. The touch
  /// time lets iOS measure the lag behind the finger; a release build
  /// measures nothing.
  @override
  void dragMoved(double offset, Duration timeStamp) {
    if (!_dragging) return;
    unawaited(
      _api
          .dragMoved(offset, kReleaseMode ? 0 : timeStamp.inMicroseconds)
          .catchError(_ignore),
    );
  }

  @override
  void dragEnded(double velocity) {
    if (!_dragging) return;
    _dragging = false;
    unawaited(_api.dragEnded(velocity).catchError(_ignore));
  }

  @override
  void close() {
    _dragging = false;
    if (!_shown) return;
    unawaited(
      _api.close().catchError((Object error, StackTrace stackTrace) {
        _logFailure('close', error, stackTrace);
      }),
    );
  }

  static void _ignore(Object _) {}

  /// Takes the drawer away when [routes], the router's, go somewhere while
  /// it is up, by the rule a cover follows
  /// ([routeChangeClosesNativeScreen]): a notification tap or a link ends
  /// with the drawer gone and the route shown.
  void followRoutes(ValueListenable<RouteInformation> routes) {
    _routes?.removeListener(_routeChanged);
    _routes = routes..addListener(_routeChanged);
    _route = routes.value;
  }

  void _routeChanged() {
    final routes = _routes;
    if (routes == null) return;
    // The router also notifies when it only refreshes, with the same value.
    final navigated = !identical(routes.value, _route);
    _route = routes.value;
    _tellShown();
    if (!_shown || !navigated) return;
    if (!routeChangeClosesNativeScreen(routes.value)) return;
    DebugLogger.log('close-on-route', scope: 'platform/native-drawer');
    close();
  }

  @override
  void archivedShown(bool shown) => archivedShowing.value = shown;

  @override
  void historySelected(String history) {
    final tab = switch (history) {
      'chats' => SidebarTabId.chats,
      'hermes' => SidebarTabId.hermes,
      _ => null,
    };
    if (tab != null) handOffs?.selectHistory(tab);
  }

  @override
  void closed() {
    _shown = false;
    _dragging = false;
    archivedShowing.value = false;
    final gone = _gone;
    _gone = null;
    gone?.complete();
  }

  /// Closes the drawer and completes once it has gone.
  Future<void> _closeAndWait() {
    if (!_shown) return Future.value();
    final gone = _gone ??= Completer<void>();
    close();
    return gone.future;
  }

  @override
  Future<PlatformNativeDrawerHandOffOutcome> handOff(
    PlatformNativeDrawerHandOff request,
  ) async {
    final handOffs = this.handOffs;
    if (handOffs == null) {
      DebugLogger.warning(
        'hand-off-unhandled',
        scope: 'platform/native-drawer',
        data: {'kind': request.kind.name},
      );
      return PlatformNativeDrawerHandOffOutcome.failed;
    }
    try {
      switch (request.kind) {
        case PlatformNativeDrawerHandOffKind.openChat:
          return await _openChat(handOffs, request.id);
        case PlatformNativeDrawerHandOffKind.newChat:
          return await handOffs.newChat();
        case PlatformNativeDrawerHandOffKind.openSettings:
          if (!await _goneFirst(handOffs)) {
            return PlatformNativeDrawerHandOffOutcome.cancelled;
          }
          handOffs.openSettings();
          return PlatformNativeDrawerHandOffOutcome.committed;
        case PlatformNativeDrawerHandOffKind.shareChat:
          final chatId = request.id;
          if (chatId == null || chatId.isEmpty) {
            handOffs.cannotOpen();
            return PlatformNativeDrawerHandOffOutcome.failed;
          }
          if (!await _goneFirst(handOffs)) {
            return PlatformNativeDrawerHandOffOutcome.cancelled;
          }
          final shownAsked = handOffs.whereShown?.call();
          final resolving = handOffs.resolveSharedChat(chatId);
          final Conversation? chat;
          if (resolving is Future<Conversation?>) {
            chat = await resolving;
            // The person went somewhere else meanwhile: no sheet over that.
            if (handOffs.whereShown?.call() != shownAsked) {
              return PlatformNativeDrawerHandOffOutcome.cancelled;
            }
          } else {
            chat = resolving;
          }
          if (chat == null) {
            handOffs.cannotOpen();
            return PlatformNativeDrawerHandOffOutcome.failed;
          }
          handOffs.shareChat(chat);
          return PlatformNativeDrawerHandOffOutcome.committed;
        case PlatformNativeDrawerHandOffKind.openFolder:
          final folderId = request.id;
          if (folderId == null || folderId.isEmpty) {
            handOffs.cannotOpen();
            return PlatformNativeDrawerHandOffOutcome.failed;
          }
          return handOffs.openFolder(folderId);
        case PlatformNativeDrawerHandOffKind.openDestination:
          final destination = SidebarTabId.values.asNameMap()[request.id];
          if (destination == null || destination == SidebarTabId.chats) {
            handOffs.cannotOpen();
            return PlatformNativeDrawerHandOffOutcome.failed;
          }
          return handOffs.openDestination(destination);
        case PlatformNativeDrawerHandOffKind.openHermesSession:
          final sessionId = request.id;
          if (sessionId == null || sessionId.isEmpty) {
            handOffs.cannotOpen();
            return PlatformNativeDrawerHandOffOutcome.failed;
          }
          return await handOffs.openHermesSession(sessionId);
        case PlatformNativeDrawerHandOffKind.newHermesChat:
          return await handOffs.newHermesChat();
        case PlatformNativeDrawerHandOffKind.openScheduledAgents:
          if (!await _goneFirst(handOffs)) {
            return PlatformNativeDrawerHandOffOutcome.cancelled;
          }
          handOffs.openScheduledAgents();
          return PlatformNativeDrawerHandOffOutcome.committed;
        case PlatformNativeDrawerHandOffKind.newHermesRoom:
          if (!await _goneFirst(handOffs)) {
            return PlatformNativeDrawerHandOffOutcome.cancelled;
          }
          handOffs.newHermesRoom();
          return PlatformNativeDrawerHandOffOutcome.committed;
        case PlatformNativeDrawerHandOffKind.openHermesBot:
          final name = request.id;
          final opened = name == null || name.isEmpty
              ? null
              : await handOffs.openHermesBot(name);
          if (opened == null) {
            handOffs.cannotOpen();
            return PlatformNativeDrawerHandOffOutcome.failed;
          }
          return opened;
        case PlatformNativeDrawerHandOffKind.openHermesRoom:
          final roomId = request.id;
          if (roomId == null || roomId.isEmpty) {
            handOffs.cannotOpen();
            return PlatformNativeDrawerHandOffOutcome.failed;
          }
          return handOffs.openHermesRoom(roomId);
      }
    } on Object catch (error, stackTrace) {
      _logFailure('hand-off', error, stackTrace);
      // The drawer goes on failed: the app says why.
      handOffs.cannotOpen();
      return PlatformNativeDrawerHandOffOutcome.failed;
    }
  }

  /// A sheet presents over whatever is on top, and the drawer going would
  /// take it along: the drawer goes first. False when a page was gone to
  /// meanwhile (a notification, a link), which stays uncovered.
  Future<bool> _goneFirst(NativeDrawerHandOffs handOffs) async {
    final shownAsked = handOffs.whereShown?.call();
    await _closeAndWait();
    return handOffs.whereShown?.call() == shownAsked;
  }

  Future<PlatformNativeDrawerHandOffOutcome> _openChat(
    NativeDrawerHandOffs handOffs,
    String? chatId,
  ) async {
    final Conversation? chat;
    if (chatId == null || chatId.isEmpty) {
      chat = null;
    } else {
      final shownAsked = handOffs.whereShown?.call();
      final resolving = handOffs.resolveChat(chatId);
      if (resolving is Future<Conversation?>) {
        chat = await resolving;
        // The person went somewhere else meanwhile, and that stays.
        if (handOffs.whereShown?.call() != shownAsked) {
          return PlatformNativeDrawerHandOffOutcome.cancelled;
        }
      } else {
        chat = resolving;
      }
    }
    if (chat == null) {
      handOffs.cannotOpen();
      return PlatformNativeDrawerHandOffOutcome.failed;
    }
    return handOffs.openChat(chat);
  }

  void _logFailure(String event, Object error, StackTrace stackTrace) {
    DebugLogger.error(
      '$event-failed',
      scope: 'platform/native-drawer',
      error: error,
      stackTrace: stackTrace,
    );
  }
}
