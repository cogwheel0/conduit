import 'dart:async';

import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show PlatformException;
import 'package:flutter/widgets.dart' show RouteInformation, TextDirection;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../shared/widgets/sidebar_layout_contract.dart' show ExternalDrawer;
import 'conduit_platform_apis.g.dart';
import 'native_screens.dart' show routeChangeClosesNativeScreen;

/// Debug and profile builds only, until Labs has a switch: whether the
/// phone's sidebar is the native drawer ([NativeDrawer.debugChosen]).
final nativeDrawerChosenProvider = Provider<bool>((ref) {
  final chosen = NativeDrawer.instance.debugChosen;
  void changed() => ref.invalidateSelf();
  chosen.addListener(changed);
  ref.onDispose(() => chosen.removeListener(changed));
  return chosen.value;
});

/// What Flutter does when the native drawer hands something off, given by
/// the page under the drawer.
class NativeDrawerHandOffs {
  const NativeDrawerHandOffs({
    required this.resolveChat,
    required this.openChat,
    required this.cannotOpen,
    required this.newChat,
    required this.openSettings,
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

  /// Starts a new chat, completing with whether one started.
  final Future<bool> Function() newChat;

  final void Function() openSettings;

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

  /// Debug and profile builds only, until Labs has a switch: whether the
  /// phone's sidebar is this drawer. Not saved.
  final ValueNotifier<bool> debugChosen = ValueNotifier(false);

  /// Set by the page under the drawer while it is shown.
  NativeDrawerHandOffs? handOffs;

  /// From the request to show until iOS says it has gone.
  bool _shown = false;

  /// A drag of Flutter's drives the drawer.
  bool _dragging = false;

  Completer<void>? _gone;

  ValueListenable<RouteInformation>? _routes;
  RouteInformation? _route;

  @override
  bool get isOpen => _shown;

  /// Listens for what the drawer says.
  void attach() => NativeDrawerFlutterApi.setUp(this);

  PlatformNativeDrawerRequest _request(TextDirection direction) =>
      PlatformNativeDrawerRequest(
        content: PlatformNativeDrawerContent.placeholder,
        rightToLeft: direction == TextDirection.rtl,
      );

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
    if (!_shown || !navigated) return;
    if (!routeChangeClosesNativeScreen(routes.value)) return;
    DebugLogger.log('close-on-route', scope: 'platform/native-drawer');
    close();
  }

  @override
  void closed() {
    _shown = false;
    _dragging = false;
    final gone = _gone;
    _gone = null;
    gone?.complete();
  }

  @override
  void useFlutterDrawer() {
    debugChosen.value = false;
    close();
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
          return await handOffs.newChat()
              ? PlatformNativeDrawerHandOffOutcome.committed
              : PlatformNativeDrawerHandOffOutcome.failed;
        case PlatformNativeDrawerHandOffKind.openSettings:
          // The sheet presents over whatever is on top, and the drawer going
          // would take it along: the drawer goes first. A page gone to
          // meanwhile (a notification, a link) stays uncovered.
          final shownAsked = handOffs.whereShown?.call();
          await _closeAndWait();
          if (handOffs.whereShown?.call() != shownAsked) {
            return PlatformNativeDrawerHandOffOutcome.cancelled;
          }
          handOffs.openSettings();
          return PlatformNativeDrawerHandOffOutcome.committed;
        case PlatformNativeDrawerHandOffKind.openFolder:
        case PlatformNativeDrawerHandOffKind.openDestination:
          // The chat list stage: a folder's id comes from the list, and the
          // destination pages open only in the sliding layout today.
          return PlatformNativeDrawerHandOffOutcome.unsupported;
      }
    } on Object catch (error, stackTrace) {
      _logFailure('hand-off', error, stackTrace);
      // The drawer goes on failed: the app says why.
      handOffs.cannotOpen();
      return PlatformNativeDrawerHandOffOutcome.failed;
    }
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
