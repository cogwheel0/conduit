import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/services/native_sheet_bridge.dart';
import '../../core/services/native_sheet_page.dart';
import '../../core/utils/native_sheet_utils.dart';
import '../../l10n/app_localizations.dart';
import '../../shared/services/navigation_service.dart';
import '../../shared/utils/headers_not_sent.dart';
import '../../shared/utils/ui_utils.dart';
import '../../shared/widgets/platform_ui/platform_ui.dart'
    show AdaptiveAlertDialog, AlertAction, AlertActionStyle;

/// Settings pages as they were last described, by id.
///
/// Settings is one set of page definitions. iOS draws them in the native
/// sheet; the Flutter Settings pages (Android, and iOS when the sheet cannot
/// open) draw the same definitions from here. A page is known once something
/// registers it -- the root, or a page that leads to it -- exactly as the
/// native sheet only pushes a page it was given.
@immutable
class SettingsPagesState {
  const SettingsPagesState({
    this.pages = const {},
    this.closeRequests = const {},
    this.generation = 0,
  });

  final Map<String, NativeSheetDetailConfig> pages;

  /// How many times every page was forgotten. A page drawn since is drawn
  /// afresh, without what was typed into the one before.
  final int generation;

  /// How many times each page was asked to close; a page that sees its
  /// count go up goes back to the page that opened it.
  final Map<String, int> closeRequests;

  NativeSheetDetailConfig? operator [](String id) => pages[id];

  bool contains(String id) => pages.containsKey(id);
}

final settingsPagesProvider =
    NotifierProvider<SettingsPages, SettingsPagesState>(SettingsPages.new);

class SettingsPages extends Notifier<SettingsPagesState> {
  @override
  SettingsPagesState build() => const SettingsPagesState();

  /// Makes [details] known, replacing any earlier copy of each. Close
  /// requests carry on, so a page open now does not take a reset count for
  /// a new one.
  void register(Iterable<NativeSheetDetailConfig> details) {
    if (details.isEmpty) return;
    state = SettingsPagesState(
      pages: {...state.pages, for (final detail in details) detail.id: detail},
      closeRequests: state.closeRequests,
      generation: state.generation,
    );
  }

  /// Applies a patch the way the native sheet does: only to a page that is
  /// already known, keeping what the patch does not name. Pages in
  /// [detailSheets] become known first, so a page can register the pages
  /// it leads to with its own rows. Returns whether [detailId] was known.
  bool patch({
    required String detailId,
    required List<NativeSheetItemConfig> items,
    List<NativeSheetSectionConfig> sections = const [],
    String? title,
    String? subtitle,
    bool clearSubtitle = false,
    List<NativeSheetDetailConfig> detailSheets = const [],
    NativeSheetDetailConfig? whole,
  }) {
    final existing = state.pages[detailId];
    final pages = {
      ...state.pages,
      for (final detail in detailSheets) detail.id: detail,
    };
    if (existing != null && whole != null) {
      pages[detailId] = whole;
    } else if (existing != null) {
      pages[detailId] = NativeSheetDetailConfig(
        id: existing.id,
        title: title ?? existing.title,
        subtitle: clearSubtitle ? null : subtitle ?? existing.subtitle,
        items: items,
        sections: sections,
        confirmActionId: existing.confirmActionId,
        confirmActionLabel: existing.confirmActionLabel,
        maxHeightFraction: existing.maxHeightFraction,
        trailingActionId: existing.trailingActionId,
        trailingActionSfSymbol: existing.trailingActionSfSymbol,
        trailingActionDetailId: existing.trailingActionDetailId,
        discardPrompt: existing.discardPrompt,
        busy: existing.busy,
        edited: existing.edited,
        // Kept, so the same announcement sent again is not read out twice.
        announcement: existing.announcement,
        search: existing.search,
        calendar: existing.calendar,
      );
    }
    if (existing != null || detailSheets.isNotEmpty) {
      state = SettingsPagesState(
        pages: pages,
        closeRequests: state.closeRequests,
        generation: state.generation,
      );
    }
    return existing != null;
  }

