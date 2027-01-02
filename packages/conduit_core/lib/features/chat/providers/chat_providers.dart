/// Providers for the chat feature: the message transcript, the turn
/// pipelines for all three backends, and the conversation mutations.
///
/// This file is the library root and holds nothing but its imports and its
/// `part` directives. The implementation lives in the parts, which are split
/// by domain rather than by layer -- a turn pipeline touches state, storage
/// and transport together, so cutting it any other way would just scatter it.
///
/// They are `part` files rather than separate libraries on purpose. The code
/// leans hard on library-private helpers across every seam (the `ref` readers
/// in `chat_context_readers.dart` are reached from all of them), so making it
/// libraries would mean promoting that scaffolding to public API. Parts keep
/// privacy intact and keep every importer's path unchanged.
library;

import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:clock/clock.dart' show Clock, clock;
import 'package:conduit_core/network/network_address.dart';
import 'package:crypto/crypto.dart' show sha256;
import 'package:dio/dio.dart'
    show CancelToken, DioException, DioExceptionType, RequestOptions;
import 'package:drift/drift.dart' show Value;
import 'package:meta/meta.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_mcp_rest.dart';
import 'package:conduit_core/services/share_staging_cleanup.dart' show keepBytes;
import 'package:conduit_core/models/shared_chat.dart';
import 'package:conduit_core/features/chat/providers/undecided_replies.dart'
    show
        UndecidedReplies,
        undecidedRepliesProvider,
        undecidedReplyLooks,
        undecidedReplyPauseProvider,
        uploadedFilesOf;
import 'package:conduit_core/models/unlisted_chat.dart' show isUnlistedChat;
import 'package:conduit_core/network/unanswered.dart'
    show UnansweredRequest, unansweredRequestOf;
import 'package:conduit_core/sync/sync_api_client.dart' show saysChatIsGone;
import 'package:conduit_core/features/chat/utils/shown_question_text.dart';
import 'package:conduit_core/l10n/core_strings_locale.dart'
    show coreStringsProvider;
import 'package:conduit_core/models/chat_title.dart';
import 'package:conduit_core/utils/model_display_name.dart'
    show displayNameForModel;

import 'package:conduit_core/utils/openwebui_request_variables.dart';
import 'package:conduit_core/features/notifications/services/notification_policy.dart'
    show kWaitingAlertGrace;
import 'package:conduit_core/ports/app_lifecycle.dart';
import 'package:conduit_core/ports/background_execution_port.dart';
import 'package:conduit_core/ports/wakelock_port.dart';
import 'package:riverpod/riverpod.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';
import 'package:uuid/uuid.dart';

import 'package:conduit_core/auth/api_auth_interceptor.dart';
import 'package:conduit_core/auth/messages_on_their_way.dart';
import 'package:conduit_core/auth/openwebui_account_owner_marker.dart';
import 'package:conduit_core/auth/proxy_sign_in_needed.dart';
import 'package:conduit_core/auth/sign_in_failure.dart'
    show isOpenWebUiError, mayBeProxyAnswer;

import 'package:conduit_core/models/backend_config.dart';
import 'package:conduit_core/models/chat_comparison.dart';
import 'package:conduit_core/services/file_refusal.dart';
import 'package:conduit_core/features/hermes/models/hermes_approval_state.dart';
import 'package:conduit_core/features/hermes/services/hermes_image_limits.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/message_voice.dart';
import 'package:conduit_core/models/machine_id.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/openwebui_chat_prompt.dart';
import 'package:conduit_core/models/openwebui_chat_settings.dart';
import 'package:conduit_core/models/openwebui_chat_settings_form.dart'
    show ChatParamsPatch;
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/file_info.dart';
import 'package:conduit_core/models/folder.dart'
    show Folder, FolderProjectDefaults;
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/server_names.dart';
import 'package:conduit_core/models/shared_link_chat.dart';
import 'package:conduit_core/models/user.dart' show User;
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';

import 'package:conduit_core/database/mappers/device_text.dart';
import 'package:conduit_core/database/account_storage_isolation.dart';
// Re-exported because it used to live in this library and a dozen callers
// still reach it through here. An imported symbol is not re-exported, so
// moving it to the core without this turns every one of those into an error.
export 'package:conduit_core/models/shared_link_chat.dart';
export 'package:conduit_core/database/account_storage_isolation.dart'
    show conversationUsesOpenWebUiStorage;
