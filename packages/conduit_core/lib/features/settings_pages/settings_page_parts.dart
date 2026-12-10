/// What every Settings page's rule builds from: where a server's answer
/// stands, the rows that say so, and the layout of a page that is one list.
library;

import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/l10n/core_strings.dart';

import 'models/settings_page.dart';

/// Where what a page waits on from the server stands.
enum SettingsLoad {
  /// Nothing to show yet.
  loading,
  ready,
  failed,
}

/// [value] as a page sees it. A refresh or a retry that still has the last
/// answer shows that answer, and one with none is still loading, as a
/// reader of the provider's `future` waits either out. An answer kept
/// while the provider loads again because what it reads changed (another
/// account, another server) is the last one's, and is not shown. Only a
/// failure that is not being tried again fails the page.
SettingsLoad settingsLoadOf(AsyncValue<Object?> value) {
  if (value.isLoading) {
    return value.hasValue && !value.isReloading
        ? SettingsLoad.ready
        : SettingsLoad.loading;
  }
  return value.hasError ? SettingsLoad.failed : SettingsLoad.ready;
}

/// The row a page shows while it waits.
SettingsRow settingsLoadingRow(CoreStrings strings, String pageId) =>
    SettingsRow(
      id: '$pageId-loading',
      title: strings.loadingShort,
      symbol: SettingsSymbol.ellipsisCircle,
      kind: SettingsRowKind.info,
    );

/// The row a page shows in place of what it could not read.
SettingsRow settingsErrorRow(String pageId, String title) => SettingsRow(
  id: '$pageId-error',
  title: title,
  symbol: SettingsSymbol.exclamationmarkTriangle,
  kind: SettingsRowKind.info,
);

/// A page that is one list of rows, laid out as Settings lays one out: the
/// rows in one group with [footer] under it, and the destructive rows in a
/// group of their own below.
SettingsPage settingsListPage({
  required String id,
  required String title,
  required List<SettingsRow> rows,
  String? footer,
  SettingsDiscardPrompt? discardPrompt,
}) {
  final plain = [
    for (final row in rows)
      if (!row.destructive) row,
  ];
  final destructive = [
    for (final row in rows)
      if (row.destructive) row,
  ];
  return SettingsPage(
    id: id,
    title: title,
    discardPrompt: discardPrompt,
    sections: [
      if (plain.isNotEmpty) SettingsSection(footer: footer, rows: plain),
      if (destructive.isNotEmpty) SettingsSection(rows: destructive),
    ],
  );
}
