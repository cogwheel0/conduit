/// Start Temporary Chats, as every settings page that holds it shows it.
library;

import 'package:conduit_core/features/direct_connections/services/direct_model_registry.dart'
    show DirectModelSource, directBindingOf;
import 'package:conduit_core/l10n/core_strings.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:riverpod/misc.dart' show ProviderListenable;

import 'models/settings_page.dart';
import 'settings_page_parts.dart';

const settingsTemporaryChatRowId = 'temporary-chat-default';

/// What the account in charge leaves of the setting.
enum TemporaryChatDefault {
  /// The user's to choose.
  free,

  /// On: the server makes every new chat temporary.
  enforced,

  /// Off: the account may not have temporary chats, and no model of this
  /// device is there, which needs no right of the account's.
  off,
}

TemporaryChatDefault temporaryChatDefaultOf(
  T Function<T>(ProviderListenable<T>) read,
) {
  // The Open WebUI account's rights are not LibreChat's.
  if (read(primaryAccountKindProvider) == PrimaryAccountKind.libreChat) {
    return TemporaryChatDefault.free;
  }
  if (read(temporaryChatEnforcedProvider)) return TemporaryChatDefault.enforced;
  final counts =
      read(temporaryChatAllowedProvider) ||
      (read(modelsProvider).value ?? const <Model>[]).any(
        (model) => directBindingOf(model)?.source == DirectModelSource.device,
      );
  return counts ? TemporaryChatDefault.free : TemporaryChatDefault.off;
}

SettingsRow temporaryChatDefaultRow(
  CoreStrings strings,
  AppSettings settings,
  TemporaryChatDefault left,
) => settingsToggle(
  settingsTemporaryChatRowId,
  strings.temporaryChatByDefault,
  switch (left) {
    TemporaryChatDefault.free => settings.temporaryChatByDefault,
    TemporaryChatDefault.enforced => true,
    TemporaryChatDefault.off => false,
  },
  subtitle: left == TemporaryChatDefault.off
      ? strings.temporaryChatsTurnedOff
      : strings.temporaryChatByDefaultDescription,
  symbol: SettingsSymbol.clockArrowCirclepath,
).copyWith(disabled: left != TemporaryChatDefault.free);