// The refusal a send of this library throws when its context is not taken.
export 'package:conduit_core/features/chat/services/chat_send_route.dart'
    show ChatContextNotTakenException;
// What a change of an Open WebUI chat here throws once its account changed.
export 'package:conduit_core/features/chat/services/openwebui_session_request.dart'
    show OpenWebUiAccountChangedException;
import 'package:collection/collection.dart'
    show DeepCollectionEquality, ListEquality;
import 'package:conduit_core/database/daos/chats_dao.dart'
    show AnswerTextSave;
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/chats_dao.dart'
    show AllReadBoundary, ChatsDao;
import 'package:conduit_core/database/daos/sent_words.dart'
    show EditPlace;
import 'package:conduit_core/database/daos/outbox_completion_answers.dart';
import 'package:conduit_core/database/daos/outbox_dao.dart';
import 'package:conduit_core/database/daos/outbox_folder_moves.dart';
import 'package:conduit_core/database/daos/outbox_kept_deletes.dart';
import 'package:conduit_core/database/daos/stored_chat_params.dart';
import 'package:conduit_core/database/daos/stored_chat_title.dart';
import 'package:conduit_core/database/daos/unsent_chat_deletes.dart';
import 'package:conduit_core/database/database_manager.dart';

import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/services/openwebui_answer_error.dart';
import 'package:conduit_core/services/shown_answers.dart';
import 'package:conduit_core/features/chat/read_aloud/finished_answer_reading.dart'
    show finishedAnswerReadersProvider;
import 'package:conduit_core/features/chat/services/openwebui_session_request.dart';
import 'package:conduit_core/features/librechat/providers/librechat_answering_providers.dart';
import 'package:conduit_core/features/librechat/providers/librechat_model_providers.dart'
    show libreChatCatalogUnread, libreChatModelCatalogProvider;
import 'package:conduit_core/features/librechat/providers/librechat_sync_providers.dart';
import 'package:conduit_core/features/librechat/models/librechat_model.dart';
import 'package:conduit_core/features/librechat/models/librechat_share.dart';
import 'package:conduit_core/features/librechat/models/librechat_tools.dart';
import 'package:conduit_core/features/librechat/providers/librechat_composer_providers.dart';
import 'package:conduit_core/features/chat/services/chat_turn_gate.dart'
    show whileChatHeldByCore;
import 'package:conduit_core/features/librechat/models/librechat_transport.dart';
import 'package:conduit_core/features/librechat/models/librechat_account.dart';
import 'package:conduit_core/features/librechat/providers/librechat_pauses_aside.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/features/channels/utils/channel_link_target.dart'
    show openWebUiServerInCharge;
import 'package:conduit_core/network/server_origin.dart' show joinServerAddress;
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/features/librechat/services/librechat_errors.dart';
import 'package:conduit_core/features/librechat/services/librechat_message_mapper.dart';
import 'package:conduit_core/features/librechat/services/librechat_provenance.dart';
import 'package:conduit_core/features/librechat/services/librechat_stream_client.dart';
import 'package:conduit_core/features/librechat/services/librechat_sync_engine.dart'
    show LibreChatSyncEngine;
import 'package:conduit_core/features/librechat/services/librechat_turn_runner.dart';

import 'package:conduit_core/database/chat_database_repository.dart';

import 'package:conduit_core/database/local_conversation_loader.dart';

import 'package:conduit_core/database/mappers/answer_edit.dart'
    show editableAnswerText;
import 'package:conduit_core/database/mappers/chat_blob_mapper.dart';
import 'package:conduit_core/database/mappers/conversation_assembler.dart';
import 'package:conduit_core/database/mappers/note_mapper.dart'
    show decodeJsonMap;

import 'package:conduit_core/providers/host_ports.dart';

import 'package:conduit_core/providers/account_change_chats.dart'
    show
        ChatOwner,
        asAskedNext,
        asHermesAskedNext,
        asItsOwners,
        asTheAccounts,
        asToldBefore,
        asToldThroughAccount,
        asToldTo,
        asToldToHermes,
        chatOwnerOf,
        connectionTold,
        hermesTold,
        isAskedNext,
        keptByHermes,
        toldConnectionOf,
        toldThroughAccount;
