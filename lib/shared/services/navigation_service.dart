import 'package:conduit/l10n/app_localizations.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/foundation.dart' show listEquals;
import 'package:go_router/go_router.dart';

import '../widgets/closes_for_chat.dart';
import '../widgets/themed_dialogs.dart';
import '../widgets/themed_sheets.dart';

import 'package:conduit_core/navigation/routes.dart';

export 'package:conduit_core/navigation/routes.dart' show RouteNames, Routes;

export '../widgets/closes_for_chat.dart';

/// Marks routes opened from a native sheet as it slides away, so Flutter does
/// not layer a second platform transition over the outgoing sheet.
final class NativeSheetNavigationOrigin {
  const NativeSheetNavigationOrigin();
}

/// Service for handling navigation throughout the app.
///
/// With GoRouter in place, this class mostly provides convenient wrappers
/// around the global router so existing callers can trigger navigation
/// without directly depending on BuildContext.
class NavigationService {
  static final GlobalKey<NavigatorState> navigatorKey =
      GlobalKey<NavigatorState>(debugLabel: 'rootNavigator');

  /// The navigator of the shell's branch the chat is in.
  static final GlobalKey<NavigatorState> chatNavigatorKey =
      GlobalKey<NavigatorState>(debugLabel: 'chatNavigator');

  /// Asked whether they hold something of the user's that going to the chat
  /// would drop: forms with unsaved changes, which are the router's pages, and
  /// words typed in a sheet that is [ClosesForChat] without them.
  static final Set<bool Function()> unsavedHolders = {};

  /// Navigators inside a page, such as Settings' second column: a sheet can
  /// lie over the pages there too.
  static final Set<GlobalKey<NavigatorState>> innerNavigators = {};

  static GoRouter? _router;
  static int _routeRevision = 0;
  static String? _lastRoute;

  static GoRouter get router {
    final router = _router;
    if (router == null) {
      throw StateError('GoRouter has not been attached to NavigationService.');
    }
    return router;
  }

  /// Locations visited, oldest first, without repeats: returning to one
  /// drops everything after it, so back never cycles between two pages.
  static final List<String> _history = [];
  static const int _maxHistory = 32;

  static void attachRouter(GoRouter router) {
    _router?.routeInformationProvider.removeListener(_handleRouteChanged);
    _router = router;
    _lastRoute = router.routeInformationProvider.value.uri.toString();
    _routeRevision += 1;
    _renamed.clear();
    _history
      ..clear()
      ..add(_pageOf(_lastRoute!));
    router.routeInformationProvider.addListener(_handleRouteChanged);
  }

  /// Lets go of the router [attachRouter] took, for a test whose router is
  /// disposed after it: the next test starts with none attached.
  @visibleForTesting
  static void detachRouter() {
    _router?.routeInformationProvider.removeListener(_handleRouteChanged);
    _router = null;
    _lastRoute = null;
    _history.clear();
  }

  static final ValueNotifier<int> _pageChanges = ValueNotifier(0);

  /// Told whenever another page comes on screen: the location changed, or a
  /// route opened over it or closed on the root navigator, a dialog or a
  /// sheet too. It can tell while widgets build.
  static Listenable get pageChanges => _pageChanges;

  /// A route opened or closed on the root navigator, by its observer.
  static void rootRoutesChanged() => _pageChanges.value++;

  /// Whether a sheet of the app's lies over the page, whichever navigator it
  /// opened on, or a dialog or a menu on the root navigator.
  static bool get isUnderPopup =>
      ThemedSheets.hasActiveSheet || _topOf(navigator) is PopupRoute;

  static Route<dynamic>? _topOf(NavigatorState? navigator) {
    Route<dynamic>? top;
    navigator?.popUntil((route) {
      top = route;
      return true;
    });
    return top;
  }

