import 'dart:async';

import 'package:conduit_core/features/native_screens/native_screen_choice.dart';
import 'package:conduit_core/navigation/routes.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart' show RouteInformation;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart' show GoRouter;

import 'conduit_platform_apis.g.dart';
import 'native_drawer.dart' show nativeDrawerChosenProvider;
import 'native_screens.dart' show routeChangeClosesNativeScreen;

/// Whether the native chat page shows over Flutter's: never in a release
/// build until it has a transcript, and only with the native chat list
/// ([chatList]), since Flutter's own sidebar would be drawn under the page,
/// out of reach.
bool nativeChatPageApplies({
  required bool release,
  required bool chatList,
  required bool chosen,
}) => !release && chatList && chosen;

/// Whether the chat page is the native one ([nativeChatPageApplies]): the
/// native chat list is chosen (an iPhone, a build with native screens, not
/// Hermes-only) and so is the page, in Labs.
final nativeChatPageChosenProvider = Provider<bool>(
  (ref) => nativeChatPageApplies(
    release: kReleaseMode,
    chatList: ref.watch(nativeDrawerChosenProvider),
    chosen: ref.watch(nativeScreenChosenProvider(chatPageScreen)),
  ),
);

/// Whether the router going to [route] opens a chat: a navigation by the
/// rule native screens close on ([routeChangeClosesNativeScreen]), to the
/// chat page. Every way into a chat ends with one (the sidebar, a
/// notification, an intent, the share sheet). The native chat page stays up
/// for it, showing the chat that opened, and comes back for it after a step
/// aside. Any other navigation leaves the chat page, and the native one goes.
bool routeChangeOpensChatPage(RouteInformation route) =>
    routeChangeClosesNativeScreen(route) && route.uri.path == Routes.chat;

/// What Flutter does when the native chat page hands something off, given
/// by Flutter's chat page under it.
class NativeChatPageHandOffs {
  const NativeChatPageHandOffs({
    required this.openSidebar,
    required this.dragSidebar,
    required this.pickModel,
    required this.newChat,
    required this.openSettings,
    required this.runMoreItem,
  });

  /// Opens the sidebar, as the top bar's button does.
  final void Function() openSidebar;

  /// Shows the native drawer to follow the page's own drag; false when it
  /// cannot.
  final bool Function() dragSidebar;

  final void Function() pickModel;
  final void Function() newChat;
  final void Function() openSettings;

  /// Runs the item at [index] of the More menu listed with [revision], as
  /// Flutter's top bar would. A menu listed since (another chat's, or other
  /// items) runs nothing.
  final void Function(int index, int revision) runMoreItem;
}

/// The native chat page over the live Flutter view
/// (`NativeChatPageHostApi`): a page that owns the screen and shows the
/// app's open chat, while Flutter's chat page under it draws a plain page
/// ([covering]).
///
/// It is up while it is chosen, Flutter's chat page is the one on screen
/// (the router's top-most page, with its tickers on), and the person has not
/// stepped aside to Flutter's page since the last chat opened.
class NativeChatPage implements NativeChatPageFlutterApi {
  NativeChatPage({NativeChatPageHostApi? api})
    : api = api ?? NativeChatPageHostApi();

  static final NativeChatPage instance = NativeChatPage();

  final NativeChatPageHostApi api;

  /// Set by Flutter's chat page while it is built.
  NativeChatPageHandOffs? handOffs;

  /// Whether Flutter's chat page should draw a plain page: from the request
  /// to show the native one until iOS says it has gone.
  final ValueNotifier<bool> covering = ValueNotifier(false);

  bool _chosen = false;
  bool _visible = false;
  bool _onChatRoute = true;
  bool _aside = false;
  PlatformNativeChatPageState? _state;

  /// What iOS has the page show: shown with it, or an update it answered.
  PlatformNativeChatPageState? _told;

  /// An update on its way to iOS, not answered yet.
  PlatformNativeChatPageState? _sending;

  _Phase _phase = _Phase.idle;

  /// A More item to run once the page has gone: where it stood in which
  /// menu, and whose menu that was.
  ({int index, int revision, NativeChatPageHandOffs owner})? _pendingMore;