import 'package:conduit_core/models/rights_unread.dart';
import 'package:conduit_core/providers/answering_chats.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/sync/outbox_op_wait.dart';
import 'package:conduit_core/utils/read_settled.dart'
    show forgetFailure, readFirstAnswer;
import 'package:conduit_core/sync/chat_locks.dart';

import 'package:conduit_core/sync/clock.dart';

import 'package:conduit_core/sync/id_remapper.dart';
import 'package:conduit_core/sync/kept_replies.dart';

import 'package:conduit_core/features/tailscale/providers/tailscale_providers.dart'
    show tailscaleRouterProvider;
import 'package:conduit_core/features/tailscale/services/tailscale_route_refused.dart'
    show TailscaleRouteRefused, tailscaleRefusalIn;
import 'package:conduit_core/features/tailscale/services/tailscale_router.dart'
    show TailscaleRefusedRoute;
import 'package:conduit_core/sync/outbox_drainer.dart'
    show
        OfflineOutboxDeferral,
        OutboxDeferralException,
        RefusalUnconfirmed,
        TimedOutboxDeferral;
import 'package:conduit_core/sync/pull_sync.dart'
    show parsePulledChatWorker, savedMessages, tookCopy, tookMessage;
import 'package:conduit_core/sync/sends_ahead.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:conduit_core/sync/sync_api_client.dart'
    show StaleParentRefusal, SyncTerminalException;

import 'package:conduit_core/features/chat/providers/queued_completion_provider.dart'
    show
        AnswerState,
        answerStates,
        chatSessionScopedQueuedCompletionOverrides;
import 'package:conduit_core/features/chat/attachments/attachment_routing.dart';
import 'package:conduit_core/features/chat/attachments/other_model_files.dart';
import 'package:conduit_core/features/chat/providers/chat_connection_notes.dart';
import 'package:conduit_core/features/chat/services/chat_model_service.dart';
import 'package:conduit_core/features/chat/services/chat_send_route.dart';
import 'package:conduit_core/features/chat/composer/composer_busy.dart'
    show chatSessionScopedComposerBusyOverrides;
import 'package:conduit_core/features/chat/services/chat_draft_queue.dart'
    show chatSessionScopedDraftQueueOverrides;
import 'package:conduit_core/features/chat/providers/answer_requested_at.dart'
    show heldAnswersProvider;
import 'package:conduit_core/services/chat_completion_transport.dart';
import 'package:conduit_core/services/temporary_chat_summaries.dart';

import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/answer_copies.dart';
import 'package:conduit_core/services/moa_completion.dart';
import 'package:conduit_core/services/openwebui_stream_parser.dart';

import 'package:conduit_core/services/connectivity_service.dart'
    show isOnlineProvider;
import 'package:conduit_core/services/location_service.dart';
import 'package:conduit_core/services/media_upload.dart'
    show kDirectChatOtherModelMessage;
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_core/services/socket_service.dart';
import 'package:conduit_core/services/streaming_response_controller.dart';

import 'package:conduit_core/services/streaming_helper.dart';
import 'package:conduit_core/services/structured_output.dart';
import 'package:conduit_core/services/direct_replay_output.dart'
    show parseConduitDirectReplayOutput;
import 'package:conduit_core/services/structured_output_renderer.dart';
import 'package:conduit_core/services/openwebui_outlet.dart';

import 'package:conduit_core/services/performance_profiler.dart';

import 'package:conduit_core/services/conversation_parsing.dart';
import 'package:conduit_core/services/answer_landing.dart';

import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/utils/conversation_citations.dart';
import 'package:conduit_core/utils/debug_logger.dart';

import 'package:conduit_core/utils/json_normalization.dart';
import 'package:conduit_core/utils/foundation_compat.dart';

import 'package:conduit_core/utils/message_tree_utils.dart' as message_tree;

import 'package:conduit_core/utils/openwebui_message_payload.dart';
import 'package:conduit_core/utils/openwebui_source_parser.dart';
import 'package:conduit_core/utils/persisted_message_content.dart';