  /// Closes what lies over the chat without the router, from the top, as far
  /// as it [ClosesForChat]: going to the chat leaves it there. Returns whether
  /// nothing is in the way any more.
  static bool closeOverChat() {
    if (unsavedHolders.any((holds) => holds())) return false;
    for (final navigator in [
      navigator,
      chatNavigatorKey.currentState,
      for (final inner in innerNavigators) inner.currentState,
    ]) {
      while (true) {
        final top = _topOf(navigator);
        if (top == null || top.isFirst || top.settings is Page) break;
        if (top.settings is! ClosesForChat) return false;
        navigator!.pop();
      }
    }
    return true;
  }

  /// Whether going to the chat takes the sheet or page of [context] away. What
  /// lies over another sidebar destination stays there.
  static bool goesForChat(BuildContext context) =>
      StatefulNavigationShell.maybeOf(context) == null ||
      identical(Navigator.of(context), chatNavigatorKey.currentState) &&
          ModalRoute.of(context)?.settings is! Page;

  /// Where to say something over whatever is open: a sheet on a navigator
  /// inside the root one is not seen from [context].
  static BuildContext? get contextOnTop {
    for (final inner in [...innerNavigators, chatNavigatorKey]) {
      if (_topOf(inner.currentState) is PopupRoute) {
        return inner.currentState!.overlay?.context;
      }
    }
    return context;
  }

  static void _handleRouteChanged() {
    final route = _router?.routeInformationProvider.value.uri.toString();
    if (route == _lastRoute) return;
    _lastRoute = route;
    _routeRevision += 1;
    _pageChanges.value++;
    if (route != null) _recordVisit(route);
  }

  /// [location] as a page back returns to: a channel opened at a thread is
  /// the channel, so tap after tap on its threads is one visit.
  static String _pageOf(String location) {
    final uri = Uri.tryParse(location);
    if (uri == null || !uri.queryParameters.containsKey('thread')) {
      return location;
    }
    final rest = {...uri.queryParameters}
      ..remove('thread')
      ..remove('tap');
    return Uri(
      path: uri.path,
      queryParameters: rest.isEmpty ? null : rest,
    ).toString();
  }

  static void _recordVisit(String location) {
    final route = _pageOf(location);
    final earlier = _history.lastIndexOf(route);
    if (earlier != -1) {
      _history.removeRange(earlier + 1, _history.length);
      return;
    }
    _history.add(route);
    if (_history.length > _maxHistory) _history.removeAt(0);
  }

  /// Whether [location] is a page of the main pane beside the sidebar, which
  /// back may return to, rather than a settings or sign-in screen.
  static bool _isMainPaneLocation(String location) {
    final path = Uri.tryParse(location)?.path ?? location;
    return path == Routes.chat ||
        path == Routes.notes ||
        path == Routes.channels ||
        path == Routes.terminal ||
        path == Routes.hermesSessions ||
        path.startsWith('/folder/') ||
        path.startsWith('/notes/') ||
        path.startsWith('/channel/') ||
        path.startsWith('/hermes-room/');
  }

  /// Whether a page of the main pane other than the chat is shown, which only
  /// somebody using the app opens.
  static bool get showsPageBesideChat {
    final route = currentRoute;
    return route != null &&
        _isMainPaneLocation(route) &&
        Uri.tryParse(route)?.path != Routes.chat;
  }

  /// Goes back to the main-pane page shown before the current one, or to
  /// [fallback] when there was none, such as after a link opened the app.
  static void returnToPreviousPage({required String fallback}) {
    final router = _router;
    if (router == null) return;
    final current = currentRoute;
    final index = current == null ? -1 : _history.lastIndexOf(_pageOf(current));
    if (index != -1) _history.removeRange(index, _history.length);
    while (_history.isNotEmpty && !_isMainPaneLocation(_history.last)) {
      _history.removeLast();
    }
    // The history always ends with the page shown, even when the router
    // reports no change because back stays where it is.
    if (_history.isEmpty) _history.add(fallback);
    router.go(_history.last);
  }

