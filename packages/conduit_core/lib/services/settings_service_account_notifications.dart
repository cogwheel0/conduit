part of 'settings_service.dart';

typedef _Change = AppSettings Function(AppSettings settings);

/// The notification switches: those an Open WebUI account shares between devices,
/// set here and taken from its server, and most of the device's own.
mixin _AccountNotificationPrefs on _$AppSettingsNotifier {
  /// Counts the choices made here of the switches the account shares, and
  /// keeps the last one of each, by the key it is stored under: a choice made
  /// in one account says nothing of another's.
  int _notificationChoices = 0;
  final Map<String, int> _notificationChoiceOf = {};

  /// Taken before the account's switches are read, for
  /// [applyServerNotificationPrefs].
  int get notificationChoices => _notificationChoices;

  void _notificationChosen(String key) =>
      _notificationChoiceOf[scopedPreferenceWriteKey(key)] =
          ++_notificationChoices;

  /// The changes on their way to the device, each as what shows meanwhile makes it.
  final List<_Change> _out = [];
  bool _refused = false;

  /// Shows the settings as [change] makes them while that is [saved].
  Future<void> _show(_Change change, Future<void> saved) {
    state = change(state);
    return _kept(saved, change);
  }

  Future<void> _showAll(_Change change) =>
      _show(change, SettingsService.saveSettings(change(state)));

  /// Waits for the [change] that is being [saved]. Where the device refuses it, the
  /// settings are again what is stored, with the others still on their way, and this
  /// throws. Once all of those are through, what is stored shows: one that saves all
  /// settings can have stored the refused one, too.
  Future<void> _kept(Future<void> saved, _Change change) async {
    _out.add(change);
    try {
      await saved;
    } catch (_) {
      _refused = true;
      rethrow;
    } finally {
      _out.remove(change);
      if (_refused && ref.mounted && PreferencesStore.isReady) {
        state = _out.fold(
          SettingsService._loadSettingsSync(
            ref.read(appSettingsHostDefaultsProvider),
          ),
          (settings, change) => change(settings),
        );
        _refused = _out.isNotEmpty;
      }
    }
  }

  Future<void> setNotificationsEnabled(bool value) async {
    _notificationChosen(SettingsService._notificationsEnabledKey);
    await _show(
      (s) => s.copyWith(notificationsEnabled: value),
      SettingsService.setNotificationsEnabled(value),
    );
  }

  /// The switch of what belongs to this device and no account
  /// ([deviceNotificationsEnabled]).
  Future<void> setDeviceNotificationsEnabled(bool value) async {
    final written = PreferencesStore.putOrKeep(
      SettingsService._notificationsEnabledKey,
      value,
    );
    // None of the settings changed, but who goes by them goes by this as well.
    ref.notifyListeners();
    try {
      await written;
    } catch (_) {
      if (ref.mounted) ref.notifyListeners();
      rethrow;
    }
  }

  Future<void> setNotificationSound(bool value) async {
    _notificationChosen(SettingsService._notificationSoundKey);
    await _show(
      (s) => s.copyWith(notificationSound: value),
      SettingsService.setNotificationSound(value),
    );
  }

  Future<void> setNotificationSoundAlways(bool value) async {
    _notificationChosen(SettingsService._notificationSoundAlwaysKey);
    await _show(
      (s) => s.copyWith(notificationSoundAlways: value),
      SettingsService.setNotificationSoundAlways(value),
    );
  }

  Future<void> setNotificationInAppBanner(bool value) async {
    await _show(
      (s) => s.copyWith(notificationInAppBanner: value),
      SettingsService.setNotificationInAppBanner(value),
    );
  }

  Future<void> setNotificationSystem(bool value) async {
    await _show(
      (s) => s.copyWith(notificationSystem: value),
      SettingsService.setNotificationSystem(value),
    );
  }

  Future<void> setNotificationChatEnabled(bool value) async {
    await _show(
      (s) => s.copyWith(notificationChatEnabled: value),
      SettingsService.setNotificationChatEnabled(value),
    );
  }

  Future<void> setNotificationChannelEnabled(bool value) async {
    await _show(
      (s) => s.copyWith(notificationChannelEnabled: value),
      SettingsService.setNotificationChannelEnabled(value),
    );
  }

  Future<void> setNotificationScheduledEnabled(bool value) async {
    await _show(
      (s) => s.copyWith(notificationScheduledEnabled: value),
      SettingsService.setNotificationScheduledEnabled(value),
    );
  }

  Future<void> setNotificationWaitingEnabled(bool value) async {
    await _show(
      (s) => s.copyWith(notificationWaitingEnabled: value),
      SettingsService._putPreference(
        SettingsService._notificationWaitingEnabledKey,
        value,
      ),
    );
  }

  Future<void> setNotificationOpenWebUiScheduledEnabled(bool value) async {
    // Stored first: notifications read the stored choice, as soon as the
    // change is seen. The store holds it at once (a sign-out clearing refuses
    // it): what it holds is shown, and only then the disk is waited for.
    final stored = SettingsService.setNotificationOpenWebUiScheduledEnabled(
      value,
    );
    const key = SettingsService._notificationOpenWebUiScheduledKey;
    state = state.copyWith(
      notificationOpenWebUiScheduledEnabled:
          SettingsService._getPreference<bool>(key) ?? false,
    );
    await _kept(stored, (s) => s);
  }

  /// Applies the three server-synced notification prefs fetched from Open WebUI
  /// without echoing them back to the server. Used at bootstrap so the server
  /// stays authoritative for cross-device parity. Only writes when a value
  /// actually changed to avoid spurious rebuilds.
  ///
  /// They are stored under [accountId], the account they were fetched for:
  /// a switch can complete before or while they are written, and they must
  /// not land under the account that took over.
  ///
  /// A switch flipped here since the read began ([readAt], what
  /// [notificationChoices] was then), or while the others are written, is newer
  /// than the server's answer, and stays.
  Future<void> applyServerNotificationPrefs({
    required String accountId,
    bool? enabled,
    bool? sound,
    bool? soundAlways,
    int? readAt,
  }) async {
    final since = readAt ?? _notificationChoices;
    String key(String baseKey) =>
        accountScopedPreferenceKey(baseKey, accountId);
    bool chosenSince(String baseKey) =>
        (_notificationChoiceOf[key(baseKey)] ?? 0) > since;
    bool? unlessChosen(String baseKey, bool? value) =>
        chosenSince(baseKey) ? null : value;
    enabled = unlessChosen(SettingsService._notificationsEnabledKey, enabled);
    sound = unlessChosen(SettingsService._notificationSoundKey, sound);
    soundAlways = unlessChosen(
      SettingsService._notificationSoundAlwaysKey,
      soundAlways,
    );
    void show() {
      if (currentPreferenceAccountId() != accountId) return;
      final next = state.copyWith(
        notificationsEnabled: enabled,
        notificationSound: sound,
        notificationSoundAlways: soundAlways,
      );
      if (next != state) state = next;
    }

    show();
    final written = {
      SettingsService._notificationsEnabledKey: ?enabled,
      SettingsService._notificationSoundKey: ?sound,
      SettingsService._notificationSoundAlwaysKey: ?soundAlways,
    };
    // Read from the server for an account that can be signed out of and
    // removed meanwhile: what lands for it then goes too.
    try {
      for (final MapEntry(key: baseKey, :value) in written.entries) {
        await PreferencesStore.putCheckedIf(
          key(baseKey),
          value,
          canWrite: () => !chosenSince(baseKey),
        );
      }
    } finally {
      await removeClearedAccountPreferences(written.keys.map(key));
    }
    // Switching away and back while these were written reloads the settings
    // from the ones written by then. Show what is stored once they all are:
    // a choice the user made meanwhile is stored after the server's, and
    // stays.
    if (currentPreferenceAccountId() != accountId) return;
    bool? stored(String baseKey) => PreferencesStore.getBool(key(baseKey));
    final next = state.copyWith(
      notificationsEnabled: stored(SettingsService._notificationsEnabledKey),
      notificationSound: stored(SettingsService._notificationSoundKey),
      notificationSoundAlways: stored(
        SettingsService._notificationSoundAlwaysKey,
      ),
    );
    if (next != state) state = next;
  }
}
