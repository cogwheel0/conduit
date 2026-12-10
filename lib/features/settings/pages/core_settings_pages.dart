import 'dart:async';

import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit_core/features/settings_pages/settings_pages.dart'
    as core;
import 'package:conduit_core/services/settings_service.dart'
    show appSettingsProvider;
import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/services/native_sheet_bridge.dart';
import '../../../core/services/native_sheet_hydration_service.dart';
import '../../../core/utils/native_sheet_utils.dart'
    show buildNativeLoadingDetail;
import '../settings_page_module.dart';
import '../settings_pages.dart';

/// Who the core describes a page for: this platform, and every row kind,
/// as both the native sheet and Flutter's pages draw each one.
core.SettingsClient settingsClientFor(TargetPlatform platform) =>
    core.SettingsClient(
      platform: platform == TargetPlatform.android
          ? core.SettingsPlatform.android
          : core.SettingsPlatform.ios,
      kinds: core.SettingsRowKind.values.toSet(),
    );

/// [page] as both renderers take a page.
NativeSheetDetailConfig nativeSheetDetailOf(core.SettingsPage page) =>
    NativeSheetDetailConfig(
      id: page.id,
      title: page.title,
      sections: [
        for (final section in page.sections)
          NativeSheetSectionConfig(
            title: section.title,
            footer: section.footer,
            reorderActionId: section.reorderId,
            items: [for (final row in section.rows) _item(row)],
          ),
      ],
      confirmActionId: page.confirmId,
      confirmActionLabel: page.confirmLabel,
      discardPrompt: switch (page.discardPrompt) {
        null => null,
        final prompt => NativeSheetDiscardPrompt(
          title: prompt.title,
          message: prompt.message,
          discardLabel: prompt.discardLabel,
          keepLabel: prompt.keepLabel,
        ),
      },
      busy: page.busy,
      edited: page.edited,
    );

NativeSheetItemConfig _item(core.SettingsRow row) => NativeSheetItemConfig(
  // A renderer opens the page a row's id names.
  id: row.opens ?? row.id,
  title: row.title,
  subtitle: row.subtitle,
  sfSymbol: row.symbol,
  kind: _kind(row.kind),
  value: nativeSheetValueOf(row.value),
  placeholder: row.placeholder,
  options: [
    for (final option in row.options)
      NativeSheetOptionConfig(
        id: option.id,
        label: option.label,
        subtitle: option.subtitle,
        sfSymbol: option.symbol,
        enabled: option.enabled,
        destructive: option.destructive,
        filterGroup: option.filterGroup,
        swatches: option.swatches,
        darkSwatches: option.darkSwatches,
      ),
  ],
  min: row.min,
  max: row.max,
  divisions: row.divisions,
  keyboard: switch (row.keyboard) {
    null => null,
    core.SettingsKeyboard.url => NativeSheetKeyboard.url,
    core.SettingsKeyboard.email => NativeSheetKeyboard.email,
    core.SettingsKeyboard.number => NativeSheetKeyboard.number,
    core.SettingsKeyboard.decimal => NativeSheetKeyboard.decimal,
  },
  passwordRole: switch (row.passwordRole) {
    null => null,
    core.SettingsPasswordRole.current => NativeSheetPasswordRole.current,
    core.SettingsPasswordRole.newPassword =>
      NativeSheetPasswordRole.newPassword,
  },
  filterAllLabel: row.filterAllLabel,
  showsDisclosure: row.showsDisclosure,
  destructive: row.destructive,
  accent: row.accent,
  checked: row.checked,
  disabled: row.disabled,
  confirmMessage: row.confirmMessage,
);

NativeSheetItemKind _kind(core.SettingsRowKind kind) => switch (kind) {
  core.SettingsRowKind.navigation => NativeSheetItemKind.navigation,
  core.SettingsRowKind.textField => NativeSheetItemKind.textField,
  core.SettingsRowKind.multilineTextField =>
    NativeSheetItemKind.multilineTextField,
  core.SettingsRowKind.secureTextField => NativeSheetItemKind.secureTextField,
  core.SettingsRowKind.dropdown => NativeSheetItemKind.dropdown,
  core.SettingsRowKind.searchablePicker => NativeSheetItemKind.searchablePicker,
  core.SettingsRowKind.toggle => NativeSheetItemKind.toggle,
  core.SettingsRowKind.segment => NativeSheetItemKind.segment,
  core.SettingsRowKind.slider => NativeSheetItemKind.slider,
  core.SettingsRowKind.info => NativeSheetItemKind.info,
  core.SettingsRowKind.readOnlyText => NativeSheetItemKind.readOnlyText,
  core.SettingsRowKind.appearanceTiles => NativeSheetItemKind.appearanceTiles,
  core.SettingsRowKind.date => NativeSheetItemKind.date,
  core.SettingsRowKind.time => NativeSheetItemKind.time,
  core.SettingsRowKind.diffLine => NativeSheetItemKind.diffLine,
  core.SettingsRowKind.code => NativeSheetItemKind.code,
};