  /// Puts a Change Password form drawn in another language into [l10n]'s, as
  /// its visit begins: nothing else describes a form that is there already.
  /// So is the note that the password was changed, which shows until the
  /// server is asked again.
  void wordPasswordForm(AppLocalizations l10n) {
    final drawn = state['password'];
    if (drawn == null) return;
    final changed = drawn.items.any((item) => item.id == 'password-changed');
    if (!changed && drawn.confirmActionId == null) return;
    final page = changed
        ? buildNativePasswordDetail(
            l10n,
            passwordChangeEnabled: true,
            changed: true,
          )
        : buildNativePasswordForm(l10n);
    if (page.title != drawn.title) register([page]);
  }

  /// Asks page [detailId], when it is open, to go back to the page that
  /// opened it.
  void requestClose(String detailId) {
    state = SettingsPagesState(
      pages: state.pages,
      closeRequests: {
        ...state.closeRequests,
        detailId: (state.closeRequests[detailId] ?? 0) + 1,
      },
      generation: state.generation,
    );
  }

  /// Forgets every page, as the native sheet does when it closes.
  void clear() =>
      state = SettingsPagesState(generation: state.generation + 1);
}

final settingsSurfaceProvider = Provider<SettingsSurface>(SettingsSurface.new);

/// Where a Settings page update goes: the Flutter pages, and the native
/// sheet, which takes it on iOS while it is open.
class SettingsSurface {
  SettingsSurface(this._ref);

  final Ref _ref;

  /// Patches page [detailId] wherever it is shown. Returns whether a page
  /// with that id was showing to take it.
  Future<bool> applyDetailPatch({
    required String detailId,
    required List<NativeSheetItemConfig> items,
    List<NativeSheetSectionConfig> sections = const [],
    String? title,
    String? subtitle,
    bool clearSubtitle = false,
    List<NativeSheetDetailConfig> detailSheets = const [],
    NativeSheetDetailConfig? whole,
  }) async {
    if (items.isNotEmpty && sections.isNotEmpty) {
      throw ArgumentError(
        'A Settings page patch must use either items or sections, not both.',
      );
    }
    final flutter = _ref
        .read(settingsPagesProvider.notifier)
        .patch(
          detailId: detailId,
          items: items,
          sections: sections,
          title: title,
          subtitle: subtitle,
          clearSubtitle: clearSubtitle,
          detailSheets: detailSheets,
          whole: whole,
        );
    final sheet = NativeSheetBridge.instance.settingsSheet;
    final handed = [
      ...detailSheets,
      ..._notHanded(sheet, [
        for (final item in [
          ...items,
          for (final section in sections) ...section.items,
        ]) ...[item.id, for (final action in item.rowActions) ?action.detailId],
        ?whole?.trailingActionDetailId,
      ], besides: detailSheets),
    ];
    final native = await NativeSheetBridge.instance.applyDetailPatch(
      detailId: detailId,
      items: items,
      sections: sections,
      title: title,
      subtitle: subtitle,
      clearSubtitle: clearSubtitle,
      detailSheets: handed,
      whole: whole,
    );
    if (native && identical(sheet, _sheet)) {
      _handed.addAll(handed.map((page) => page.id));
    }
    return native || flutter;
  }

  /// The sheet that is up, and the pages it has taken from here.
  Object? _sheet;
  final _handed = <String>{};

  /// The pages among [leadsTo] that [sheet] has to be handed [besides] others: those
  /// known from before it opened, as the app's own Settings drew them. A module takes
  /// a known page as drawn and hands no stand-in for it, and a row that leads to a
  /// page the sheet was never handed does nothing.
  List<NativeSheetDetailConfig> _notHanded(
    Object? sheet,
    List<String> leadsTo, {
    required List<NativeSheetDetailConfig> besides,
  }) {
    if (sheet == null) return const [];
    if (!identical(sheet, _sheet)) {
      _sheet = sheet;
      _handed.clear();
    }
    final known = _ref.read(settingsPagesProvider);
    final given = {..._handed, for (final page in besides) page.id};
    return [
      for (final id in leadsTo)
        if (given.add(id)) ?known[id],
    ];
  }

  /// Closes page [detailId] wherever it is open, back to the page that
  /// opened it: after a save, or once what it showed is gone.
  Future<void> closeDetail(String detailId) async {
    _ref.read(settingsPagesProvider.notifier).requestClose(detailId);
    await NativeSheetBridge.instance.closeDetail(detailId);
  }

