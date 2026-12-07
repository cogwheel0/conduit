import 'dart:async';

import 'package:conduit_core/conduit_core.dart'
    show AppLifecyclePhase, CoverableAppLifecycle;
import 'package:conduit_core/features/native_screens/native_screen_choice.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart' show SchedulerBinding;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' show RouteInformation;
import 'package:go_router/go_router.dart'
    show NavigatingType, RouteInformationState;

import '../shared/widgets/platform_ui/platform_ui.dart'
    show PlatformUiCapabilities;
import 'conduit_platform_apis.g.dart';

/// A screen drawn natively over the Flutter view.
enum NativeScreen {
  /// Debug builds only: proves the way in and out. No Flutter screen stands
  /// behind it, so it has no [entry] and no switch.
  placeholder(PlatformNativeScreen.placeholder, null),

  /// The sidebar's archived chats.
  archivedChats(PlatformNativeScreen.archivedChats, archivedChatsScreen),

  /// Debug and profile builds only: the chat list's rows in SwiftUI's
  /// `List`, to measure against [chatListMeasureUIKit]. No switch.
  chatListMeasureSwiftUI(PlatformNativeScreen.chatListMeasureSwiftUI, null),

  /// Debug and profile builds only: the chat list's rows in a
  /// `UICollectionView`. No switch.
  chatListMeasureUIKit(PlatformNativeScreen.chatListMeasureUIKit, null);

  const NativeScreen(this._platform, this.entry);

  final PlatformNativeScreen _platform;

  /// The Flutter screen this one may replace, as the core's rule knows it
  /// ([nativeScreenEntries]).
  final NativeScreenEntry? entry;

  static NativeScreen? forEntry(NativeScreenEntry entry) {
    for (final screen in values) {
      if (screen.entry == entry) return screen;
    }
    return null;
  }
}

/// How a native screen ended.
sealed class NativeScreenOutcome {
  const NativeScreenOutcome();
}

/// It was not shown: this build or platform has none, or another native
/// screen is up (one at a time; the two are not told apart).
final class NativeScreenUnavailable extends NativeScreenOutcome {
  const NativeScreenUnavailable();
}

/// The person went back to the screen that opened it.
final class NativeScreenClosed extends NativeScreenOutcome {
  const NativeScreenClosed();
}

/// The person picked chat [chatId], an id as the protocol's `chats.list`
/// gives it.
final class NativeScreenOpensChat extends NativeScreenOutcome {
  const NativeScreenOpensChat(this.chatId);

  final String chatId;
}

/// The person asked to share chat [chatId], an id as the protocol's
/// `chats.list` gives it.
final class NativeScreenSharesChat extends NativeScreenOutcome {
  const NativeScreenSharesChat(this.chatId);

  final String chatId;
}

/// Whether Flutter's router going to [route] while a native screen covers it
/// takes the screen away: a notification tap, a share into the app, a link
/// or an intent went somewhere underneath, and showing the screen on would
/// hide it. Every `go`, push or replace counts, a `go` to the page already
/// shown included (a notification opening another chat on the chat page),
/// and so does a location the platform reports. A `restore` does not: it is
/// the router redrawing the pages it has, after a pop or a redirect, not a
/// new destination.
bool routeChangeClosesNativeScreen(RouteInformation route) {
  final state = route.state;
  return !(state is RouteInformationState &&
      state.type == NavigatingType.restore);
}

/// Opens native screens over Flutter (`NativeScreenHostApi`). Flutter stays
/// underneath, as it was, and acts on what the screen hands back once the
/// screen is gone.
class NativeScreens implements NativeScreenFlutterApi {
  NativeScreens({NativeScreenHostApi? api, void Function()? forceFrame})
    : _api = api ?? NativeScreenHostApi(),
      _forceFrame = forceFrame ?? _scheduleForcedFrame;

  static final NativeScreens instance = NativeScreens();

  final NativeScreenHostApi _api;
  final void Function() _forceFrame;

  static void _scheduleForcedFrame() =>
      SchedulerBinding.instance.scheduleForcedFrame();

  /// How long the protocol host must stop sending to a shown screen before
  /// Dart is let collect.
  static const Duration settleAfter = Duration(seconds: 1);

  Timer? _settle;

