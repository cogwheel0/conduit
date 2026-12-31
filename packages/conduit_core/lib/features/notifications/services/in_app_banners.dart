import 'dart:async';

import 'package:riverpod/riverpod.dart';

import '../models/app_notification.dart';

final inAppBannersProvider = Provider<InAppBanners>((ref) => InAppBanners());

/// The banners the host shows inside the app. Each goes once what it is about is on
/// screen or read, as the system's notifications do: with a screen reader on,
/// one stays until then or until it is pressed.
final class InAppBanners {
  final _shown =
      <
        ({
          int number,
          AppNotification notification,
          void Function() takeAway,
          bool Function() isThere,
        })
      >[];
  int _newest = 0;

  /// The number of the newest banner so far, for [takeAway]'s `upTo`.
  int get newest => _newest;

  void shown(
    AppNotification notification, {
    required void Function() takeAway,
    required bool Function() isThere,
  }) => _shown
    ..removeWhere((banner) => !banner.isThere())
    ..add((
      number: ++_newest,
      notification: notification,
      takeAway: takeAway,
      isThere: isThere,
    ));

  /// Takes away those that are [stale], of the ones up to number [upTo].
  void takeAway(bool Function(AppNotification) stale, {int? upTo}) {
    final gone = [
      for (final banner in _shown)
        if (banner.number <= (upTo ?? _newest) && stale(banner.notification))
          banner,
    ];
    if (gone.isEmpty) return;
    _shown.removeWhere(gone.contains);
    // A page can say what it shows while it is built, when no banner may change.
    scheduleMicrotask(() {
      for (final banner in gone) {
        banner.takeAway();
      }
    });
  }
}