  /// Opens page [detailId], drawn before, over the page the sheet shows, as a row
  /// that leads there would. Returns whether the sheet was open to do it.
  Future<bool> openDetail(String detailId) => openNativeSheetPage(detailId);

  /// Asks before a connection's credentials go unencrypted to its server.
  Future<bool> confirmPlainHttp(AppLocalizations l10n) async =>
      await ask(
        title: l10n.directMcpInsecureCredentialsTitle,
        message: l10n.hermesInsecureCredentialsMessage,
        actions: [
          NativeSheetAlertAction(
            'cancel',
            l10n.cancel,
            style: NativeSheetAlertStyle.cancel,
          ),
          NativeSheetAlertAction(
            'send',
            l10n.directMcpInsecureCredentialsConfirm,
            style: NativeSheetAlertStyle.destructive,
          ),
        ],
      ) ==
      'send';

  /// Asks before a connection is saved for another server without its saved
  /// headers and token [names]: Done hands over the address and saves at once,
  /// so the page had no time to say it.
  Future<bool> confirmHeadersNotSent(
    AppLocalizations l10n,
    List<String> names,
  ) async =>
      names.isEmpty ||
      await ask(
            title: l10n.editDirectConnection,
            message: headersNotSent(l10n, names),
            actions: [
              NativeSheetAlertAction(
                'cancel',
                l10n.cancel,
                style: NativeSheetAlertStyle.cancel,
              ),
              NativeSheetAlertAction('save', l10n.save),
            ],
          ) ==
          'save';

  /// Asks [title] where Settings is: over the native sheet while it is up,
  /// as an alert from one of its own rows would be, else as a dialog over
  /// the Flutter pages. Returns the id of the answer chosen, or null when
  /// there was none.
  Future<String?> ask({
    required String title,
    String? message,
    required List<NativeSheetAlertAction> actions,
  }) async {
    final bridge = NativeSheetBridge.instance;
    if (bridge.settingsSheetOpen) {
      return bridge.presentAlert(
        title: title,
        message: message,
        actions: actions,
      );
    }
    final context = NavigationService.context;
    if (context == null || !context.mounted) return null;
    String? chosen;
    await AdaptiveAlertDialog.show(
      context: context,
      title: title,
      message: message,
      actions: [
        for (final action in actions)
          AlertAction(
            title: action.label,
            style: switch (action.style) {
              NativeSheetAlertStyle.normal => AlertActionStyle.defaultAction,
              NativeSheetAlertStyle.cancel => AlertActionStyle.cancel,
              NativeSheetAlertStyle.destructive =>
                AlertActionStyle.destructive,
            },
            onPressed: () => chosen = action.id,
          ),
      ],
    );
    return chosen;
  }

  /// Says [message] where Settings is: over the native sheet while it is up,
  /// where a notice of the app's own would lie behind it, else as that notice.
  /// With [foreignWords], a server's, which can be any length, follow its first
  /// line.
  /// [whileMeant] marks one not to be missed, as with [AdaptiveSnackBar.show]; where it
  /// says no by now, nothing is said.
  Future<void> say(
    AppLocalizations l10n,
    String message, {
    bool isError = false,
    bool foreignWords = false,
    bool Function()? whileMeant,
  }) async {
    // Whoever says it may have waited since it asked.
    if (!(whileMeant?.call() ?? true)) return;
    if (NativeSheetBridge.instance.settingsSheetOpen) {
      await ask(
        title: message,
        actions: [NativeSheetAlertAction('ok', l10n.ok)],
      );
      return;
    }
    final context = NavigationService.context;
    if (context == null || !context.mounted) return;
    UiUtils.showMessage(
      context,
      message,
      isError: isError,
      foreignWords: foreignWords,
      whileMeant: whileMeant,
    );
  }

  /// Sends page [detail] as a whole -- its bar actions and discard question
  /// too -- and the pages it leads to.
  Future<bool> applyDetail(
    NativeSheetDetailConfig detail, {
    List<NativeSheetDetailConfig> detailSheets = const [],
  }) => applyDetailPatch(
    detailId: detail.id,
    title: detail.title,
    subtitle: detail.subtitle,
    clearSubtitle: detail.subtitle == null,
    items: detail.items,
    sections: detail.sections,
    detailSheets: detailSheets,
    whole: detail,
  );
}