  /// Flutter's page said it was needed while the page was on its way: it
  /// steps aside once it is up.
  bool _neededOnTheWay = false;

  bool _syncScheduled = false;

  GoRouter? _router;
  RouteInformation? _route;

  /// Listens for what the page asks.
  void attach() => NativeChatPageFlutterApi.setUp(this);

  /// The person's choice ([nativeChatPageChosenProvider]). Turning it off
  /// takes the page away at once and forgets a step aside.
  void choose(bool chosen) {
    if (_chosen == chosen) return;
    _chosen = chosen;
    if (!chosen) _aside = false;
    _scheduleSync();
  }

  /// Whether Flutter's chat page is on screen in the phone layout: its
  /// tickers on (not under a page pushed onto it, not in a branch not
  /// shown).
  void pageVisible(bool visible) {
    if (_visible == visible) return;
    _visible = visible;
    _scheduleSync();
  }

  /// What the page shows of the open chat, as Flutter's chat page works it
  /// out each time it builds.
  ///
  /// The same state again still syncs while iOS lacks it: an update that
  /// failed is sent again the next time the chat page builds.
  void show(PlatformNativeChatPageState state) {
    if (state == _state &&
        (_phase != _Phase.showing || state == _told || state == _sending)) {
      return;
    }
    _state = state;
    _scheduleSync();
  }

  /// Flutter's chat page holds something only it can show: a prompt or an
  /// approval waiting in its composer, or files in its tray. The page steps
  /// aside so the person sees it.
  ///
  /// Said from Flutter's page's build: the page acts once the frame is done.
  void flutterPageNeeded() {
    scheduleMicrotask(() {
      if (_phase == _Phase.presenting) _neededOnTheWay = true;
      if (_aside || _phase != _Phase.showing) return;
      DebugLogger.log('step-aside-needed', scope: 'platform/native-chat-page');
      _stepAside();
    });
  }

  /// Follows [router]: the top-most page (a page pushed through the router
  /// included, which the delegate reports, pops too), and the chats opened.
  void followRouter(GoRouter router) {
    _router?.routerDelegate.removeListener(_stackChanged);
    _router?.routeInformationProvider.removeListener(_routeChanged);
    _router = router;
    _route = router.routeInformationProvider.value;
    router.routerDelegate.addListener(_stackChanged);
    router.routeInformationProvider.addListener(_routeChanged);
    _stackChanged();
  }

  void _stackChanged() {
    final router = _router;
    if (router == null) return;
    final configuration = router.routerDelegate.currentConfiguration;
    final onChat =
        configuration.isNotEmpty && router.state.matchedLocation == Routes.chat;
    if (onChat == _onChatRoute) return;
    _onChatRoute = onChat;
    _scheduleSync();
  }

  void _routeChanged() {
    final routes = _router?.routeInformationProvider;
    if (routes == null) return;
    // The router also notifies when it only refreshes, with the same value.
    final navigated = !identical(routes.value, _route);
    _route = routes.value;
    if (!navigated || !routeChangeOpensChatPage(routes.value)) return;
    if (_aside) {
      _aside = false;
      _scheduleSync();
    }
  }

  bool get _wanted =>
      _chosen && _visible && _onChatRoute && !_aside && _state != null;

  /// Changes reach iOS once the frame that made them is done: Flutter's chat
  /// page reports from its build, and [covering] rebuilds it.
  void _scheduleSync() {
    if (_syncScheduled) return;
    _syncScheduled = true;
    scheduleMicrotask(() {
      _syncScheduled = false;
      _sync();
    });
  }

  void _sync() {
    final state = _state;
    switch (_phase) {
      case _Phase.idle:
        if (_wanted) unawaited(_present(state!));
      case _Phase.showing:
        if (!_wanted) {
          _leave(stepAside: false);
        } else if (state != _told && state != _sending) {
          unawaited(_update(state!));
        }
      case _Phase.presenting || _Phase.leaving:
        // Settles once iOS answers; then this runs again.
        break;
    }
  }