  static NavigatorState? get navigator => navigatorKey.currentState;
  static BuildContext? get context => navigatorKey.currentContext;

  /// Changes whenever the attached router or its location changes.
  static int get currentRouteRevision => _routeRevision;

  /// Whether the page [context] belongs to is on screen as the route named
  /// [name] with [pathParameters]. It is not while the shell keeps it in a
  /// branch no longer shown, or while a page covers it, whether that page was
  /// pushed through the router, which leaves the location as it was, or
  /// straight onto a navigator.
  static bool isShowingNamed(
    BuildContext context,
    String name, {
    Map<String, String> pathParameters = const {},
  }) {
    final router = _router;
    if (router == null || !context.mounted) return false;
    // The top-most route, which a push through the router replaces.
    return router.state.matchedLocation ==
            router.namedLocation(name, pathParameters: pathParameters) &&
        isShowing(context);
  }

  /// Whether what [context] belongs to is on screen, as far as the pages and
  /// tabs around it say. A page covering it, or a branch or sidebar tab not
  /// shown, mutes its tickers.
  static bool isShowing(BuildContext context) =>
      TickerMode.valuesOf(context).enabled &&
      (ModalRoute.isCurrentOf(context) ?? true);

  /// Drops the route named [name] with [pathParameters] from the pages back
  /// returns to, as once the page it shows is gone. Nothing navigates: a page
  /// on screen stays, and back from it goes to the page before.
  static void forgetNamed(
    String name, {
    Map<String, String> pathParameters = const {},
  }) {
    final router = _router;
    if (router == null) return;
    forgetPath(router.namedLocation(name, pathParameters: pathParameters));
  }

  /// Drops the pages at [path] from the pages back returns to, as
  /// [forgetNamed] does.
  static void forgetPath(String path) {
    _history.removeWhere((location) => isAt(location, path));
  }

  /// Whether [location] is a page at [path]. A location that was made from a
  /// route's name has its ids encoded.
  static bool isAt(String? location, String path) {
    if (location == null) return false;
    final uri = Uri.tryParse(location);
    return uri == null
        ? location == path
        : listEquals(uri.pathSegments, Uri.parse(path).pathSegments);
  }

  /// Where the pages are that got another path, by the one they had.
  static final _renamed = <String, String>{};

  /// The path the page at [path] has now.
  static String presentPath(String path) => _renamed[path] ?? path;

  /// What was at [from] is at [to] from now on, wherever it is written down.
  static void renamedPath(String from, String to) {
    _renamed
      ..updateAll((_, now) => now == from ? to : now)
      ..[from] = to;
    movedPath(from, to);
  }

  /// The page at [from] is at [to] from now on: back returns to it there.
  static void movedPath(String from, String to) {
    for (final (index, location) in _history.indexed) {
      if (isAt(location, from)) {
        _history[index] = to;
      }
    }
  }

  /// The current location reported by GoRouter.
  static String? get currentRoute {
    final router = _router;
    if (router == null) return null;
    return router.routeInformationProvider.value.uri.toString();
  }

  /// The location of the top-most page, a page pushed through the router
  /// included: a push leaves [currentRoute] as it was.
  static String? get topMatchedLocation {
    final router = _router;
    if (router == null || router.routerDelegate.currentConfiguration.isEmpty) {
      return null;
    }
    return router.state.matchedLocation;
  }

  /// Whether the chat is the page on top. [currentRoute] cannot tell: it still
  /// names the chat while Settings, pushed over it, covers it.
  static bool get isChatOnTop =>
      (topMatchedLocation ?? currentRoute) == Routes.chat;

