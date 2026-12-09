import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit_core/features/native_screens/native_screen_choice.dart';
import 'package:flutter/foundation.dart' show kReleaseMode;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/services/native_sheet_bridge.dart';
import '../settings_page_module.dart';
import '../settings_pages.dart';

/// The switch on the Labs page for the native Archived chats screen.
const labsArchivedChatsRowId = 'labs.archived-chats';

/// The switch on the Labs page for the native chat list.
const labsChatListRowId = 'labs.chat-list';

/// The switch on the Labs page for the native chat page.
const labsChatPageRowId = 'labs.chat-page';

const _labsSwitches = {
  labsArchivedChatsRowId: archivedChatsScreen,
  labsChatListRowId: chatListScreen,
  labsChatPageRowId: chatPageScreen,
};

/// The Labs page: a switch per screen with a native version, Flutter's by
/// default. Settings lists it only where native screens are offered. The
/// chat page's switch shows only where [offerChatPage]: not in a release
/// build until the page has a transcript.
NativeSheetDetailConfig buildLabsPage(
  AppLocalizations l10n, {
  required Set<String> chosen,
  bool offerChatPage = !kReleaseMode,
}) => NativeSheetDetailConfig(
  id: NativeSheetRoutes.labs,
  title: l10n.labsTitle,
  sections: [
    NativeSheetSectionConfig(
      footer: l10n.labsFooter,
      items: [
        NativeSheetItemConfig(
          id: labsArchivedChatsRowId,
          title: l10n.labsArchivedChats,
          sfSymbol: 'archivebox',
          kind: NativeSheetItemKind.toggle,
          value: chosen.contains(archivedChatsScreen.id),
        ),
      ],
    ),
    // The chat list, under its own switch.
    NativeSheetSectionConfig(
      footer: l10n.labsChatListFooter,
      items: [
        NativeSheetItemConfig(
          id: labsChatListRowId,
          title: l10n.labsChatList,
          sfSymbol: 'sidebar.leading',
          kind: NativeSheetItemKind.toggle,
          value: chosen.contains(chatListScreen.id),
        ),
      ],
    ),
    if (offerChatPage)
      NativeSheetSectionConfig(
        footer: l10n.labsChatPageFooter,
        items: [
          NativeSheetItemConfig(
            id: labsChatPageRowId,
            title: l10n.labsChatPage,
            sfSymbol: 'bubble.left.and.text.bubble.right',
            kind: NativeSheetItemKind.toggle,
            value: chosen.contains(chatPageScreen.id),
          ),
        ],
      ),
  ],
);

/// Draws the Labs page and keeps the choice its switches make. The choice
/// takes effect the next time the screen opens.
class LabsSettingsPages extends SettingsPageModule {
  LabsSettingsPages(this._ref);

  final Ref _ref;

  @override
  bool ownsPage(String detailId) => detailId == NativeSheetRoutes.labs;

  @override
  Future<void> hydrate(String detailId, AppLocalizations l10n) => _apply(l10n);

  @override
  Future<bool> handleChange(
    String id,
    Object? value,
    AppLocalizations l10n,
  ) async {
    final screen = _labsSwitches[id];
    if (screen == null) return false;
    await _ref
        .read(nativeScreenChoicesProvider.notifier)
        .choose(screen, native: value == true);
    await _apply(l10n);
    return true;
  }

  Future<void> _apply(AppLocalizations l10n) => _ref
      .read(settingsSurfaceProvider)
      .applyDetail(
        buildLabsPage(l10n, chosen: _ref.read(nativeScreenChoicesProvider)),
      );
}
