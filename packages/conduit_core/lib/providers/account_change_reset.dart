import 'package:conduit_core/features/channels/providers/channel_providers.dart';
import 'package:conduit_core/features/chat/composer/draft_boxes.dart';
import 'package:conduit_core/features/chat/composer/new_chat_model.dart'
    show waitingModelProvider;
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/providers/context_attachments_provider.dart';
import 'package:conduit_core/features/chat/providers/knowledge_cache_provider.dart';
import 'package:conduit_core/features/direct_connections/direct_connections.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_mcp_providers.dart'
    show kDirectMcpToolIdPrefix;
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/notes/providers/notes_providers.dart'
    show activeNoteProvider;
import 'package:conduit_core/features/prompts/providers/prompts_providers.dart'
    show activePromptCommandProvider;
import 'package:conduit_core/features/terminal/providers/terminal_providers.dart'
    show terminalPicksProvider;
import 'package:conduit_core/features/tools/providers/tools_providers.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/providers/account_change_chats.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:riverpod/misc.dart' show ProviderOrFamily;

/// Drops the keep-alive state that holds the previous Open WebUI account's
/// data or selections, when the active account changes. An open on-device
/// or Hermes chat survives, and so does a Direct or Hermes model picked
/// before the change: they belong to no account.
///
/// [ref] is the host's reader: a `Ref` in the app, the container in
/// `conduitd`. Providers only a host has (its sockets' listeners, a screen's
/// selection) stay that host's to reset.
void resetOpenWebUiAccountState(dynamic ref) {
  final active = ref.read(activeConversationProvider) as Conversation?;
  final selectedModel = ref.read(selectedModelProvider) as Model?;
  final chatEnds =
      active == null ||
      accountChangeEndsChat(
        AccountChange.openWebUiSession,
        chatOwnerOf(active),
      );
  // One nobody picked was chosen for the account that goes, or for none.
  final keepModel =
      selectedModel != null &&
      (ref.read(isManualModelSelectionProvider) || !chatEnds) &&
      (isLocallyMintedDirectModel(selectedModel) ||
          isHermesModel(selectedModel));
  (ref.read(draftBoxesProvider) as DraftBoxes)
      .discard<ContextAttachmentsNotifier>();
  for (final ProviderOrFamily provider in <ProviderOrFamily>[
    conversationsProvider,
    if (chatEnds) activeConversationProvider,
    foldersProvider,
    modelsProvider,
    if (!keepModel) selectedModelProvider,
    // Kept with the model: the account's default, restored as the account
    // changes, leaves a model chosen by hand alone.
    if (!keepModel) isManualModelSelectionProvider,
    waitingModelProvider,
    defaultModelProvider,
    imageModelsProvider,
    currentUserProvider,
    userSettingsProvider,
    rawUserSettingsProvider,
    personalizationSettingsProvider,
    userMemoriesProvider,
    accountProfileProvider,
    serverAboutInfoProvider,
    userPermissionsProvider,
    availableVoicesProvider,
    backendConfigProvider,
    socketServiceManagerProvider,
    toolsListProvider,
    selectedTerminalIdProvider,
    terminalPicksProvider,
    selectedFilterIdsProvider,
    contextAttachmentsProvider,
    knowledgeBasesProvider,
    channelsListProvider,
    activeChannelProvider,
    channelMessagesProvider,
    threadMessagesProvider,
    channelTypingUsersProvider,
    // Selections that name the previous account's folders, prompts, notes
    // or chats.
    folderDraftModelNoticeProvider,
    folderDraftComparisonProvider,
    folderDraftComparisonNoticeProvider,
    searchQueryProvider,
    activePromptCommandProvider,
    activeNoteProvider,
    // A selection still loading no longer owns the reset selection state, so
    // it would never clear the loading flag it set.
    isLoadingConversationProvider,
  ]) {
    ref.invalidate(provider);
  }
  // This device's own MCP servers belong to no account.
  (ref.read(selectedToolIdsProvider.notifier) as SelectedToolIds).set([
    for (final id in ref.read(selectedToolIdsProvider) as List<String>)
      if (id.startsWith(kDirectMcpToolIdPrefix)) id,
  ]);
  (ref.read(pendingFolderIdProvider.notifier) as PendingFolderId).reset();
  (ref.read(knowledgeCacheProvider.notifier) as KnowledgeCacheNotifier)
      .clearAllCaches();
}