import 'package:conduit_markdown/conduit_markdown.dart';

import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';

import 'package:conduit_core/features/chat/utils/file_utils.dart'
    show declaredFileType, isImageFileRecord;
import 'package:conduit_core/features/chat/utils/follow_ups_socket_event.dart';
import 'package:conduit_core/features/chat/utils/chat_share_url.dart';

import 'package:conduit_core/features/hermes/models/hermes_approval_cost.dart';
import 'package:conduit_core/features/hermes/models/hermes_chat_input.dart';
import 'package:conduit_core/features/hermes/models/hermes_files_rule.dart';
import 'package:conduit_core/features/hermes/models/hermes_capabilities.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_connection_profile.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';

import 'package:conduit_core/features/hermes/controllers/hermes_busy_turn_controller.dart';

import 'package:conduit_core/features/hermes/providers/hermes_connection_switch_prompt.dart';
import 'package:conduit_core/features/hermes/providers/hermes_gone_drafts.dart'
    show hermesDraftOwnerProvider;
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/providers/hermes_sessions_on_screen.dart'
    show hermesConnectionIdentityInUse;
import 'package:conduit_core/features/hermes/providers/hermes_background_work_providers.dart'
    show chatSessionScopedHermesWorkOverrides;
import 'package:conduit_core/features/push/models/push_status.dart'
    show PushState, PushStatus;
import 'package:conduit_core/features/push/models/push_target.dart'
    show PushTarget;
import 'package:conduit_core/features/push/providers/push_providers.dart';
import 'package:conduit_core/features/hermes/models/hermes_clarify_form.dart';
import 'package:conduit_core/features/hermes/models/hermes_queued_turn.dart'
    show HermesStartedTurn, HermesTurnRows;
import 'package:conduit_core/features/hermes/models/hermes_run_event.dart';
import 'package:conduit_core/features/hermes/services/hermes_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_copied_history_store.dart';
import 'package:conduit_core/features/hermes/services/hermes_backend_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_decision_projection.dart';
import 'package:conduit_core/features/hermes/services/hermes_bot_chat.dart'
    show chatHermesBotPresentation;
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_history_edit.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_transport.dart'
    show isHermesDesktopSessionNotFound;
import 'package:conduit_core/features/hermes/services/hermes_kept_turn.dart';
import 'package:conduit_core/features/hermes/services/hermes_local_document_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_local_document_trust_store.dart';
import 'package:conduit_core/features/hermes/services/hermes_message_mapper.dart';
import 'package:conduit_core/features/hermes/services/hermes_stored_prompt.dart'
    show hermesFilesInPrompt, kHermesStoredPromptMeta;
import 'package:conduit_core/features/hermes/services/hermes_answer_segments.dart';
import 'package:conduit_core/features/hermes/services/hermes_answer_text.dart';
import 'package:conduit_core/features/hermes/services/hermes_queued_answer.dart';
import 'package:conduit_core/features/hermes/services/hermes_reach_wait.dart';
import 'package:conduit_core/features/hermes/services/hermes_running_answer.dart';
import 'package:conduit_core/features/hermes/services/hermes_run_transport.dart';
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart';
import 'package:conduit_core/features/direct_connections/direct_connections.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_mcp_providers.dart';
import 'package:conduit_core/features/direct_connections/models/direct_mcp_server.dart';
import 'package:conduit_core/features/direct_connections/services/direct_mcp_client.dart';

import 'package:conduit_core/features/chat/models/chat_context_attachment.dart';
import 'package:conduit_core/features/chat/providers/context_attachments_provider.dart';
import 'package:conduit_core/features/chat/providers/reasoning_effort_provider.dart';
import 'package:conduit_core/features/chat/providers/openwebui_chat_prompt_provider.dart';
import 'package:conduit_core/features/chat/providers/openwebui_waiting_forms.dart'
    show openWebUiFormsRejoinProvider;

import 'package:conduit_core/features/tools/providers/tools_providers.dart';
import 'package:conduit_core/features/tools/tool_without_sign_in.dart'
    show answersWithoutTool;
import 'package:conduit_core/features/terminal/models/terminal_agent_model.dart';
import 'package:conduit_core/models/model_controls.dart';
import 'package:conduit_core/features/terminal/models/terminal_models.dart'
    show TerminalServerInfo;