  Future<void> _update(PlatformNativeChatPageState state) async {
    _sending = state;
    try {
      await api.update(state);
    } on Object catch (error, stackTrace) {
      _logFailure('update', error, stackTrace);
      if (identical(_sending, state)) _sending = null;
      return;
    }
    if (!identical(_sending, state)) return;
    _sending = null;
    _told = state;
    // What the chat page wants may have changed back meanwhile to what iOS
    // had before, which was not sent then: it is now. A failed update is
    // not sent again from here, only when the chat page next builds.
    if (_phase == _Phase.showing) _sync();
  }

  Future<void> _present(PlatformNativeChatPageState state) async {
    _phase = _Phase.presenting;
    _told = state;
    _neededOnTheWay = false;
    covering.value = true;
    var shown = false;
    try {
      shown = await api.show(state);
    } on Object catch (error, stackTrace) {
      _logFailure('show', error, stackTrace);
    }
    if (_phase != _Phase.presenting) return;
    if (!shown) {
      // Flutter's page draws the chat; the next change asks again.
      _phase = _Phase.idle;
      _told = null;
      covering.value = false;
      return;
    }
    _phase = _Phase.showing;
    if (_neededOnTheWay) {
      _neededOnTheWay = false;
      DebugLogger.log('step-aside-needed', scope: 'platform/native-chat-page');
      _stepAside();
      return;
    }
    _sync();
  }

  void _stepAside() {
    _aside = true;
    if (_phase == _Phase.showing) _leave(stepAside: true);
  }

  void _leave({required bool stepAside}) {
    _phase = _Phase.leaving;
    unawaited(
      api.dismiss(stepAside).catchError((Object error, StackTrace stack) {
        _logFailure('dismiss', error, stack);
      }),
    );
  }

  @override
  void gone() {
    _phase = _Phase.idle;
    _told = null;
    _sending = null;
    covering.value = false;
    final more = _pendingMore;
    _pendingMore = null;
    // Another chat page took over while the page left: its menu is not the
    // one the item was picked from.
    if (more != null && identical(handOffs, more.owner)) {
      more.owner.runMoreItem(more.index, more.revision);
    }
    // Gone by itself (its window went) while still wanted: ask again.
    _scheduleSync();
  }

  @override
  Future<bool> handOff(PlatformNativeChatPageHandOff request) async {
    final handOffs = this.handOffs;
    if (handOffs == null) {
      DebugLogger.warning(
        'hand-off-unhandled',
        scope: 'platform/native-chat-page',
        data: {'kind': request.kind.name},
      );
      return false;
    }
    try {
      switch (request.kind) {
        case PlatformNativeChatPageHandOffKind.sidebar:
          handOffs.openSidebar();
        case PlatformNativeChatPageHandOffKind.sidebarDrag:
          return handOffs.dragSidebar();
        case PlatformNativeChatPageHandOffKind.pickModel:
          handOffs.pickModel();
        case PlatformNativeChatPageHandOffKind.newChat:
          handOffs.newChat();
        case PlatformNativeChatPageHandOffKind.openSettings:
          handOffs.openSettings();
        case PlatformNativeChatPageHandOffKind.moreItem:
          final index = request.index;
          final state = _state;
          // A menu read before the bar changed may name another action.
          if (index == null ||
              state == null ||
              request.revision != state.moreRevision ||
              index < 0 ||
              index >= state.moreItems.length) {
            return false;
          }
          // The item may show a sheet or a dialog Flutter draws, which the
          // page would hide: it runs once the page has gone.
          if (_phase == _Phase.idle) {
            handOffs.runMoreItem(index, state.moreRevision);
          } else {
            _pendingMore = (
              index: index,
              revision: state.moreRevision,
              owner: handOffs,
            );
            _stepAside();
          }
        case PlatformNativeChatPageHandOffKind.stepAside:
          _stepAside();
      }
      return true;
    } on Object catch (error, stackTrace) {
      _logFailure('hand-off', error, stackTrace);
      return false;
    }
  }

  void _logFailure(String event, Object error, StackTrace stackTrace) {
    DebugLogger.error(
      '$event-failed',
      scope: 'platform/native-chat-page',
      error: error,
      stackTrace: stackTrace,
    );
  }
}

enum _Phase {
  idle,

  /// Asked iOS to show it; waiting for the answer.
  presenting,

  /// Up, or waiting in iOS for what is presented over Flutter to go.
  showing,

  /// Asked iOS to take it away; waiting for it to say it has gone.
  leaving,
}
