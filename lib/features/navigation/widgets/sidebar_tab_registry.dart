import 'package:flutter_riverpod/misc.dart' show ProviderListenable;
import 'package:material_ui/material_ui.dart';

import '../../../l10n/app_localizations.dart';
import '../../../shared/services/navigation_service.dart';
import '../../channels/widgets/channel_list_tab.dart';
import '../../hermes/widgets/hermes_sessions_tab.dart';
import '../../artifacts/providers/library_providers.dart';
import '../../artifacts/widgets/library_tab.dart';
import '../../notes/widgets/notes_list_tab.dart';
import '../../terminal/widgets/terminal_tab.dart';
import '../../terminal/controllers/terminal_sidebar_tab_behavior.dart';
import '../controllers/sidebar_tab_behavior.dart';

import 'package:conduit_core/features/navigation/models/sidebar_navigation_model.dart';

import '../utils/sidebar_create_action.dart';
import 'chats_drawer.dart';

const AssetImage kHermesTabIcon = AssetImage('assets/icons/hermes_agent.png');

/// Optical size for the full-bleed Hermes artwork in compact navigation.
///
/// System tab glyphs include padding inside their nominal 20-point canvas;
/// the Hermes asset does not, so it needs a smaller painted extent to match.
const double kHermesTabIconSize = 17.0;

/// Optical size for Hermes in UIKit's native bottom tab bar.
const double kHermesNativeTabIconSize = 26.0;

typedef SidebarTabLabelBuilder = String Function(AppLocalizations l10n);
typedef SidebarTabBodyBuilder = Widget Function({
  required bool showBottomNavigation,
  required bool active,
  TextEditingController? searchController,
});
typedef SidebarTabVisibilityPredicate = bool Function(
  SidebarTabAvailability availability,
);

/// Canonical visibility, presentation, and behavior for a sidebar destination.
@immutable
final class SidebarTabDescriptor {
  const SidebarTabDescriptor({
    required this.id,
    required this.labelBuilder,
    required this.searchHintBuilder,
    required this.bodyBuilder,
    required this.materialIcon,
    required this.selectedMaterialIcon,
    required this.sfSymbol,
    required this.selectedSfSymbol,
    required this.isVisible,
    this.assetName,
    this.nativeAssetName,
    this.assetIconSize,
    this.nativeAssetIconSize,
    this.createAction,
    this.behavior = standardSidebarTabBehavior,
  });

  final SidebarTabId id;
  final SidebarTabLabelBuilder labelBuilder;
  final SidebarTabLabelBuilder searchHintBuilder;
  final SidebarTabBodyBuilder bodyBuilder;
  final IconData materialIcon;
  final IconData selectedMaterialIcon;

  /// SF Symbols for the iOS tab bar: the outline glyph, and its filled form
  /// for the current tab. Conduit's palette is monochrome, so the bar's tint
  /// is the same colour as the other tabs; the fill, with the selection pill,
  /// is what marks the current tab.
  final String sfSymbol;
  final String selectedSfSymbol;
  final SidebarTabVisibilityPredicate isVisible;
  final String? assetName;
  final String? nativeAssetName;
  final double? assetIconSize;
  final double? nativeAssetIconSize;
  final SidebarCreateAction? createAction;
  final SidebarTabBehavior behavior;

  String get location => switch (id) {
    SidebarTabId.chats => Routes.chat,
    SidebarTabId.hermes => Routes.hermesSessions,
    SidebarTabId.notes => Routes.notes,
    SidebarTabId.terminal => Routes.terminal,
    SidebarTabId.channels => Routes.channels,
  };

  String label(AppLocalizations l10n) => labelBuilder(l10n);
  String searchHint(AppLocalizations l10n) => searchHintBuilder(l10n);

  ValueKey<String> get layerKey =>
      ValueKey<String>('sidebar-tab-layer-${id.name}');
}

String _chatsLabel(AppLocalizations l10n) => l10n.sidebarChatsTab;
String _hermesLabel(AppLocalizations l10n) => l10n.sidebarHermesTab;
String _notesLabel(AppLocalizations l10n) => l10n.sidebarNotesTab;
String _libraryLabel(AppLocalizations l10n) => l10n.sidebarLibraryTab;
String _artifactsLabel(AppLocalizations l10n) => l10n.artifacts;
String _terminalLabel(AppLocalizations l10n) => l10n.sidebarTerminalTab;
String _channelsLabel(AppLocalizations l10n) => l10n.sidebarChannelsTab;
String _conversationSearchHint(AppLocalizations l10n) =>
    l10n.searchConversations;
