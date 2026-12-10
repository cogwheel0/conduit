import 'package:conduit_core/l10n/core_strings.dart';

import 'models/settings_page.dart';

/// The kinds every client draws, whatever it lists.
const Set<SettingsRowKind> settingsFloorKinds = {
  SettingsRowKind.navigation,
  SettingsRowKind.info,
};

/// The simpler kind that can stand for each kind, where one can: it shows
/// the same value and sends back the same one.
///
/// Kinds with no entry have none. A secret is never shown in a plain field,
/// and a switch, a slider, a date or a line of text has nothing simpler
/// that sends its value.
const Map<SettingsRowKind, SettingsRowKind> _simpler = {
  SettingsRowKind.multilineTextField: SettingsRowKind.textField,
  SettingsRowKind.searchablePicker: SettingsRowKind.dropdown,
  SettingsRowKind.dropdown: SettingsRowKind.segment,
  SettingsRowKind.segment: SettingsRowKind.dropdown,
  SettingsRowKind.appearanceTiles: SettingsRowKind.segment,
  SettingsRowKind.diffLine: SettingsRowKind.readOnlyText,
  SettingsRowKind.readOnlyText: SettingsRowKind.info,
  SettingsRowKind.code: SettingsRowKind.multilineTextField,
};

/// [row] as [client] can draw it: itself, or with the nearest simpler kind
/// the client draws, or else its title with a line saying this version
/// cannot show it.
SettingsRow settingsRowFor(
  SettingsRow row,
  SettingsClient client,
  CoreStrings strings,
) {
  bool draws(SettingsRowKind kind) =>
      client.kinds.contains(kind) || settingsFloorKinds.contains(kind);
  if (draws(row.kind)) return row;

  final tried = <SettingsRowKind>{row.kind};
  // Code that only reads has nothing to type into.
  var kind = row.kind == SettingsRowKind.code && row.disabled
      ? SettingsRowKind.readOnlyText
      : _simpler[row.kind];
  while (kind != null && tried.add(kind)) {
    if (draws(kind)) return row.copyWith(kind: kind);
    kind = _simpler[kind];
  }
  return SettingsRow(
    id: row.id,
    kind: SettingsRowKind.info,
    title: row.title,
    subtitle: strings.settingsRowNotAvailable,
    symbol: row.symbol,
  );
}

/// [page] with every row as [client] can draw it.
SettingsPage settingsPageFor(
  SettingsPage page,
  SettingsClient client,
  CoreStrings strings,
) => page.copyWith(
  sections: [
    for (final section in page.sections)
      section.copyWith(
        rows: [
          for (final row in section.rows) settingsRowFor(row, client, strings),
        ],
      ),
  ],
);
