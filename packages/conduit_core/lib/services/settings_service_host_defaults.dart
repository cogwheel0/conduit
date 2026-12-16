part of 'settings_service.dart';

/// What a host uses for a setting the user has never set, in place of
/// [AppSettings]' own default. A stored value always wins, so turning a
/// setting off on a host whose default is on sticks.
///
/// Mobile keeps every default as it is. The desktop daemon overrides
/// [appSettingsHostDefaultsProvider]: a Mac always has a hardware keyboard,
/// so Enter sends there unless the user turns it off, and a Mac app asks for
/// notification permission the first time one would show, so notifications
/// start on there.
final class AppSettingsHostDefaults {
  const AppSettingsHostDefaults({
    this.sendOnEnter = false,
    this.notificationsEnabled = false,
  });

  /// `sendOnEnter` while the user has never set it.
  final bool sendOnEnter;

  /// `notificationsEnabled` while neither the user nor the server has set it.
  final bool notificationsEnabled;

  @override
  bool operator ==(Object other) =>
      other is AppSettingsHostDefaults &&
      other.sendOnEnter == sendOnEnter &&
      other.notificationsEnabled == notificationsEnabled;

  @override
  int get hashCode => Object.hash(sendOnEnter, notificationsEnabled);
}

/// The host's [AppSettingsHostDefaults]: none unless the host overrides it.
final appSettingsHostDefaultsProvider = Provider<AppSettingsHostDefaults>(
  (ref) => const AppSettingsHostDefaults(),
);