  /// The protocol host sent the native client a message or a byte frame.
  ///
  /// While a screen covers Flutter's view, Flutter reports `paused` and
  /// draws no frame, and the engine tells Dart it is idle, which is when
  /// Dart collects before it must, only after a frame. The garbage of the
  /// screen's requests would stay until the screen goes. So once the sends
  /// pause for [settleAfter], one forced frame (drawn nowhere: the covered
  /// view has no surface) lets the engine tell Dart it is idle.
  void hostSent() {
    if (!_shown) return;
    _settle?.cancel();
    _settle = Timer(settleAfter, () {
      _settle = null;
      _forceFrame();
    });
  }

  CoverableAppLifecycle? _lifecycle;

  /// Whether a screen is shown, from the request until it has gone.
  bool _shown = false;

  ValueListenable<RouteInformation>? _routes;

  Future<bool>? _offered;

  /// Whether native screens are offered on this device (the core's
  /// [nativeScreensOffered]). Asked of iOS the first time, not at launch.
  Future<bool> offered() {
    if (!kNativeScreensBuilt) return SynchronousFuture(false);
    return _offered ??= _readOffered();
  }

  Future<bool> _readOffered() async {
    final iOS = !kIsWeb && defaultTargetPlatform == TargetPlatform.iOS;
    String? idiom;
    if (iOS) {
      try {
        idiom = await _platformEnvironment.invokeMethod<String>(
          'userInterfaceIdiom',
        );
      } on Exception catch (error, stackTrace) {
        // PlatformException, or MissingPluginException from a Swift side
        // built without native screens: not an iPhone, as far as this knows.
        DebugLogger.error(
          'idiom-failed',
          scope: 'platform/native-screens',
          error: error,
          stackTrace: stackTrace,
        );
      }
    }
    return nativeScreensOffered(
      built: kNativeScreensBuilt,
      iOS: iOS,
      iPhone: idiom == 'phone',
      iOSAppOnMac: PlatformUiCapabilities.isIOSAppOnMac,
    );
  }

  static const _platformEnvironment = MethodChannel(
    'app.cogwheel.conduit/platform_environment',
  );

  /// Keeps [lifecycle] in front while a screen covers Flutter's view, and
  /// tells it what iOS says of the window meanwhile.
  void attach(CoverableAppLifecycle lifecycle) {
    _lifecycle = lifecycle;
    NativeScreenFlutterApi.setUp(this);
  }

  /// Takes a shown screen away when [routes], the router's, go somewhere
  /// while it is up ([routeChangeClosesNativeScreen]). The screen itself
  /// changes no route: what it hands back runs once it has gone.
  void followRoutes(ValueListenable<RouteInformation> routes) {
    _routes?.removeListener(_routeChanged);
    _routes = routes..addListener(_routeChanged);
    _route = routes.value;
  }

  /// The router's last navigation. It also notifies when it only refreshes
  /// (a redirect check), with this same value: that is no navigation.
  RouteInformation? _route;

  void _routeChanged() {
    final routes = _routes;
    if (routes == null) return;
    final navigated = !identical(routes.value, _route);
    _route = routes.value;
    if (!_shown || !navigated) return;
    if (!routeChangeClosesNativeScreen(routes.value)) return;
    DebugLogger.log('dismiss-on-route', scope: 'platform/native-screens');
    unawaited(
      _api.dismiss().catchError((Object error, StackTrace stackTrace) {
        DebugLogger.error(
          'dismiss-failed',
          scope: 'platform/native-screens',
          error: error,
          stackTrace: stackTrace,
        );
      }),
    );
  }

  @override
  void sceneActivationChanged(PlatformSceneActivation activation) {
    final lifecycle = _lifecycle;
    if (lifecycle == null) return;
    lifecycle.coveredSceneChanged(switch (activation) {
      PlatformSceneActivation.foregroundActive => AppLifecyclePhase.resumed,
      PlatformSceneActivation.foregroundInactive => AppLifecyclePhase.inactive,
      PlatformSceneActivation.background => AppLifecyclePhase.paused,
    });
    _logLifecycle('scene', lifecycle, {'activation': activation.name});
  }

