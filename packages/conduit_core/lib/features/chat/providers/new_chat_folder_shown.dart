import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart';
import 'package:conduit_core/models/folder.dart';
import 'package:conduit_core/providers/account_change_chats.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:riverpod/riverpod.dart';

/// Where the new chat on show goes, for its message box to say: [folder], or
/// none, with [usual] the one chosen for new chats.
typedef NewChatFolderShown = ({Folder? folder, Folder? usual});

/// Null when there is nothing to say: a chat is open, the model's chats have no
/// folder, or neither a folder was chosen for new chats nor one for this one.
final newChatFolderShownProvider = Provider.autoDispose<NewChatFolderShown?>((
  ref,
) {
  final open = ref.watch(
    activeConversationProvider.select((chat) => chat != null),
  );
  if (open) return null;
  final folderId = ref.watch(pendingFolderIdProvider);
  final usualId = ref.watch(newChatFolderProvider);
  if (folderId == null && usualId == null) return null;
  // What [newChatOwner] reads.
  ref
    ..watch(primaryAccountKindProvider)
    ..watch(isAuthenticatedProvider2)
    ..watch(directHistoryPolicyProvider);
  final owner = newChatOwner(
    ref,
    ref.watch(selectedModelProvider),
    temporary: ref.watch(temporaryChatEnabledProvider),
  );
  if (owner != ChatOwner.openWebUi) return null;
  final folders = ref.watch(foldersProvider).value ?? const <Folder>[];
  Folder? named(String? id) =>
      folders.where((folder) => folder.id == id).firstOrNull;
  final shown = (folder: named(folderId), usual: named(usualId));
  return shown.folder == null && shown.usual == null ? null : shown;
});
