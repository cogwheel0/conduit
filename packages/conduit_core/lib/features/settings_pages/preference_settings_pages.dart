import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show
        chatDataControlsEntryVisibleProvider,
        directChatsReachOpenWebUiProvider;
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart';
import 'package:conduit_core/features/direct_connections/services/direct_model_registry.dart'
    show DirectModelSource, directBindingOf;
import 'package:conduit_core/l10n/core_strings.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_theme/conduit_theme.dart';
import 'package:riverpod/misc.dart' show ProviderListenable;
import 'package:riverpod/riverpod.dart';

import 'chat_data_settings_page.dart';
import 'models/settings_page.dart';
import 'settings_page_parts.dart';

const settingsPrivacyPageId = 'privacy';
const settingsDataPageId = 'data';
const settingsAppearancePageId = 'appearance';
const settingsAccessibilityPageId = 'accessibility';
// The phone's existing Connection route.
const _connection = 'data-connection';

bool isPreferenceSettingsPage(String id) => const {
  settingsPrivacyPageId,
  settingsDataPageId,
  _connection,
  settingsAppearancePageId,
  settingsAccessibilityPageId,
}.contains(id);

/// Both the page and settings.setApp write these device preferences.
final settingsThemeProvider = Provider.autoDispose((ref) {
  final storage = ref.watch(optimizedStorageServiceProvider);
  return (
    StoredThemeMode.parse(storage.getThemeMode()),
    paletteById(storage.getThemePaletteId()),
  );
});

/// Whether Start Temporary Chats does anything: the account may have them, or
/// a model of this device is there, which needs no right of the account's.
bool _temporaryDefaultCounts(T Function<T>(ProviderListenable<T>) read) =>
    read(temporaryChatAllowedProvider) ||
    (read(modelsProvider).value ?? const <Model>[]).any(
      (model) => directBindingOf(model)?.source == DirectModelSource.device,
    );

SettingsPage? preferenceSettingsPage(Ref ref, String id, CoreStrings s) {
  if (!isPreferenceSettingsPage(id)) return null;
  final settings = ref.watch(appSettingsProvider);
  switch (id) {
    case settingsPrivacyPageId:
      final libre =
          ref.watch(primaryAccountKindProvider) == PrimaryAccountKind.libreChat;
      final enforced = !libre && ref.watch(temporaryChatEnforcedProvider);
      final allowed = _temporaryDefaultCounts(ref.watch);
      return settingsListPage(
        id: id,
        title: s.settingsPrivacy,
        rows: [
          if (libre)
            SettingsRow(
              id: 'temporary-chat-unavailable',
              title: s.temporaryChatByDefault,
              kind: SettingsRowKind.info,
              subtitle: s.libreChatTemporaryChatOff,
              symbol: SettingsSymbol.lock,
            )
          else
            settingsToggle(
              'temporary-chat-default',
              s.temporaryChatByDefault,
              enforced || allowed && settings.temporaryChatByDefault,
              subtitle: allowed
                  ? s.temporaryChatByDefaultDescription
                  : s.temporaryChatsTurnedOff,
              symbol: SettingsSymbol.clockArrowCirclepath,
            ).copyWith(disabled: enforced || !allowed),
        ],
      );
    case settingsDataPageId:
    case _connection:
      final syncHistory = ref.watch(directChatsReachOpenWebUiProvider)
          ? ref.watch(directHistoryPolicyProvider) ==
                DirectHistoryPolicy.syncWithOpenWebUI
          : null;
      return SettingsPage(
        id: id,
        title: s.settingsData,
        sections: [
          SettingsSection(
            rows: [_transport(ref, s, settings.socketTransportMode)],
          ),
          if (id == settingsDataPageId &&
              ref.watch(chatDataControlsEntryVisibleProvider))
            SettingsSection(
              rows: [
                SettingsRow(
                  id: settingsChatDataPageId,
                  title: s.chatDataControlsTitle,
                  opens: settingsChatDataPageId,
                  symbol: SettingsSymbol.textBubble,
                ),
              ],
            ),
          if (syncHistory != null)
            SettingsSection(
              footer: syncHistory
                  ? s.syncDirectHistorySubtitle
                  : s.directHistoryLocalOnlySubtitle,
              rows: [
                settingsToggle(
                  'direct.history-sync',
                  s.syncDirectHistory,
                  syncHistory,
                  symbol: SettingsSymbol.arrowClockwise,
                ),
              ],
            ),
          SettingsSection(
            footer: s.advancedFeaturesFooter,
            rows: [
              settingsToggle(
                'advanced-features',
                s.advancedFeatures,
                settings.advancedFeaturesEnabled,
                subtitle: s.advancedFeaturesDescription,
                symbol: SettingsSymbol.gearshape2,
              ),
            ],
          ),
        ],
      );
    case settingsAppearancePageId:
      final (mode, palette) = ref.watch(settingsThemeProvider);
      return _appearance(s, settings, mode, palette);
    case settingsAccessibilityPageId:
      return settingsListPage(
        id: id,
        title: s.settingsAccessibility,
        rows: [
          settingsToggle(
            'high-contrast',
            s.settingsHighContrast,
            settings.highContrast,
            symbol: SettingsSymbol.circleFill,
          ),
          settingsToggle(
            'reduce-motion',
            s.settingsReduceMotion,
            settings.reduceMotion,
            symbol: SettingsSymbol.display,
          ),
          SettingsRow(
            id: 'animation-speed',
            kind: SettingsRowKind.slider,
            title: s.settingsAnimationSpeed,
            symbol: SettingsSymbol.waveformPath,
            disabled: settings.reduceMotion,
            value: SettingsValue.number(
              settings.animationSpeed.clamp(0.5, 2.0),
            ),
            min: 0.5,
            max: 2,
            divisions: 15,
          ),
          settingsToggle(
            'disable-haptics-streaming',
            s.disableHapticsWhileStreaming,
            settings.disableHapticsWhileStreaming,
            subtitle: s.disableHapticsWhileStreamingDescription,
            symbol: SettingsSymbol.waveformPath,
          ),
        ],
      );
  }
  return null;
}