String _notesSearchHint(AppLocalizations l10n) => l10n.searchNotes;
String _artifactsSearchHint(AppLocalizations l10n) => l10n.artifactsSearch;
String _terminalSearchHint(AppLocalizations l10n) => l10n.searchFiles;
String _channelsSearchHint(AppLocalizations l10n) => l10n.searchChannels;

Widget _chatsBody({
  required bool showBottomNavigation,
  required bool active,
  TextEditingController? searchController,
}) => const ChatsDrawer();

Widget _hermesBody({
  required bool showBottomNavigation,
  required bool active,
  TextEditingController? searchController,
}) => HermesSessionsTab(
  showBottomNavigationBar: showBottomNavigation,
  searchController: searchController,
);

Widget _notesBody({
  required bool showBottomNavigation,
  required bool active,
  TextEditingController? searchController,
}) => NotesListTab(searchController: searchController);

Widget _libraryBody({
  required bool showBottomNavigation,
  required bool active,
  TextEditingController? searchController,
}) => LibraryTab(searchController: searchController);

Widget _terminalBody({
  required bool showBottomNavigation,
  required bool active,
  TextEditingController? searchController,
}) => TerminalTab(isActive: active, searchController: searchController);

Widget _channelsBody({
  required bool showBottomNavigation,
  required bool active,
  TextEditingController? searchController,
}) => ChannelListTab(searchController: searchController);

// The rule lives in the core, where the Mac's source list reads it too.
bool _chatsVisible(SidebarTabAvailability availability) =>
    isSidebarTabVisible(SidebarTabId.chats, availability);

bool _hermesVisible(SidebarTabAvailability availability) =>
    isSidebarTabVisible(SidebarTabId.hermes, availability);

bool _notesVisible(SidebarTabAvailability availability) =>
    isSidebarTabVisible(SidebarTabId.notes, availability);

bool _terminalVisible(SidebarTabAvailability availability) =>
    isSidebarTabVisible(SidebarTabId.terminal, availability);

bool _channelsVisible(SidebarTabAvailability availability) =>
    isSidebarTabVisible(SidebarTabId.channels, availability);

const sidebarTabRegistry = <SidebarTabDescriptor>[
  SidebarTabDescriptor(
    id: SidebarTabId.chats,
    labelBuilder: _chatsLabel,
    searchHintBuilder: _conversationSearchHint,
    bodyBuilder: _chatsBody,
    materialIcon: Icons.chat_bubble_outline,
    selectedMaterialIcon: Icons.chat_bubble,
    sfSymbol: 'bubble.left',
    selectedSfSymbol: 'bubble.left.fill',
    isVisible: _chatsVisible,
    createAction: chatSidebarCreateAction,
  ),
  SidebarTabDescriptor(
    id: SidebarTabId.hermes,
    labelBuilder: _hermesLabel,
    searchHintBuilder: _conversationSearchHint,
    bodyBuilder: _hermesBody,
    materialIcon: Icons.smart_toy_outlined,
    selectedMaterialIcon: Icons.smart_toy,
    sfSymbol: 'sparkles',
    selectedSfSymbol: 'sparkles',
    isVisible: _hermesVisible,
    assetName: 'assets/icons/hermes_agent.png',
    nativeAssetName: 'assets/icons/hermes_agent_tab.svg',
    assetIconSize: kHermesTabIconSize,
    nativeAssetIconSize: kHermesNativeTabIconSize,
    createAction: hermesChatSidebarCreateAction,
  ),
  SidebarTabDescriptor(
    id: SidebarTabId.notes,
    labelBuilder: _notesLabel,
    searchHintBuilder: _notesSearchHint,
    bodyBuilder: _notesBody,
    materialIcon: Icons.note_outlined,
    selectedMaterialIcon: Icons.note,
    sfSymbol: 'doc.text',
    selectedSfSymbol: 'doc.text.fill',
    isVisible: _notesVisible,
    createAction: noteSidebarCreateAction,
  ),
  SidebarTabDescriptor(
    id: SidebarTabId.terminal,
    labelBuilder: _terminalLabel,
    searchHintBuilder: _terminalSearchHint,
    bodyBuilder: _terminalBody,
    materialIcon: Icons.terminal_rounded,
    selectedMaterialIcon: Icons.terminal,
    sfSymbol: 'terminal',
    selectedSfSymbol: 'terminal.fill',
    isVisible: _terminalVisible,
    behavior: terminalSidebarTabBehavior,
  ),
  SidebarTabDescriptor(
    id: SidebarTabId.channels,
    labelBuilder: _channelsLabel,
    searchHintBuilder: _channelsSearchHint,
    bodyBuilder: _channelsBody,
    materialIcon: Icons.tag,
    selectedMaterialIcon: Icons.tag,
    sfSymbol: 'number',
    selectedSfSymbol: 'number',
    isVisible: _channelsVisible,
    createAction: channelSidebarCreateAction,
  ),
];

