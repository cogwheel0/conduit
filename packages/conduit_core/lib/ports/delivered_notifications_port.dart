/// The notifications the system already shows for this app.
abstract interface class DeliveredNotificationsPort {
  /// Removes the delivered notifications listed under any of [threads]: by
  /// iOS thread identifier, by Android group. A push and the app's own
  /// notification for one chat share one (`notificationThreadOf`).
  Future<void> cancelThreads(List<String> threads);

  /// The host's implementation, installed once at startup.
  static DeliveredNotificationsPort hostDefault =
      const NoDeliveredNotifications();
}

/// No notification center: desktop, the daemon, and unit tests.
class NoDeliveredNotifications implements DeliveredNotificationsPort {
  const NoDeliveredNotifications();

  @override
  Future<void> cancelThreads(List<String> threads) async {}
}