SettingsRow _transport(Ref ref, CoreStrings s, String mode) {
  final available = ref.watch(openWebUiAccountAvailableProvider)
      ? ref.watch(socketTransportOptionsProvider)
      : null;
  if (available != null &&
      available.allowPolling &&
      available.allowWebsocketOnly) {
    return SettingsRow(
      id: 'transport-mode',
      title: s.transportMode,
      symbol: SettingsSymbol.network,
      kind: SettingsRowKind.segment,
      value: SettingsValue.text(mode == 'ws' ? 'ws' : 'polling'),
      options: [
        SettingsOption(id: 'polling', label: s.transportModePolling),
        SettingsOption(id: 'ws', label: s.transportModeWs),
      ],
    );
  }
  return SettingsRow(
    id: 'transport-fixed',
    title: s.transportMode,
    kind: SettingsRowKind.info,
    symbol: SettingsSymbol.network,
    subtitle: switch (available) {
      null => s.settingsTransportSignIn,
      _ when available.allowPolling => s.transportModePolling,
      _ when available.allowWebsocketOnly => s.transportModeWs,
      _ => s.socketTransportUnknown,
    },
  );
}

SettingsPage _appearance(
  CoreStrings s,
  AppSettings settings,
  StoredThemeMode mode,
  ThemePalette palette,
) {
  List<int> preview(ThemeVariant v) => [
    v.background,
    v.foreground,
    v.card,
    v.border,
  ];
  final labels = {
    'themePaletteConduitLabel': s.themePaletteConduitLabel,
    'themePaletteClaudeLabel': s.themePaletteClaudeLabel,
    'themePaletteT3ChatLabel': s.themePaletteT3ChatLabel,
    'themePaletteCatppuccinLabel': s.themePaletteCatppuccinLabel,
    'themePaletteTangerineLabel': s.themePaletteTangerineLabel,
  };
  return SettingsPage(
    id: settingsAppearancePageId,
    title: s.settingsAppearance,
    sections: [
      SettingsSection(
        rows: [
          SettingsRow(
            id: 'theme-light',
            title: s.colorScheme,
            kind: SettingsRowKind.appearanceTiles,
            symbol: SettingsSymbol.display,
            value: SettingsValue.text(mode.name),
            options: [
              SettingsOption(
                id: 'system',
                label: s.system,
                swatches: preview(palette.light),
                darkSwatches: preview(palette.dark),
              ),
              SettingsOption(
                id: 'light',
                label: s.themeLight,
                swatches: preview(palette.light),
              ),
              SettingsOption(
                id: 'dark',
                label: s.themeDark,
                swatches: preview(palette.dark),
              ),
            ],
          ),
        ],
      ),
      SettingsSection(
        footer: s.citationBackgroundDescription,
        rows: [
          SettingsRow(
            id: 'theme-palette',
            title: s.themePalette,
            kind: SettingsRowKind.searchablePicker,
            symbol: SettingsSymbol.circleFill,
            value: SettingsValue.text(palette.id),
            options: [
              for (final p in kConduitPalettes)
                SettingsOption(
                  id: p.id,
                  label: labels[p.labelKey] ?? p.id,
                  swatches: [p.light.primary],
                  darkSwatches: [p.dark.primary],
                ),
            ],
          ),
          settingsToggle(
            'citation-background',
            s.citationBackground,
            settings.citationBackground,
            symbol: SettingsSymbol.textBubble,
          ),
        ],
      ),
      SettingsSection(
        footer: s.slidingSidebarDescription,
        rows: [
          settingsToggle(
            'sliding-sidebar',
            s.slidingSidebar,
            settings.slidingSidebarEnabled,
            symbol: SettingsSymbol.squareOnSquare,
          ),
        ],
      ),
    ],
  );
}

