import 'dart:io' show Platform;

import 'package:conduit_core/features/chat/providers/new_chat_folder_shown.dart';
import 'package:conduit_core/models/folder.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:cupertino_ui/cupertino_ui.dart' show CupertinoIcons;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../../l10n/app_localizations.dart';
import '../../../core/services/haptic_service.dart';
import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/widgets/platform_ui/platform_ui.dart';
import '../../navigation/widgets/folder_icon.dart';

/// Above the message box of a new chat, the folder it goes in, with a menu to
/// take this one chat out of it or put it back.
class NewChatFolderMenu extends ConsumerWidget {
  const NewChatFolderMenu({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final shown = ref.watch(newChatFolderShownProvider);
    if (shown == null) return const SizedBox.shrink();
    final l10n = AppLocalizations.of(context)!;
    final folders = {
      for (final folder in <Folder?>[shown.usual, shown.folder])
        if (folder != null) folder.id: folder.name,
    };
    final name = shown.folder?.name ?? l10n.noFolder;
    final color = context.conduitTheme.textSecondary;
    // With the text, as the name between them.
    final iconSize = MediaQuery.textScalerOf(context).scale(IconSize.sm);
    return Align(
      alignment: AlignmentDirectional.centerStart,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: Spacing.sm),
        child: AdaptivePopupMenuButton.widget<String>(
          key: const ValueKey('new-chat-folder'),
          semanticLabel: '${l10n.newChatFolderOfChat}: $name',
          items: [
            for (final MapEntry(key: id, value: name) in folders.entries)
              AdaptivePopupMenuItem<String>(
                value: id,
                label: name,
                checked: shown.folder?.id == id,
              ),
            AdaptivePopupMenuItem<String>(
              label: l10n.noFolder,
              checked: shown.folder == null,
            ),
          ],
          onSelected: (_, entry) {
            ConduitHaptics.selectionClick();
            final folder = ref.read(pendingFolderIdProvider.notifier);
            entry.value == shown.usual?.id && entry.value != null
                ? folder.clear()
                : folder.fileIn(entry.value);
          },
          child: ExcludeSemantics(
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: TouchTarget.minimum),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: Spacing.sm),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    FolderIconGlyph(
                      iconAlias: shown.folder?.meta?['icon']?.toString(),
                      size: iconSize,
                      color: color,
                    ),
                    const SizedBox(width: Spacing.xs),
                    Flexible(
                      child: Text(
                        name,
                        style: AppTypography.bodyMediumStyle.copyWith(
                          color: color,
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    const SizedBox(width: Spacing.xs),
                    Icon(
                      Platform.isIOS
                          ? CupertinoIcons.chevron_down
                          : Icons.keyboard_arrow_down,
                      size: iconSize,
                      color: color,
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
