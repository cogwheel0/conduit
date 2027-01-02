/// What every Settings page's rule builds from: where a server's answer
/// stands, the rows that say so, the layout of a page that is one list, and
/// the draft of a page that saves as a whole.
library;

import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/l10n/core_strings.dart';
import 'package:conduit_core/features/chat/providers/chat_data_session.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart'
    show directModelRegistryProvider;
import 'package:conduit_core/features/direct_connections/services/direct_model_registry.dart'
    show DirectModelId;
import 'package:conduit_core/features/hermes/models/hermes_model.dart'
    show kHermesModelIdPrefix;
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/settings_service.dart';

import 'models/settings_page.dart';

/// Stands where a word is still to come: it takes a line's room, so that nothing
/// moves as the word comes, and has nothing to read out.
const settingsWordToCome = '\u00A0';

/// What Default Model is without a model of one's own: the server's choice, and
/// where there is no Open WebUI account, the app's.
String automaticModelLabel(
  CoreStrings strings, {
  required bool openWebUiAccount,
}) => openWebUiAccount ? strings.autoSelect : strings.ollamaThinkingAutomatic;

/// What Default Model in [settings] is called. One that [models] lacks, as its
/// connection is off or its server has it no more, stays chosen and is never
/// shown as its id. While nothing can be said of it ([defaultModelAwaitedProvider]),
/// it is [settingsWordToCome].
String defaultModelLabel(
  CoreStrings strings,
  AppSettings settings, {
  required List<Model> models,
  required bool openWebUiAccount,
  required bool awaited,
}) => switch (settings.defaultModel) {
  null ||
  '' => automaticModelLabel(strings, openWebUiAccount: openWebUiAccount),
  final chosen =>
    models.where((model) => model.id == chosen).firstOrNull?.name ??
        (awaited
            ? settingsWordToCome
            : strings.directConnectionUnavailableLabel),
};

/// Whether the service of the Default Model in Settings has yet to say what it
/// offers: a list without the model says nothing of it then.
final defaultModelAwaitedProvider = Provider<bool>((ref) {
  // What the account's server has said is told with its list alone.
  ref.watch(modelsProvider);
  final chosen = ref.watch(
    appSettingsProvider.select((settings) => settings.defaultModel ?? ''),
  );
  if (chosen.isEmpty) return false;
  final ofAccount =
      !chosen.startsWith(kHermesModelIdPrefix) &&
      DirectModelId.decode(chosen) == null;
  return ofAccount && accountModelsUnread(ref.watch) ||
      chosenServiceUnread(ref.watch);
});

/// The settings, with Default Model as [models] has it where it was saved by the id
/// Open WebUI knows it by.
AppSettings settingsWithListedDefault(Ref ref, List<Model> models) {
  final settings = ref.watch(appSettingsProvider);
  final listed = ref
      .watch(directModelRegistryProvider)
      .resolveOpenWebUiWireModel(models, settings.defaultModel ?? '');
  return listed == null ? settings : settings.copyWith(defaultModel: listed.id);
}

/// The id Default Model has among the models listed now, as
/// [settingsWithListedDefault] has it: what a window compares with its list.
final listedDefaultModelIdProvider = Provider<String?>((ref) {
  final id = ref.watch(
    appSettingsProvider.select((settings) => settings.defaultModel),
  );
  if (id == null ||
      id.isEmpty ||
      id.startsWith(kHermesModelIdPrefix) ||
      DirectModelId.decode(id) != null) {
    return id;
  }
  final models = ref.watch(modelsProvider).value ?? const <Model>[];
  return settingsWithListedDefault(ref, models).defaultModel;
});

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

SettingsRow settingsToggle(
  String id,
  String title,
  bool on, {
  String? subtitle,
  SettingsSymbol symbol = SettingsSymbol.circle,
}) => SettingsRow(
  id: id,
  title: title,
  subtitle: subtitle,
  symbol: symbol,
  kind: SettingsRowKind.toggle,
  value: SettingsValue.flag(on),
);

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

/// How often each page has been opened (`SettingsPages.opened`). What a
/// page holds for one visit starts over on the next.
///
/// Kept, not disposed with the page: the count names a visit, so a change
/// sent on one can tell it is not the next one's.
final settingsPageOpensProvider =
    NotifierProvider.family<SettingsPageOpens, int, String>(
      SettingsPageOpens.new,
    );

final class SettingsPageOpens extends Notifier<int> {
  SettingsPageOpens(String _);

  @override
  int build() => 0;

  /// Starts a new visit; returns its number.
  int opened() => ++state;
}

/// Each protocol window owns its own visit. A new visit can start while
/// an earlier one is still saving, even for the same page and language.
final class SettingsWindowVisit {
  SettingsWindowVisit({
    this.chatDataFiles = const ChatDataFiles(),
    this.accountCurrent,
  });
  final ChatDataFiles chatDataFiles;
  final bool Function()? accountCurrent;

  bool _closed = false;
  bool get active => !_closed;
  void close() => _closed = true;
}

/// What has been typed on a page that saves as a whole and is not saved yet,
/// by row id. The page's rule draws it over what is saved.
///
/// It lives while the page is watched, so leaving the page drops it, and it
/// starts empty on each visit and when the signed-in Open WebUI user or
/// server changes, the account `SettingsPages.act` checks.
final settingsDraftProvider = NotifierProvider.autoDispose
    .family<SettingsDraft, Map<String, String>, (String, SettingsWindowVisit?)>(
      SettingsDraft.new,
    );

final class SettingsDraft extends Notifier<Map<String, String>> {
  SettingsDraft(this.scope);

  final (String, SettingsWindowVisit?) scope;

  @override
  Map<String, String> build() {
    if (scope.$2 == null) ref.watch(settingsPageOpensProvider(scope.$1));
    ref.watch(currentUserProvider2.select((user) => user?.id));
    ref.watch(apiServiceProvider.select((api) => api?.serverConfig.id));
    return const <String, String>{};
  }

  void set(String rowId, String text) => state = {...state, rowId: text};

  void remove(String rowId) => state = {...state}..remove(rowId);

  void clear() => state = const <String, String>{};
}