Future<void> actOnPreferenceSettingsPage(
  Ref ref,
  String pageId,
  String rowId,
  SettingsValue? value,
) async {
  final settings = ref.read(appSettingsProvider.notifier);
  switch ((pageId, rowId, value)) {
    case (
      settingsPrivacyPageId,
      'temporary-chat-default',
      SettingsFlag(:final on),
    ):
      if (ref.read(primaryAccountKindProvider) !=
              PrimaryAccountKind.libreChat &&
          !ref.read(temporaryChatEnforcedProvider) &&
          _temporaryDefaultCounts(ref.read)) {
        await settings.setTemporaryChatByDefault(on);
      }
    case (
      settingsDataPageId || _connection,
      'transport-mode',
      SettingsText(:final text),
    ):
      if (!ref.read(openWebUiAccountAvailableProvider)) return;
      final available = ref.read(socketTransportOptionsProvider);
      if (available.allowPolling &&
          available.allowWebsocketOnly &&
          (text == 'ws' || text == 'polling')) {
        await settings.setSocketTransportMode(text);
      }
    case (
      settingsDataPageId || _connection,
      'direct.history-sync',
      SettingsFlag(:final on),
    ):
      if (ref.read(directChatsReachOpenWebUiProvider)) {
        await ref
            .read(directHistoryPolicyProvider.notifier)
            .setPolicy(
              on
                  ? DirectHistoryPolicy.syncWithOpenWebUI
                  : DirectHistoryPolicy.localOnly,
            );
      }
    case (
      settingsDataPageId || _connection,
      'advanced-features',
      SettingsFlag(:final on),
    ):
      await settings.setAdvancedFeaturesEnabled(on);
    case (settingsAppearancePageId, 'theme-light', SettingsText(:final text)):
      if (!StoredThemeMode.values.asNameMap().containsKey(text)) return;
      await ref.read(optimizedStorageServiceProvider).setThemeMode(text);
      if (ref.mounted) ref.invalidate(settingsThemeProvider);
    case (settingsAppearancePageId, 'theme-palette', SettingsText(:final text)):
      if (!kConduitPalettes.any((p) => p.id == text)) return;
      await ref.read(optimizedStorageServiceProvider).setThemePaletteId(text);
      if (ref.mounted) ref.invalidate(settingsThemeProvider);
    case (
      settingsAppearancePageId,
      'citation-background',
      SettingsFlag(:final on),
    ):
      await settings.setCitationBackground(on);
    case (settingsAppearancePageId, 'sliding-sidebar', SettingsFlag(:final on)):
      await settings.setSlidingSidebarEnabled(on);
    case (
      settingsAccessibilityPageId,
      'high-contrast',
      SettingsFlag(:final on),
    ):
      await settings.setHighContrast(on);
    case (
      settingsAccessibilityPageId,
      'reduce-motion',
      SettingsFlag(:final on),
    ):
      await settings.setReduceMotion(on);
    case (
      settingsAccessibilityPageId,
      'animation-speed',
      SettingsNumber(:final number),
    ):
      if (!ref.read(appSettingsProvider).reduceMotion &&
          number >= 0.5 &&
          number <= 2.0) {
        await settings.setAnimationSpeed(number);
      }
    case (
      settingsAccessibilityPageId,
      'disable-haptics-streaming',
      SettingsFlag(:final on),
    ):
      await settings.setDisableHapticsWhileStreaming(on);
  }
}