  void _logLifecycle(
    String event,
    CoverableAppLifecycle lifecycle, [
    Map<String, Object?> data = const {},
  ]) {
    DebugLogger.log(
      event,
      scope: 'platform/native-screens',
      data: {
        ...data,
        'covered': lifecycle.isCovered,
        'phase': lifecycle.current?.name,
      },
    );
  }

  /// Shows [screen] and completes once it has gone, saying how.
  ///
  /// A chat the screen picks, to open or to share, is looked up by
  /// [resolveChat] once the screen has gone (the core's
  /// `resolveHandedBackChat`), and opens through [openChat] or is shared
  /// through [shareChat]; one that cannot be found here goes to [cannotOpen].
  /// A screen that cannot show runs [orElse], the Flutter screen it stands
  /// for.
  ///
  /// A lookup that has to wait (a chat past the loaded list) is dropped,
  /// found or not, when [whereShown], what Flutter shows as compared by
  /// `==`, has changed by the time it answers: the person picked another
  /// chat or went somewhere else meanwhile, and that stays.
  Future<NativeScreenOutcome> present(
    NativeScreen screen, {
    required FutureOr<Conversation?> Function(
      String chatId, {
      required bool sharing,
    })
    resolveChat,
    required Future<void> Function(Conversation chat) openChat,
    required void Function() cannotOpen,
    Object? Function()? whereShown,
    Future<void> Function(Conversation chat)? shareChat,
    Future<void> Function()? orElse,
  }) async {
    final outcome = await _show(screen);
    if (outcome is NativeScreenUnavailable) await orElse?.call();
    final (String, Future<void> Function(Conversation)?, bool)? handed =
        switch (outcome) {
          NativeScreenOpensChat(:final chatId) => (chatId, openChat, false),
          NativeScreenSharesChat(:final chatId) => (chatId, shareChat, true),
          _ => null,
        };
    if (handed case (final chatId, final act?, final sharing)) {
      final shownAsked = whereShown?.call();
      final resolving = resolveChat(chatId, sharing: sharing);
      // A listed chat answers at once: no wait before it opens.
      final Conversation? resolved;
      if (resolving is Future<Conversation?>) {
        resolved = await resolving;
        if (whereShown?.call() != shownAsked) return outcome;
      } else {
        resolved = resolving;
      }
      if (resolved case final chat?) {
        await act(chat);
      } else {
        cannotOpen();
      }
    }
    return outcome;
  }

  Future<NativeScreenOutcome> _show(NativeScreen screen) async {
    // One screen at a time: a second tap before the first screen covers
    // Flutter is not a second request, and must not end the first one's
    // bookkeeping when iOS refuses it.
    if (_shown) return const NativeScreenClosed();
    final PlatformNativeScreenResult result;
    final lifecycle = _lifecycle;
    if (lifecycle != null) {
      lifecycle.cover();
      _logLifecycle('cover', lifecycle, {'screen': screen.name});
    }
    _shown = true;
    try {
      result = await _api.present(
        PlatformNativeScreenRequest(screen: screen._platform),
      );
    } on PlatformException catch (error, stackTrace) {
      // No handler on the platform side, or it failed: Flutter stays.
      DebugLogger.error(
        'present-failed',
        scope: 'platform/native-screens',
        error: error,
        stackTrace: stackTrace,
        data: {'screen': screen.name},
      );
      return const NativeScreenUnavailable();
    } finally {
      _shown = false;
      _settle?.cancel();
      _settle = null;
      // iOS answers once Flutter's view is back, after telling Flutter so.
      if (lifecycle != null) {
        lifecycle.uncover();
        _logLifecycle('uncover', lifecycle, {'screen': screen.name});
      }
    }
    return switch (result.exit) {
      PlatformNativeScreenExit.unavailable => const NativeScreenUnavailable(),
      PlatformNativeScreenExit.closed => const NativeScreenClosed(),
      PlatformNativeScreenExit.openChat => switch (result.chatId) {
        final chatId? when chatId.isNotEmpty => NativeScreenOpensChat(chatId),
        _ => const NativeScreenClosed(),
      },
      PlatformNativeScreenExit.shareChat => switch (result.chatId) {
        final chatId? when chatId.isNotEmpty => NativeScreenSharesChat(chatId),
        _ => const NativeScreenClosed(),
      },
    };
  }
}
