import 'dart:async';

import 'package:conduit_core/conduit_core.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:permission_handler/permission_handler.dart';

import '../core/services/native_sheet_bridge.dart';
import '../shared/services/navigation_service.dart';
import '../shared/widgets/platform_ui/platform_ui.dart'
    show PlatformUiCapabilities;
import '../shared/widgets/themed_sheets.dart';

/// Android's permission reads the same before it was ever asked for and once it
/// was refused for good: the app remembers that it asked.
Future<void> noteNotificationsAsked() =>
    PreferencesStore.put(PreferenceKeys.notificationPermissionAsked, true);

/// The phone's [NotificationPermissionPort].
final class PhoneNotificationPermission implements NotificationPermissionPort {
  const PhoneNotificationPermission({required this._ask});

  final Future<void> Function() _ask;

  /// How long the page may be covered before the question is left for later.
  static const _patience = Duration(seconds: 10);

  @override
  Future<NotificationPermission?> current() async {
    final status = await Permission.notification.status;
    if (status.isGranted || status.isLimited || status.isProvisional) {
      return NotificationPermission.allowed;
    }
    // iOS tells a refusal from a question not asked yet.
    if (!status.isDenied || !PlatformUiCapabilities.asksToNotify) {
      return NotificationPermission.refused;
    }
    if (defaultTargetPlatform != TargetPlatform.android) {
      return NotificationPermission.notAsked;
    }
    final asked =
        PreferencesStore.getBool(PreferenceKeys.notificationPermissionAsked) ??
        false;
    return asked || await Permission.notification.shouldShowRequestRationale
        ? NotificationPermission.refused
        : NotificationPermission.notAsked;
  }

  @override
  Future<void> request() async {
    await _ask();
    await noteNotificationsAsked();
  }

  @override
  Future<bool> calm({required bool keyboardDown}) {
    final watch = _Calm(keyboardDown: keyboardDown);
    return watch.reached
        .timeout(_patience, onTimeout: () => false)
        .whenComplete(watch.dispose);
  }
}

class _Calm with WidgetsBindingObserver {
  _Calm({required this.keyboardDown}) {
    _binding.addObserver(this);
    NavigationService.pageChanges.addListener(_look);
    ThemedSheets.activeSheetListenable.addListener(_look);
    _settings = _sheets.events.listen((event) {
      if (event is NativeSheetDismissed) _look();
    });
    _look();
  }

  final bool keyboardDown;
  final _reached = Completer<bool>();
  bool _looking = false;
  late final StreamSubscription<NativeSheetEvent> _settings;

  /// Its Settings is no route of the app's.
  static NativeSheetBridge get _sheets => NativeSheetBridge.instance;

  Future<bool> get reached => _reached.future;

  static WidgetsBinding get _binding => WidgetsBinding.instance;

  /// After the frame: a page tells of its changes while it is built.
  void _look() {
    if (_looking) return;
    _looking = true;
    _binding
      ..addPostFrameCallback((_) {
        _looking = false;
        if (_reached.isCompleted) return;
        final keyboard = _binding.platformDispatcher.views.any(
          (view) => view.viewInsets.bottom > 0,
        );
        if (_binding.lifecycleState == AppLifecycleState.resumed &&
            !NavigationService.isUnderPopup &&
            !_sheets.settingsSheetOpen &&
            !(keyboardDown && keyboard)) {
          _reached.complete(true);
        }
      })
      ..ensureVisualUpdate();
  }

  @override
  void didChangeMetrics() => _look();

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _look();
    } else if (state == AppLifecycleState.paused && !_reached.isCompleted) {
      _reached.complete(false);
    }
  }

  void dispose() {
    _binding.removeObserver(this);
    NavigationService.pageChanges.removeListener(_look);
    ThemedSheets.activeSheetListenable.removeListener(_look);
    unawaited(_settings.cancel());
  }
}
