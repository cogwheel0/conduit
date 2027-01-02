/// Application-wide providers: the server connection and its API client,
/// the model catalogue and selection, the conversation store, and the user's
/// account, settings and feature availability.
///
/// This file is the library root and holds nothing but its imports and its
/// `part` directives. The implementation lives in the parts, split by the
/// domain each group of providers serves.
///
/// They are `part` files rather than separate libraries because these
/// providers lean on library-private helpers across every seam, and because
/// a part is not separately importable -- so none of the several hundred
/// call sites had to change.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:clock/clock.dart';
import 'package:uuid/uuid.dart';
import 'package:crypto/crypto.dart';
import 'package:collection/collection.dart';
import 'package:dio/dio.dart' show DioException;
import 'package:meta/meta.dart';
import 'package:riverpod/riverpod.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';

import 'package:conduit_core/services/answer_copies.dart'
    show storedAnswerShowsAnything;
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/chat_search.dart';

import 'package:conduit_core/services/attachment_upload_queue.dart';

import 'package:conduit_core/auth/api_auth_interceptor.dart'
    show ApiAuthSnapshot;

import 'package:conduit_core/auth/auth_state_manager.dart';

import 'package:conduit_core/auth/openwebui_account_owner_marker.dart';
import 'package:conduit_core/auth/openwebui_account_summaries.dart';
import 'package:conduit_core/auth/openwebui_server_versions.dart';
import 'package:conduit_core/auth/openwebui_session_key.dart';
import 'package:conduit_core/models/openwebui_registry.dart';
import 'package:conduit_core/error/error_recovery_policy.dart';

import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/features/librechat/providers/librechat_sync_providers.dart';
import 'package:conduit_core/features/librechat/models/librechat_model.dart';
import 'package:conduit_core/features/librechat/providers/librechat_model_providers.dart';
import 'package:conduit_core/features/librechat/providers/librechat_composer_providers.dart'
    show isLibreChatToolId;
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';

import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/shared_link_chat.dart';
import 'package:conduit_core/models/unlisted_chat.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/models/demo_models.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/account_metadata.dart';
import 'package:conduit_core/models/backend_config.dart';
import 'package:conduit_core/models/browser_sign_in_config.dart';
import 'package:conduit_core/models/folder.dart';
import 'package:conduit_core/models/folder_icons.dart'
    show normalizeFolderIconAlias;
import 'package:conduit_core/models/file_info.dart';
import 'package:conduit_core/models/server_about_info.dart';
import 'package:conduit_core/models/server_memory.dart';
import 'package:conduit_core/models/server_names.dart';
import 'package:conduit_core/models/server_user_settings.dart';
import 'package:conduit_core/models/tool.dart';
import 'package:conduit_core/models/user_settings.dart';
import 'package:conduit_core/providers/unanswered_changes.dart';
import 'package:conduit_core/models/knowledge_base.dart';

import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_core/services/optimized_storage_service.dart';
import 'package:conduit_core/services/secure_credential_storage.dart';
import 'package:conduit_core/services/socket_service.dart';
import 'package:conduit_core/models/chat_handoff.dart';
import 'package:conduit_core/features/chat/services/openwebui_session_request.dart'
    show
        OpenWebUiAccountChangedException,
        OpenWebUiAccountHold,
        openWebUiAccountGone;
import 'package:conduit_core/features/chat/providers/answer_requested_at.dart';
import 'package:conduit_core/features/chat/providers/chat_connection_notes.dart'
    show chatConnectionNotesProvider;
import 'package:conduit_core/features/chat/providers/chat_handoff_providers.dart';
import 'package:conduit_core/features/chat/providers/undecided_replies.dart';
import 'package:conduit_core/features/chat/services/chat_model_service.dart';
import 'package:conduit_core/features/integrations/personal_tool_execution.dart';
import 'package:conduit_core/features/integrations/providers/personal_connections_providers.dart';

import 'package:conduit_core/services/connectivity_service.dart';

import 'package:conduit_core/services/conversation_parsing.dart';

import 'package:conduit_core/persistence/account_scoped_preferences.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/persistence/unfinished_sign_outs.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';

import 'package:conduit_core/utils/profile_avatar.dart'
    show normalizeProfileImageUrl;
import 'package:conduit_core/utils/after_refresh.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:conduit_core/utils/list_loads.dart';
import 'package:conduit_core/utils/list_repeats.dart';

import 'package:conduit_core/utils/read_settled.dart'
    show readFirstAnswer, readSettled;
import 'package:conduit_core/utils/server_version_compat.dart';
import 'package:conduit_core/utils/user_avatar_utils.dart';

import 'package:conduit_core/services/worker_manager.dart';

import 'package:conduit_core/providers/account_change_chats.dart'
    show AccountChange, accountChangeEndsChat, chatOwnerOf, keepAccountAnswered;
import 'package:conduit_core/providers/chat_picks_session.dart';
import 'package:conduit_core/features/notifications/services/notification_event_classifier.dart';
import 'package:conduit_core/features/tether/tether_devices.dart';
import 'package:conduit_core/features/tools/providers/tools_providers.dart';
import 'package:conduit_core/features/terminal/models/terminal_agent_model.dart';
import 'package:conduit_core/features/terminal/providers/terminal_providers.dart'
    show FolderMachine, chatFolderMachineProvider, chatOwnTerminalProvider;
