import 'package:conduit_core/models/folder.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/services/haptic_service.dart';
import '../../../l10n/app_localizations.dart';
import '../../../shared/utils/conversation_context_menu.dart';
import '../../../shared/utils/ui_utils.dart';
import '../../../shared/widgets/adaptive_toolbar_components.dart';
import '../../../shared/widgets/platform_ui/platform_ui.dart';
import '../../../shared/utils/setting_saved.dart';

/// Use for New Chats in the menu of [folder]'s page, ticked for the folder new
/// chats go to. Null for one that takes none.
AdaptivePopupMenuItem<String>? newChatFolderMenuItem(
  WidgetRef ref,
  Folder folder,
  AppLocalizations l10n,
) => folder.canWrite
    ? AdaptivePopupMenuItem<String>(
        value: newChatFolderAction,
        label: l10n.newChatFolderUse,
        checked: ref.watch(newChatFolderProvider) == folder.id,
        icon: conduitAdaptivePopupMenuIcon(
          iosSymbol: 'square.and.pencil',
          materialIcon: UiUtils.newChatIcon,
        ),
      )
    : null;

const newChatFolderAction = 'new-chat-folder';

/// The same in the menu of [folder]'s row, which marks it with its icon.
ConduitContextMenuAction newChatFolderContextAction(
  WidgetRef ref,
  Folder folder,
  AppLocalizations l10n,
) {
  final on = ref.watch(newChatFolderProvider) == folder.id;
  final icon = on ? UiUtils.checkIcon : UiUtils.newChatIcon;
  return ConduitContextMenuAction(
    cupertinoIcon: icon,
    sfSymbol: on ? 'checkmark' : 'square.and.pencil',
    materialIcon: icon,
    label: l10n.newChatFolderUse,
    checked: on,
    onBeforeClose: ConduitHaptics.selectionClick,
    onSelected: () => switchNewChatFolder(ref, folder.id),
  );
}

/// Has new chats go to [folderId], or to none when they do already.
Future<void> switchNewChatFolder(WidgetRef ref, String folderId) => settingSaved(
  ref.context,
  ref
      .read(newChatFolderChoiceProvider.notifier)
      .choose(ref.read(newChatFolderProvider) == folderId ? null : folderId),
  name: (l10n) => l10n.newChatFolderUse,
);