  /// Calls [onLeft] once another page than the one on screen, or the chat's,
  /// is on top, until the function returned is called.
  static VoidCallback watchLeaving(VoidCallback onLeft) {
    final router = _router;
    if (router == null) return () {};
    final page = topMatchedLocation;
    void look() {
      final now = topMatchedLocation;
      if (now != null && now != page && now != Routes.chat) onLeft();
    }

    router.routerDelegate.addListener(look);
    return () => router.routerDelegate.removeListener(look);
  }

  /// The path open now, under any page pushed over it; null without a router.
  static String? get locationUnderPushed =>
      _router?.routerDelegate.currentConfiguration.uri.path;

  /// The current folder ID when the active route is `/folder/:id`.
  static String? get currentFolderId {
    final current = currentRoute;
    if (current == null) return null;

    final uri = Uri.tryParse(current);
    if (uri == null) return null;

    final segments = uri.pathSegments;
    if (segments.length == 2 && segments.first == 'folder') {
      return segments[1];
    }

    return null;
  }

  /// Navigate to a specific route path.
  static Future<void> navigateTo(String routeName) async {
    final router = _router;
    if (router == null) return;
    router.go(routeName);
  }

  /// Opens the Open WebUI connect flow from a native sheet.
  ///
  /// The router moves a newly authenticated session out of the auth flow only
  /// when an auth route is the current location. Pushing the flow over
  /// `/chat` keeps `/chat` as that location, so sign-in succeeds while the
  /// Sign in page stays on screen. Go to the flow instead, as the chooser and
  /// the Flutter profile page do.
  static void openOpenWebUIConnectFromNativeSheet() {
    router.goNamed(
      RouteNames.serverConnection,
      extra: const NativeSheetNavigationOrigin(),
    );
  }

  /// Push a route while preserving the current page as the back destination.
  static Future<T?> pushTo<T extends Object?>(String routeName) async {
    final router = _router;
    if (router == null) return null;
    return router.push<T>(routeName);
  }

  /// Navigate back with an optional result payload.
  static void goBack<T>([T? result]) {
    final router = _router;
    if (router?.canPop() == true) {
      router!.pop(result);
    }
  }

  /// Check whether the router can pop the current route.
  static bool canGoBack() => _router?.canPop() ?? false;

  /// Show confirmation dialog before navigation.
  static Future<bool> confirmNavigation({
    required String title,
    required String message,
    String? confirmText,
    String? cancelText,
  }) async {
    final ctx = context;
    if (ctx == null) return false;
    final l10n = AppLocalizations.of(ctx);
    final resolvedConfirm = confirmText ?? l10n?.continueAction ?? 'Continue';
    final resolvedCancel = cancelText ?? l10n?.cancel ?? 'Cancel';

    final result = await ThemedDialogs.confirm(
      ctx,
      title: title,
      message: message,
      confirmText: resolvedConfirm,
      cancelText: resolvedCancel,
      barrierDismissible: false,
    );

    return result;
  }

  /// Each tap's own number, so a channel page already showing a thread
  /// opens it again when the same one is tapped.
  static int _threadTaps = 0;

  /// Opens channel [channelId], at the thread under message [threadId] when
  /// given.
  static void navigateToChannel(String channelId, {String? threadId}) {
    router.go(
      Uri(
        path: '/channel/$channelId',
        queryParameters: threadId == null
            ? null
            : {'thread': threadId, 'tap': '${++_threadTaps}'},
      ).toString(),
    );
  }

  static Future<void> navigateToChat() => navigateTo(Routes.chat);
  static Future<void> navigateToFolder(String folderId) =>
      navigateTo(Routes.folderPath(folderId));
  static Future<void> navigateToLogin() => navigateTo(Routes.serverConnection);
  static Future<void> navigateToProfile() => navigateTo(Routes.profile);
  static Future<void> navigateToServerConnection() =>
      navigateTo(Routes.serverConnection);

  /// Clear navigation history. With GoRouter this becomes a simple go call.
  static void clearNavigationStack() {
    final router = _router;
    if (router == null) return;
    router.go(Routes.serverConnection);
  }
}