import 'package:conduit_core/features/navigation/providers/drawer_section_notifiers.dart'
    show expandedFoldersProvider;
import 'package:conduit_core/features/chat/voice_mode/voice_call_account.dart'
    show endVoiceCallsProvider;
import 'package:conduit_core/providers/openwebui_accounts_controller.dart'
    show forgetWaitingMessages, fullSignOutOver;
import 'package:conduit_core/providers/full_sign_outs.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show
        ChatModelRead,
        ChatMutationOwnerToken,
        captureChatMutationOwner,
        chatMessagesProvider,
        chatMutationTokenStillActive,
        chatOwnsSelection,
        folderModelLookupProvider,
        folderBeforeDefault,
        chatSessionRegistryProvider,
        keepOpenWebUiUserSettings,
        openChatIsOn,
        showChatModel,
        temporaryChatSessionOf;
import 'package:conduit_core/database/account_storage_isolation.dart'
    show
        conversationUsesOpenWebUiStorage,
        openWebUiAccountStorageIsolationProvider;
import 'package:conduit_core/features/chat/composer/composer_draft_binding.dart'
    show messageBoxesProvider;
import 'package:conduit_core/features/chat/composer/draft_boxes.dart'
    show draftBoxesProvider;
import 'package:conduit_core/features/chat/composer/new_chat_model.dart'
    show waitingModelProvider;
import 'package:conduit_core/features/chat/composer/stored_composer_item.dart';
import 'package:conduit_core/features/chat/providers/attached_files_provider.dart'
    show FileUploadState, queuedDraftAttachmentsProvider;
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/push/providers/push_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart';
import 'package:conduit_core/features/direct_connections/services/direct_chat_storage.dart'
    show directAnswerIsCutOff;
import 'package:conduit_core/features/chat/services/answer_failure_rules.dart'
    show AnswerErrorCode, AnswerSource, answerErrorFor;
import 'package:conduit_core/models/chat_comparison.dart'
    show kSettledHereMetadataKey, kWrittenHereMetadataKey;
import 'package:conduit_core/database/mappers/chat_blob_mapper.dart'
    show MessageRowData;
import 'package:conduit_core/sync/clock.dart';
import 'package:conduit_core/features/direct_connections/direct_connections.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_mcp_providers.dart';
import 'package:conduit_core/features/web_search/services/direct_web_search_mode.dart';

import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/providers/primary_account_providers.dart';

import 'package:conduit_core/models/socket_transport_availability.dart';
import 'package:conduit_core/models/rights_unread.dart';

import 'package:conduit_core/providers/storage_providers.dart';

import 'package:drift/drift.dart' show Value;

import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/chats_dao.dart' show ChatListEntry;
import 'package:conduit_core/database/daos/outbox_folder_moves.dart';

import 'package:conduit_core/database/database_manager.dart'
    show DatabaseLifetimeLease, DatabaseManager;
import 'package:conduit_core/database/database_provider.dart';

import 'package:conduit_core/ports/app_lifecycle.dart';
import 'package:conduit_core/providers/held_for_account.dart';
import 'package:conduit_core/providers/host_ports.dart';

import 'package:conduit_core/database/chat_database_repository.dart';

import 'package:conduit_core/database/local_conversation_loader.dart';

import 'package:conduit_core/database/mappers/conversation_assembler.dart';

import 'package:conduit_core/sync/others_chats.dart';
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/sync/id_remapper.dart' show RemapEvent;
import 'package:conduit_core/sync/pull_sync.dart';
import 'package:conduit_core/sync/primary_sync.dart';
import 'package:conduit_core/sync/primary_sync_provider.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:conduit_core/features/notifications/services/notification_thread_clearer.dart'
    show clearReadChatThreads;
import 'package:conduit_core/features/web_embed/web_embed_server_rule.dart'
    show webEmbedServerRuleWaitProvider;
import 'package:uuid/uuid.dart' show Uuid;

export 'package:conduit_core/providers/storage_providers.dart';

part 'app_providers_active_chats_sync.dart';
part 'app_providers_active_conversation.dart';
part 'app_providers_api_service.dart';
part 'app_providers_chat_session.dart';
part 'app_providers_conversation_identity.dart';
part 'app_providers_conversations.dart';
part 'app_providers_current_user.dart';
part 'app_providers_default_model.dart';
part 'app_providers_feature_availability.dart';
part 'app_providers_folder_changes.dart';
part 'app_providers_folder_conversations.dart';
part 'app_providers_mark_read.dart';
part 'app_providers_known_default.dart';
part 'app_providers_model_selection.dart';
part 'app_providers_models.dart';
part 'app_providers_new_chat_folder.dart';
part 'app_providers_openwebui_ownership.dart';
part 'app_providers_search.dart';
part 'app_providers_server_config.dart';
part 'app_providers_shown_chats.dart';
part 'app_providers_sign_out.dart';
part 'app_providers_socket.dart';
part 'app_providers_temporary_chat.dart';
part 'app_providers_user_settings.dart';
part 'app_providers_workspace_content.dart';
part 'app_providers.g.dart';