/// A row's value as the renderers hold it.
Object? nativeSheetValueOf(core.SettingsValue? value) => switch (value) {
  null => null,
  core.SettingsFlag(:final on) => on,
  core.SettingsText(:final text) => text,
  core.SettingsNumber(:final number) => number,
  core.SettingsOrder(:final ids) => ids,
};

/// What a renderer sent for a row of [kind], as the core takes it back;
/// null for a tap, or for a value the row cannot hold.
core.SettingsValue? settingsValueFrom(
  core.SettingsRowKind kind,
  Object? value,
) => switch (kind) {
  core.SettingsRowKind.toggle =>
    value is bool ? core.SettingsValue.flag(value) : null,
  core.SettingsRowKind.slider =>
    value is num ? core.SettingsValue.number(value.toDouble()) : null,
  core.SettingsRowKind.textField ||
  core.SettingsRowKind.multilineTextField ||
  core.SettingsRowKind.secureTextField ||
  core.SettingsRowKind.code ||
  core.SettingsRowKind.dropdown ||
  core.SettingsRowKind.searchablePicker ||
  core.SettingsRowKind.segment ||
  core.SettingsRowKind.appearanceTiles ||
  core.SettingsRowKind.date ||
  core.SettingsRowKind.time =>
    value is String ? core.SettingsValue.text(value) : null,
  core.SettingsRowKind.navigation ||
  core.SettingsRowKind.info ||
  core.SettingsRowKind.readOnlyText ||
  core.SettingsRowKind.diffLine => null,
};

/// A dragged section's new order, as the core takes it back; null unless
/// every entry is a row id.
core.SettingsValue? settingsOrderFrom(Object? value) =>
    value is List && value.every((id) => id is String)
    ? core.SettingsValue.order(List<String>.from(value))
    : null;

/// [page] as a renderer shows it once it has made [value] of [id] itself:
/// a switch flipped, a choice made, text committed, rows dragged.
core.SettingsPage settingsPageAsDrawn(
  core.SettingsPage page,
  String id,
  core.SettingsValue? value,
) {
  if (value == null) return page;
  return page.copyWith(
    sections: [
      for (final section in page.sections)
        if (value is core.SettingsOrder && section.reorderId == id)
          section.copyWith(
            rows: [
              for (final rowId in value.ids)
                ...section.rows.where((row) => row.id == rowId),
              ...section.rows.where((row) => !value.ids.contains(row.id)),
            ],
          )
        else
          section.copyWith(
            rows: [
              for (final row in section.rows)
                row.id == id &&
                        row.opens == null &&
                        value is! core.SettingsOrder
                    ? row.copyWith(value: value)
                    : row,
            ],
          ),
    ],
  );
}

/// Settings › Chats and every page under it, as the core describes them.
///
/// A page is watched from when it appears until it is left, and each answer
/// the core gives is sent to both renderers unless it is the page the
/// renderer already shows. A row's change goes to the core by the page it
/// is on, with the core's ids.
class CoreSettingsPages extends SettingsPageModule {
  CoreSettingsPages(this._ref);

  final Ref _ref;

  /// The pages the core describes by a fixed id. They read only settings,
  /// the models and the tools, so a page leading to one registers it as
  /// the core has it.
  static const _fixed = {
    core.settingsChatsPageId,
    core.settingsMessageActionsPageId,
    core.settingsQuickPillsPageId,
    core.settingsDefaultModelPageId,
    core.settingsImageGenerationModelPageId,
    core.settingsPromptOverridesPageId,
  };

  /// The fixed pages and every page a row of one of these pages opens.
  final Set<String> _owned = {..._fixed};

  final Map<String, ProviderSubscription<core.SettingsPage?>> _watched = {};

  /// The page each renderer shows, by id: the last one sent, with what the
  /// renderer changed on it itself.
  final Map<String, core.SettingsPage> _drawn = {};

