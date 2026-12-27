import 'package:conduit_core/features/chat/providers/new_chat_folder_shown.dart';
import 'package:conduit_core/models/folder.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../l10n/app_localizations.dart';
import '../../../core/services/haptic_service.dart';
import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/widgets/platform_ui/platform_ui.dart';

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
    return Align(
      alignment: AlignmentDirectional.centerStart,
      child: Padding(
        padding: const EdgeInsetsDirectional.only(
          start: Spacing.md,
          bottom: Spacing.xs,
        ),
        child: Semantics(
          label: l10n.newChatFolderOfChat,
          child: AdaptivePopupMenuButton.text<String>(
            key: const ValueKey('new-chat-folder'),
            label: shown.folder?.name ?? l10n.noFolder,
            tint: context.conduitTheme.textSecondary,
            shrinkWrap: true,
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
          ),
        ),
      ),
    );
  }
}
