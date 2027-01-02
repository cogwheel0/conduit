import 'dart:async';

import 'package:clock/clock.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit_core/features/settings_pages/settings_pages.dart'
    as core;
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart'
    show currentUserProvider2;
import 'package:conduit_core/providers/app_providers.dart'
    show apiServiceProvider;
import 'package:conduit_core/services/settings_service.dart'
    show appSettingsProvider;
import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/services/native_sheet_bridge.dart';
import '../../../core/services/native_sheet_hydration_service.dart';
import '../../../core/utils/native_sheet_utils.dart'
    show buildNativeLoadingDetail;
import '../settings_controller.dart';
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
  sfSymbol: row.symbol.sfName,
  kind: _kind(row.kind),
  value: nativeSheetValueOf(row.value),
  placeholder: row.placeholder,
  options: [
    for (final option in row.options)
      NativeSheetOptionConfig(
        id: option.id,
        label: option.label,
        subtitle: option.subtitle,
        sfSymbol: option.symbol?.sfName,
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
  pending: row.pending,
  symbolColor: switch (row.symbolTint) {
    null => null,
    // The green both renderers have drawn an online device in.
    core.SettingsSymbolTint.positive => 0xFF34C759,
  },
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
    core.settingsToolSignInsPageId,
    core.settingsDefaultModelPageId,
    core.settingsImageGenerationModelPageId,
    core.settingsPromptOverridesPageId,
    core.settingsTailscalePageId,
  };

  /// The fixed pages and every page a row of one of these pages opens.
  final Set<String> _owned = {..._fixed};

  /// The kinds whose value is text the renderer holds while it is typed.
  static const _textKinds = {
    core.SettingsRowKind.textField,
    core.SettingsRowKind.multilineTextField,
    core.SettingsRowKind.secureTextField,
    core.SettingsRowKind.code,
  };

  final Map<String, ProviderSubscription<core.SettingsPage?>> _watched = {};

  /// The page each renderer shows, by id: the last one sent, with what the
  /// renderer changed on it itself.
  final Map<String, core.SettingsPage> _drawn = {};

  /// The page each row that acts, or section that is dragged, was last
  /// described on, and the row's kind (null for a section). Kept past the
  /// page's watch: text committed as a page is popped arrives after it.
  final Map<String, ({String pageId, core.SettingsRowKind? kind})> _acts = {};

  /// Where each page's visit started in the Settings controller's queue,
  /// and the core's number for it: a change that joined the queue before
  /// then was made on an earlier visit.
  final Map<String, ({int queuedBefore, int visit})> _visits = {};

  /// When the refusal came that a page on screen says.
  final Map<String, DateTime> _refusedAt = {};

  /// A page is still watched while it slides away: a refusal it said for no longer
  /// than this can have gone unseen.
  static const _seenAfter = Duration(seconds: 1);

  ProviderSubscription<bool>? _advanced;
  ProviderSubscription<String?>? _user;
  ProviderSubscription<String?>? _server;
  AppLocalizations? _l10n;

  core.SettingsPageRequest _request(String pageId) => core.SettingsPageRequest(
    pageId: pageId,
    client: settingsClientFor(defaultTargetPlatform),
  );

  @override
  bool ownsPage(String detailId) =>
      _owned.contains(detailId) || core.isSettingsModelPromptPageId(detailId);

  @override
  Future<void> hydrate(String detailId, AppLocalizations l10n) async {
    _l10n = l10n;
    _followAdvanced();
    _followAccount();
    // A new visit tells the core first, so a page showing a server's record
    // reads it again. Shown again on the same visit (a back swipe let go of,
    // or a page it opened closing), it is not a new visit: a record read
    // again would take the field, and the text typed in it, off the page.
    var watch = _watched[detailId];
    if (watch == null) {
      _visits[detailId] = (
        queuedBefore: _ref.read(settingsControllerProvider).controlsQueued,
        visit: _ref.read(core.settingsPagesProvider).opened(detailId),
      );
      watch = _watched[detailId] = _ref.container.listen(
        core.settingsPageProvider(_request(detailId)),
        (_, next) {
          if (next != null) unawaited(_send(next.copyWith(id: detailId)));
        },
      );
    }
    // Under the id it was opened by: the core may name the same page
    // another way (a model's id escaped), and the renderer waits under this.
    final page = watch.read()?.copyWith(id: detailId);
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

  /// Another account taking over while a page holding a text field is up
  /// must not leave text typed for the last one in it: a renderer keeps
  /// that text whenever the field's value is the same in the page it is
  /// sent next, and Done would then save it for the new account. Such a
  /// page goes to Loading first, which has no field, then comes back.
  void _followAccount() {
    void changed(String? previous, String? next) {
      if (previous != next) scheduleMicrotask(() => unawaited(_restart()));
    }

    _user ??= _ref.container.listen(
      currentUserProvider2.select((user) => user?.id),
      changed,
    );
    _server ??= _ref.container.listen(
      apiServiceProvider.select((api) => api?.serverConfig.id),
      changed,
    );
  }

  Future<void> _restart() async {
    final l10n = _l10n;
    if (l10n == null) return;
    for (final MapEntry(key: id, value: page) in _drawn.entries.toList()) {
      final typed = page.sections.any(
        (section) => section.rows.any((row) => _textKinds.contains(row.kind)),
      );
      if (!typed) continue;
      _drawn.remove(id);
      await _ref
          .read(settingsSurfaceProvider)
          .applyDetail(
            buildNativeLoadingDetail(l10n: l10n, id: id, title: page.title),
          );
      if (_watched[id]?.read() case final now?) {
        await _send(now.copyWith(id: id));
      }
    }
  }

  void _unfollow() {
    _advanced?.close();
    _advanced = null;
    _user?.close();
    _user = null;
    _server?.close();
    _server = null;
  }

  /// The models' prompts sent by the changes that are not over, by the change's number.
  final Map<int, core.AskedModelPrompt> _taken = {};

  /// Change [number] of the row [id] joined the Settings controller's queue.
  void changeQueued(int number, String id, Object? value) {
    final act = _acts[id];
    if (act == null || act.kind == null) return;
    final sent = settingsValueFrom(act.kind!, value);
    final pages = _ref.read(core.settingsPagesProvider);
    if (pages.takes(act.pageId, id, sent) case final taken?) {
      _taken[number] = taken;
    }
  }

  /// Change [number] is over, or was dropped.
  void changeOver(int number) {
    if (_taken.remove(number) case final taken?) {
      _ref.read(core.settingsPagesProvider).dropped(taken);
    }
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
    // A change waits in the Settings controller's queue before it reaches
    // here: one that joined it before this visit began was made on an
    // earlier one, and the core is told so.
    final handled = _ref.read(settingsControllerProvider).controlHandled;
    final visit = _visits[act.pageId];
    final sentOn =
        visit != null && handled != null && handled <= visit.queuedBefore
        ? visit.visit - 1
        : null;
    // Asked of the core first, which takes the account signed in now: one
    // taking over while the page is sent back gets nothing of this.
    final acting = _ref
        .read(core.settingsPagesProvider)
        .act(act.pageId, id, sent, sentOn, null, null, _taken[handled])
        .then((_) => _sayRefused(act.pageId, l10n));
    // Made on an earlier visit: not drawn on this one. Where the core does
    // not keep it either, nothing would take it off the page again.
    if (sentOn != null) {
      await acting;
      return true;
    }
    if (_drawn[act.pageId] case final page?) {
      final drawn = settingsPageAsDrawn(page, id, sent);
      if (kind == core.SettingsRowKind.secureTextField) {
        // A secret is never held here nor sent back: the core's next page
        // says one is held, and the renderer draws that.
      } else if (_textKinds.contains(kind)) {
        // Committed text is sent back at once: a renderer keeps text typed
        // after it only while the page it is sent next holds the same value
        // as the one it holds, so its page must hold what was committed.
        await _send(drawn);
      } else {
        // A switch, a choice or a drag the renderer has already drawn: the
        // core's same answer is not sent, which would redraw it mid-move.
        _drawn[act.pageId] = drawn;
      }
    }
    await acting;
    return true;
  }

  /// Whether the page [pageId] is there and says itself that its prompt was refused.
  /// One that is loading, failed or can only be read has no place for that.
  bool _saysRefused(String pageId) => _watched[pageId]?.read()?.edited ?? false;

  /// Says that the prompt of model page [pageId] was refused, where that page doesn't.
  Future<void> _sayRefused(String pageId, AppLocalizations l10n) async {
    final model = core.refusedModelPrompt(_ref, pageId);
    if (model == null) return;
    if (_saysRefused(pageId)) {
      _refusedAt[pageId] = clock.now();
      return;
    }
    final prompt = l10n.modelSystemPromptTitle(model);
    await _ref
        .read(settingsSurfaceProvider)
        .say(l10n, l10n.wordsNotSaved(prompt), isError: true);
  }

  /// The words of a refusal that the page [pageId] said go with it, as it asked
  /// first. Those nobody saw refused stay.
  void _leavePrompt(String pageId) {
    if (!_saysRefused(pageId)) return;
    final since = _refusedAt.remove(pageId);
    if (since == null || clock.now().difference(since) >= _seenAfter) {
      core.leftModelPromptPage(_ref, pageId);
      return;
    }
    final l10n = _l10n!;
    scheduleMicrotask(() => unawaited(_sayRefused(pageId, l10n)));
  }

  @override
  void pageLeft(String detailId) {
    _leavePrompt(detailId);
    _watched.remove(detailId)?.close();
    _drawn.remove(detailId);
    if (_watched.isEmpty) _unfollow();
  }

  @override
  void settingsClosed() {
    for (final MapEntry(key: id, value: watch) in _watched.entries) {
      _leavePrompt(id);
      watch.close();
    }
    _watched.clear();
    _drawn.clear();
    _unfollow();
  }
}