  /// The page each row that acts, or section that is dragged, was last
  /// described on, and the row's kind (null for a section). Kept past the
  /// page's watch: text committed as a page is popped arrives after it.
  final Map<String, ({String pageId, core.SettingsRowKind? kind})> _acts = {};

  ProviderSubscription<bool>? _advanced;
  AppLocalizations? _l10n;

  core.SettingsPageRequest _request(String pageId) => core.SettingsPageRequest(
    pageId: pageId,
    client: settingsClientFor(defaultTargetPlatform),
  );

  @override
  bool ownsPage(String detailId) => _owned.contains(detailId);

  @override
  Future<void> hydrate(String detailId, AppLocalizations l10n) async {
    _l10n = l10n;
    _followAdvanced();
    // A new visit tells the core first, so a page showing a server's record
    // reads it again. Shown again on the same visit (a back swipe let go of,
    // or a page it opened closing), it is not a new visit: a record read
    // again would take the field, and the text typed in it, off the page.
    var watch = _watched[detailId];
    if (watch == null) {
      _ref.read(core.settingsPagesProvider).opened(detailId);
      watch = _watched[detailId] = _ref.container.listen(
        core.settingsPageProvider(_request(detailId)),
        (_, next) {
          if (next != null) unawaited(_send(next));
        },
      );
    }
    final page = watch.read();
    // Sent whole on each appearance, as today's pages are.
    if (page != null) await _send(page, appeared: true);
  }

  Future<void> _send(core.SettingsPage page, {bool appeared = false}) async {
    if (!appeared && _drawn[page.id] == page) return;
    _drawn[page.id] = page;
    for (final section in page.sections) {
      if (section.reorderId case final id?) {
        _acts[id] = (pageId: page.id, kind: null);
      }
      for (final row in section.rows) {
        if (row.opens == null) {
          _acts[row.id] = (pageId: page.id, kind: row.kind);
        }
      }
    }
    final known = _ref.read(settingsPagesProvider);
    final l10n = _l10n!;
    await _ref
        .read(settingsSurfaceProvider)
        .applyDetail(
          nativeSheetDetailOf(page),
          // An appearance starts the pages it leads to over; otherwise only
          // a page the renderer lacks is added, so one open stays as it is.
          detailSheets: [
            for (final section in page.sections)
              for (final row in section.rows)
                if (row.opens case final opens?)
                  if (appeared || !known.contains(opens))
                    _opened(opens, row.title, l10n),
          ],
        );
  }

  /// The page [id] a row titled [title] opens, as it waits to appear.
  NativeSheetDetailConfig _opened(
    String id,
    String title,
    AppLocalizations l10n,
  ) {
    _owned.add(id);
    if (_fixed.contains(id)) {
      final page = _ref.read(core.settingsPageProvider(_request(id)));
      if (page != null) return nativeSheetDetailOf(page);
    }
    // Any other (a model's prompt page) reads the server when described.
    return buildNativeLoadingDetail(l10n: l10n, id: id, title: title);
  }

  /// The Settings root lists what Advanced reveals, so it follows the
  /// switch while these pages are up.
  void _followAdvanced() {
    _advanced ??= _ref.container.listen(
      appSettingsProvider.select(
        (settings) => settings.advancedFeaturesEnabled,
      ),
      (previous, next) {
        if (previous == next) return;
        // Once the change has reached what the root reads from it, not
        // while it is still being announced.
        scheduleMicrotask(
          () => unawaited(
            _ref.read(nativeSheetHydrationServiceProvider).refreshProfileRoot(),
          ),
        );
      },
    );
  }

  @override
  Future<bool> handleChange(
    String id,
    Object? value,
    AppLocalizations l10n,
  ) async {
    final act = _acts[id];
    if (act == null) return false;
    final kind = act.kind;
    final sent = kind == null
        ? settingsOrderFrom(value)
        : settingsValueFrom(kind, value);
    if (_drawn[act.pageId] case final page?) {
      _drawn[act.pageId] = settingsPageAsDrawn(page, id, sent);
    }
    await _ref.read(core.settingsPagesProvider).act(act.pageId, id, sent);
    return true;
  }

  @override
  void pageLeft(String detailId) {
    _watched.remove(detailId)?.close();
    _drawn.remove(detailId);
    if (_watched.isEmpty) {
      _advanced?.close();
      _advanced = null;
    }
  }

  @override
  void settingsClosed() {
    for (final watch in _watched.values) {
      watch.close();
    }
    _watched.clear();
    _drawn.clear();
    _advanced?.close();
    _advanced = null;
  }
}