import 'package:conduit_core/features/terminal/providers/chat_terminals.dart';
import 'package:conduit_core/features/terminal/providers/terminal_providers.dart';
import 'package:conduit_core/features/terminal/services/terminal_service.dart'
    show TerminalService;
import 'package:conduit_core/features/chat/voice_mode/chat_voice_mode_controller.dart'
    show
        ChatVoiceModeSnapshot,
        chatSessionScopedVoiceOverrides,
        chatVoiceModeControllerProvider;
import 'package:conduit_core/features/integrations/personal_tool_execution.dart';
import 'package:conduit_core/features/integrations/personal_connection_client.dart';
import 'package:conduit_core/features/integrations/personal_connection_settings.dart';
import 'package:conduit_core/features/integrations/providers/personal_connections_providers.dart'
    show personalConnectionsOfferedProvider, personalSelectionNoticeProvider;
import 'package:conduit_core/features/tether/tether_offers.dart'
    show isTetherModel, tetherAnswerRecord;
import 'package:conduit_core/features/chat/services/answer_arrival.dart';
import 'package:conduit_core/features/chat/services/answer_failure_rules.dart';
import 'package:conduit_core/features/hermes/services/hermes_answer_errors.dart';
import 'package:conduit_core/features/librechat/models/librechat_message.dart';
import 'package:conduit_core/features/navigation/providers/front_requests.dart';
import 'package:conduit_core/features/navigation/providers/listed_chat_name.dart'
    show listedChatName;
import 'package:conduit_core/features/librechat/models/librechat_stream_event.dart'
    show LibreChatStreamFinal;
import 'package:conduit_core/features/librechat/services/librechat_answer_errors.dart';
import 'package:conduit_core/features/librechat/services/librechat_api_service.dart'
    show LibreChatApiService;
import 'package:conduit_core/features/tether/tether_relay_failure.dart'
    show
        answerViaTether,
        withTetherRecord,
        withTetherRecordOf,
        withTetherRecordOfVersion;
import 'package:conduit_core/utils/system_prompt.dart';
import 'package:conduit_core/features/direct_connections/services/direct_chat_storage.dart';
import 'package:conduit_core/features/web_search/web_search.dart';

import '../services/chat_transport_dispatch.dart';

import 'package:conduit_core/features/chat/services/chat_backup.dart'
    show ChatImportPreview, prepareChatImport;
import 'package:conduit_core/features/chat/services/chat_backend_readiness.dart';
import 'package:conduit_core/features/chat/services/chat_branch_service.dart';
import 'package:conduit_core/features/chat/services/code_execution.dart'
    show chatIsOpenWebUis;
import 'package:conduit_core/features/chat/services/chat_data_controls.dart';
import 'package:conduit_core/features/chat/services/chat_transcript_file.dart';
import 'package:conduit_core/features/chat/views/transcript_rows.dart'
    show chatModelLookup, chatModelPresentation;
import 'package:conduit_core/features/chat/services/chat_comparison_service.dart';
import 'package:conduit_core/features/chat/services/comparison_features.dart';
import 'package:conduit_core/features/chat/services/chat_history_reader.dart';
import 'package:conduit_core/features/chat/composer/launch_hold.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_context.dart'
    show
        newChatDraftOfAnyModel,
        resolveComposerDraftContext,
        windowsKeepDraftsProvider;
import 'package:conduit_core/features/chat/composer/draft_boxes.dart';
import 'package:conduit_core/features/chat/composer/draft_model.dart';
import 'package:conduit_core/features/chat/composer/left_in_box.dart';
import 'package:conduit_core/features/chat/composer/new_chat_model.dart'
    show DraftsModel, draftsModel, waitingModel, waitingModelProvider;
import 'package:conduit_core/features/chat/composer/sent_messages.dart';
import 'package:conduit_core/features/chat/composer/stored_composer_item.dart'
    show StoredComposerFile, StoredComposerModel;
import 'package:conduit_core/features/chat/providers/attached_files_provider.dart';
import 'package:conduit_core/features/chat/providers/chat_model_choice.dart';
import 'package:conduit_core/providers/chat_picks_session.dart';
import 'package:conduit_core/providers/primary_account_providers.dart'
    show PrimaryAccountRef;