SidebarTabDescriptor sidebarTabDescriptor(SidebarTabId id) =>
    sidebarTabRegistry.firstWhere((descriptor) => descriptor.id == id);

/// The Library with its notes on screen.
const _libraryNotes = SidebarTabDescriptor(
  id: SidebarTabId.notes,
  labelBuilder: _libraryLabel,
  searchHintBuilder: _notesSearchHint,
  bodyBuilder: _libraryBody,
  materialIcon: Icons.collections_bookmark_outlined,
  selectedMaterialIcon: Icons.collections_bookmark,
  sfSymbol: 'books.vertical',
  selectedSfSymbol: 'books.vertical.fill',
  isVisible: _notesVisible,
  createAction: noteSidebarCreateAction,
);

/// The Library with its artifacts on screen. Only a model makes one, in a chat.
const _libraryArtifacts = SidebarTabDescriptor(
  id: SidebarTabId.notes,
  labelBuilder: _libraryLabel,
  searchHintBuilder: _artifactsSearchHint,
  bodyBuilder: _libraryBody,
  materialIcon: Icons.collections_bookmark_outlined,
  selectedMaterialIcon: Icons.collections_bookmark,
  sfSymbol: 'books.vertical',
  selectedSfSymbol: 'books.vertical.fill',
  isVisible: _notesVisible,
);

/// The tab of an account that may use artifacts and no notes.
const _artifactsOnly = SidebarTabDescriptor(
  id: SidebarTabId.notes,
  labelBuilder: _artifactsLabel,
  searchHintBuilder: _artifactsSearchHint,
  bodyBuilder: _libraryBody,
  materialIcon: Icons.web_asset_outlined,
  selectedMaterialIcon: Icons.web_asset,
  sfSymbol: 'macwindow',
  selectedSfSymbol: 'macwindow',
  isVisible: _notesVisible,
);

/// [sidebarTabDescriptor] as the account has it now: its Notes tab can hold
/// artifacts, too.
SidebarTabDescriptor shownSidebarTab(
  T Function<T>(ProviderListenable<T> provider) read,
  SidebarTabId id,
) {
  if (id != SidebarTabId.notes) return sidebarTabDescriptor(id);
  return switch (read(libraryContentProvider)) {
    LibraryContent.notes => sidebarTabDescriptor(id),
    LibraryContent.artifacts => _artifactsOnly,
    LibraryContent.notesAndArtifacts =>
      read(libraryShowsArtifactsProvider) ? _libraryArtifacts : _libraryNotes,
  };
}

/// The tabs there are for [availability]. Artifacts need no notes: with
/// [artifacts] alone, the Notes tab is theirs.
List<SidebarTabId> visibleSidebarTabIds(
  SidebarTabAvailability availability, {
  bool artifacts = false,
}) => [
  for (final descriptor in sidebarTabRegistry)
    if (descriptor.isVisible(availability) ||
        artifacts && descriptor.id == SidebarTabId.notes)
      descriptor.id,
];

/// Maps collection and detail routes to their navigation destination.
SidebarTabId sidebarTabForLocation(String location) {
  final path = Uri.tryParse(location)?.path ?? location;
  if (path == Routes.notes || path.startsWith('${Routes.notes}/')) {
    return SidebarTabId.notes;
  }
  if (path == Routes.terminal) {
    return SidebarTabId.terminal;
  }
  if (path == Routes.channels || path.startsWith('/channel/')) {
    return SidebarTabId.channels;
  }
  if (path == Routes.hermesSessions) {
    return SidebarTabId.hermes;
  }
  return SidebarTabId.chats;
}
