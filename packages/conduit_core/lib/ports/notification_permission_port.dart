/// The device's own answer to whether this app may show notifications,
/// whatever the app's switches say.
enum NotificationPermission { allowed, refused, notAsked }

/// Reads and asks for that answer.
abstract interface class NotificationPermissionPort {
  /// The answer now, without asking. Null where the device can't tell.
  Future<NotificationPermission?> current();

  /// Shows the system's question, which the device does once.
  Future<void> request();

  /// Waits until the system's question covers nothing of the person's: the app
  /// is in front with nothing lying over its page, and with [keyboardDown] no
  /// keyboard is up. False when that does not come soon.
  Future<bool> calm({required bool keyboardDown});
}

/// For a host with no such question, or none that this app may ask.
class NullNotificationPermissionPort implements NotificationPermissionPort {
  const NullNotificationPermissionPort();

  @override
  Future<NotificationPermission?> current() async => null;

  @override
  Future<void> request() async {}

  @override
  Future<bool> calm({required bool keyboardDown}) async => false;
}
