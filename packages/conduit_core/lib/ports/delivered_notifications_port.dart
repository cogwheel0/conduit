/// A notification the system shows: its [id] there, opaque, and the [thread]
/// it is listed under (`notificationThreadOf`).
typedef DeliveredNotification = ({String id, String thread});

/// The notifications the system already shows for this app.
abstract interface class DeliveredNotificationsPort {
  /// Removes the delivered notifications listed under any of [threads]: by
  /// iOS thread identifier, by Android group. A push and the app's own
  /// notification for one chat share one (`notificationThreadOf`).
  Future<void> cancelThreads(List<String> threads);

  /// Those shown now that are listed under a thread.
  Future<List<DeliveredNotification>> delivered();

  /// Removes the notifications named by [ids], as [delivered] gave them, and
  /// no other, whatever has arrived since.
  Future<void> cancel(List<String> ids);

  /// The host's implementation, installed once at startup.
  static DeliveredNotificationsPort hostDefault =
      const NoDeliveredNotifications();
}

/// No notification center: desktop, the daemon, and unit tests.
class NoDeliveredNotifications implements DeliveredNotificationsPort {
  const NoDeliveredNotifications();

  @override
  Future<void> cancelThreads(List<String> threads) async {}

  @override
  Future<List<DeliveredNotification>> delivered() async => const [];

  @override
  Future<void> cancel(List<String> ids) async {}
}
