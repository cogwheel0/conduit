import 'dart:async';

import 'package:conduit_core/features/hermes/providers/hermes_room_providers.dart'
    show hermesShowRoomsProvider;
import 'package:conduit_core/features/navigation/providers/drawer_section_notifiers.dart';
import 'package:conduit_core/features/settings_pages/settings_pages.dart'
    show settingsThemeProvider;
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/host_ports.dart'
    show appLanguageTagProvider;
import 'package:conduit_core/persistence/persistence_keys.dart'
    show StoredThemeMode;
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/services/optimized_storage_service.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:riverpod/riverpod.dart';

/// Implements the app half of `settings.*`.
///
/// Reads and writes the same `PreferencesStore` keys the mobile app uses, so
/// the two front-ends agree on what a stored value means rather than each
/// inventing its own spelling of "dark".
final class SettingsService {
  SettingsService(this._container);

  final ProviderContainer _container;

  OptimizedStorageService get _storage =>
      _container.read(optimizedStorageServiceProvider);

  AppPreferences read() => AppPreferences(
    themeMode: _parseThemeMode(_storage.getThemeMode()),
    // The protocol's own default rather than a literal, so changing the
    // default is one edit in one place.
    themePaletteId: _paletteId(_storage.getThemePaletteId()),
    uiFontSize: (PreferencesStore.getInt(_uiFontSizeKey) ?? kDefaultUiFontSize)
        .clamp(kMinUiFontSize, kMaxUiFontSize),
    localeCode: _storage.getLocaleCode(),
    drawerShowPinned: _container.read(showPinnedProvider),
    drawerShowFolders: _container.read(showFoldersProvider),
    drawerShowRecent: _container.read(showRecentProvider),
    hermesShowBots: _container.read(hermesShowBotsProvider),
    hermesShowRooms: _container.read(hermesShowRoomsProvider),
  );

  /// The stored palette id, or the protocol's default when there is none.
  /// The desktop's own `zai` palette was retired for the shared ones, so a
  /// stored `zai` reads as the default (Conduit's own).
  static String _paletteId(String? stored) =>
      stored == null || stored == _retiredPaletteId
      ? const AppPreferences().themePaletteId
      : stored;

  static const _retiredPaletteId = 'zai';

  Future<AppPreferences> write(AppPreferencesPatch patch) async {
    if (patch.themeMode case final mode?) {
      await _storage.setThemeMode(mode.name);
    }
    if (patch.themePaletteId case final palette?) {
      await _storage.setThemePaletteId(palette);
    }
    if (patch.themeMode != null || patch.themePaletteId != null) {
      _container.invalidate(settingsThemeProvider);
    }
    if (patch.uiFontSize case final size?) {
      await PreferencesStore.putOrKeep(
        _uiFontSizeKey,
        size.clamp(kMinUiFontSize, kMaxUiFontSize),
      );
    }
    // Order matters only here: clearing wins over setting, so a caller that
    // sends both gets "follow the system" rather than a silent coin toss.
    if (patch.clearLocaleCode) {
      await _storage.setLocaleCode(null);
    } else if (patch.localeCode case final locale?) {
      await _storage.setLocaleCode(locale);
    }
    if (patch.clearLocaleCode || patch.localeCode != null) {
      _container.invalidate(appLanguageTagProvider);
    }
    // Through the sidebar's own providers, so a phone sidebar on screen
    // follows at once.
    if (patch.drawerShowPinned case final show?) {
      await _container.read(showPinnedProvider.notifier).set(show);
    }
    if (patch.drawerShowFolders case final show?) {
      await _container.read(showFoldersProvider.notifier).set(show);
    }
    if (patch.drawerShowRecent case final show?) {
      await _container.read(showRecentProvider.notifier).set(show);
    }
    if (patch.hermesShowBots case final show?) {
      await _container.read(hermesShowBotsProvider.notifier).set(show);
    }
    if (patch.hermesShowRooms case final show?) {
      await _container.read(hermesShowRoomsProvider.notifier).set(show);
    }
    return read();
  }

  static AppThemeMode _parseThemeMode(String? raw) =>
      switch (StoredThemeMode.parse(raw)) {
        StoredThemeMode.light => AppThemeMode.light,
        StoredThemeMode.dark => AppThemeMode.dark,
        StoredThemeMode.system => AppThemeMode.system,
      };

  /// Desktop only: the phone app has its own text scaling.
  static const String _uiFontSizeKey = 'desktop.uiFontSize';
}
