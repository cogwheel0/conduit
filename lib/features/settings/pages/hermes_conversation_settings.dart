import '../../../l10n/app_localizations.dart';
import '../../../core/services/native_sheet_bridge.dart';
import 'hermes_settings_pages.dart';

/// Which of Hermes's conversations are listed, and how.
List<NativeSheetSectionConfig> hermesConversationSections(
  AppLocalizations l10n, {
  required bool showScheduledRuns,

  /// Null where the connection has no projects.
  required bool? groupByProject,
}) => [
  NativeSheetSectionConfig(
    title: l10n.hermesConversationsTitle,
    footer: l10n.hermesShowScheduledRunsDescription,
    items: [
      NativeSheetItemConfig(
        id: hermesHiddenChatsPageId,
        title: l10n.hermesHiddenChatsTitle,
        sfSymbol: 'eye.slash',
      ),
      // The chats scheduled agents start, one per run, in the Hermes
      // chat list.
      NativeSheetItemConfig(
        id: hermesSettingsRowId('show-scheduled-runs'),
        title: l10n.hermesShowScheduledRuns,
        sfSymbol: 'clock',
        kind: NativeSheetItemKind.toggle,
        value: showScheduledRuns,
      ),
    ],
  ),
  NativeSheetSectionConfig(
    footer: groupByProject == null
        ? null
        : l10n.hermesGroupByProjectDescription,
    items: [
      if (groupByProject case final on?)
        NativeSheetItemConfig(
          id: hermesSettingsRowId('group-by-project'),
          title: l10n.hermesGroupByProject,
          sfSymbol: 'folder',
          kind: NativeSheetItemKind.toggle,
          value: on,
        )
      else
        NativeSheetItemConfig(
          id: hermesSettingsRowId('group-by-project'),
          title: l10n.hermesGroupByProject,
          subtitle: l10n.hermesGroupByProjectNeedsGateway,
          sfSymbol: 'folder',
          kind: NativeSheetItemKind.info,
        ),
    ],
  ),
];
