import 'dart:async';

import 'package:riverpod_annotation/riverpod_annotation.dart';

import 'package:conduit/platform/way_to_chat.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart'
    show AuthNavigationState, authNavigationStateProvider;
import 'package:conduit_core/features/navigation/providers/front_requests.dart';
import 'package:conduit_core/features/notifications/models/notification_scope.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show settledActiveAccountIdProvider;

import '../services/local_notification_service.dart';
import '../services/notification_tap_router.dart';

part 'notification_tap_listener.g.dart';

/// Opens tapped system notifications through [NotificationTapRouter].
///
/// Alive from app start, whichever backends are in use: a Hermes or Direct
/// notification is tapped with no Open WebUI session at all, and switching
/// or signing out of an account must not drop taps for the others.
@Riverpod(keepAlive: true)
class NotificationTapListener extends _$NotificationTapListener {
  bool _launchTapHandled = false;

  /// Its place among what is asked for: it can wait for a session.
  FrontRequest? _launchTapAsked;

  @override
  void build() {
    final local = ref.read(localNotificationServiceProvider);
    // Initialize the plugin (channel + tap handler) without requesting
    // permission — permission is requested on master-toggle opt-in.
    unawaited(local.initialize());
    // System-notification taps while the app runs route to the target.
    final subscription = local.taps.listen((tap) {
      unawaited(ref.read(notificationTapRouterProvider).openTap(tap));
    });
    ref.onDispose(subscription.cancel);
  }

  /// Opens the notification that cold-launched the app, once.
  ///
  /// [openWebUiReady] says the active Open WebUI account's session is up. A
  /// tap into an Open WebUI account waits for a call that says so, unless
  /// it is for another saved account and the active one is signed out (see
  /// [launchTapOpensWhileSignedOut]); one for Hermes or Direct opens on the
  /// first call.
  Future<void> handleLaunchTap({required bool openWebUiReady}) async {
    if (_launchTapHandled) return;
    final local = ref.read(localNotificationServiceProvider);
    // Ensure the plugin finished native init before querying the launch
    // intent: on Android getNotificationAppLaunchDetails() returns null until
    // then, so racing it would silently drop the deep link. initialize() is
    // idempotent and shares the in-flight future started in build().
    await local.initialize();
    final tap = await local.launchTap();
    if (tap == null || _launchTapHandled || !ref.mounted) return;
    final asked = _launchTapAsked ??= askForFront(ref.read);
    final scope = NotificationScope.tryParse(tap.scope);
    final needsOpenWebUi =
        tap.scope == null || scope is OpenWebUiNotificationScope;
    if (needsOpenWebUi &&
        !openWebUiReady &&
        !launchTapOpensWhileSignedOut(ref, scope)) {
      return;
    }
    _launchTapHandled = true;
    if (gaveWay(ref.read, asked)) return;
    await ref.read(notificationTapRouterProvider).openTap(tap);
  }
}

/// Whether a cold-launch tap into [scope] opens before the active Open
/// WebUI account's session is up: it is for another saved account, and the
/// active one turned out to be signed out or stuck in an error, so that
/// session is not coming soon.
/// The tap router switches to the tapped account, or opens its sign-in.
///
/// A tap with no account, or for the active one, still waits: it opens in
/// that account once it is signed in to.
bool launchTapOpensWhileSignedOut(Ref ref, NotificationScope? scope) {
  if (scope is! OpenWebUiNotificationScope) return false;
  if (!const {
    AuthNavigationState.needsLogin,
    AuthNavigationState.error,
  }.contains(ref.read(authNavigationStateProvider))) {
    return false;
  }
  return scope.accountId != ref.read(settledActiveAccountIdProvider);
}