import 'package:conduit_core/features/chat/services/reviewer_mode_service.dart';
import 'package:conduit_core/features/notifications/services/notification_thread_clearer.dart'
    show clearReadChatThreads, notificationsDeliveredNow;
import 'package:conduit_core/ports/delivered_notifications_port.dart';
import 'package:conduit_core/features/notifications/models/notification_scope.dart';
import 'package:conduit_core/features/notifications/providers/notification_permission.dart';
import 'package:conduit_core/features/notifications/services/waiting_alerts.dart';
import 'package:conduit_core/features/notifications/services/hermes_push_watches.dart'
    show
        HermesPushWatches,
        hermesDashboardSessionAuthority,
        hermesPushWatchesProvider;
import 'package:conduit_core/utils/steady_stopwatch.dart';

part 'chat_account_runs.dart';
part 'chat_action_availability.dart';
part 'chat_answer_hold.dart';
part 'chat_answer_landing.dart';
part 'chat_answerer_notes.dart';
part 'chat_attachments.dart';
part 'chat_branch_controller.dart';
part 'chat_capability_providers.dart';
part 'chat_comparison_controller.dart';
part 'chat_comparison_features.dart';
part 'chat_composer_providers.dart';
part 'chat_context_readers.dart';
part 'chat_continue_response.dart';
part 'chat_conversation_mutations.dart';
part 'chat_data_controls_controller.dart';
part 'chat_deletes.dart';
part 'chat_direct_routing.dart';
part 'chat_direct_send_checks.dart';
part 'chat_direct_turns.dart';
part 'chat_direct_completion.dart';
part 'chat_answers_asked_here.dart';
part 'chat_earlier_messages.dart';
part 'chat_error_content.dart';
part 'chat_feature_defaults.dart';
part 'chat_folder.dart';
part 'chat_generation_control.dart';
part 'chat_headless_completion.dart';
part 'chat_local_save.dart';
part 'chat_mark_all_read.dart';
part 'chat_hermes_approvals.dart';
part 'chat_hermes_asks.dart';
part 'chat_hermes_decisions.dart';
part 'chat_hermes_kept_answers.dart';
part 'chat_hermes_left_answers.dart';
part 'chat_hermes_open_turns.dart';
part 'chat_hermes_projection_store.dart';
part 'chat_hermes_prompts.dart';
part 'chat_hermes_push_watch.dart';
part 'chat_hermes_replay.dart';
part 'chat_hermes_session_cleanup.dart';
part 'chat_hermes_session_reuse.dart';
part 'chat_hermes_edits.dart';
part 'chat_hermes_started_turns.dart';
part 'chat_hermes_turns.dart';
part 'chat_librechat_completions.dart';
part 'chat_librechat_pauses.dart';
part 'chat_librechat_runs.dart';
part 'chat_librechat_turns.dart';
part 'chat_message_structure.dart';
part 'chat_model_controls.dart';
part 'chat_messages_adoption.dart';
part 'chat_messages_done_recovery.dart';
part 'chat_messages_notifier.dart';
part 'chat_messages_task_monitor.dart';
part 'chat_mutation_ownership.dart';
part 'chat_open_model.dart';
part 'chat_openapi_tools.dart';
part 'chat_openwebui_changes.dart';
part 'chat_openwebui_requests.dart';
part 'chat_openwebui_settings.dart';
part 'chat_regeneration.dart';
part 'chat_send_handle.dart';
part 'chat_send_kept.dart';
part 'chat_send_message.dart';
part 'chat_send_placeholder.dart';
part 'chat_send_refusals.dart';
part 'chat_session_scope.dart';
part 'chat_share_publishing.dart';
part 'chat_shared_links.dart';
part 'chat_shared_replies.dart';
part 'chat_shown_message_ids.dart';
part 'chat_session_lifecycle.dart';
part 'chat_terminal_agents.dart';
part 'chat_streaming_content.dart';
part 'chat_transcript_paging.dart';
part 'chat_turn_on_its_way.dart';
part 'chat_voice_chat_metadata.dart';
part 'chat_providers.g.dart';
