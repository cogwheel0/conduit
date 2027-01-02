import 'package:material_ui/material_ui.dart';
import 'package:conduit/features/chat/providers/message_box_providers.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:conduit/l10n/app_localizations.dart';

import '../../../shared/theme/conduit_input_styles.dart';
import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/utils/platform_scroll_physics.dart';

import 'package:flutter/services.dart';
import 'package:flutter/foundation.dart'
    show listEquals, ValueListenable, visibleForTesting;
import 'package:conduit/core/services/haptic_service.dart';
import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/semantics.dart' show SemanticsService;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/utils/model_logos.dart'
    show ModelLogos, modelLogoCatalogRevisionProvider;

import 'dart:io' show File, Platform;
import 'dart:math' as math;

import '../../../shared/widgets/sidebar_layout_contract.dart';
import '../../../shared/widgets/sidebar_layout_constants.dart'
    show persistentSidebarBreakpoint;

import 'dart:async';

import 'package:conduit_core/features/direct_connections/providers/direct_mcp_rest.dart';
import 'package:conduit_core/auth/messages_on_their_way.dart';
import 'package:conduit_core/features/chat/attachments/known_files.dart';
import 'package:conduit_core/features/chat/attachments/other_model_files.dart'
    show answerGoesAgain;
import 'package:conduit_core/features/chat/server_speech/own_speech.dart'
    show AnswerOwner;
import 'package:conduit_core/features/chat/services/chat_backend_readiness.dart';
import 'package:conduit_core/features/native_screens/native_screen_choice.dart'
    show kNativeScreensBuilt;
import 'package:conduit_core/features/chat/services/url_context.dart';
import 'package:conduit_core/features/chat/providers/chat_model_choice.dart';
import 'package:conduit_core/features/chat/models/chat_context_attachment.dart';
import 'package:conduit_core/features/chat/models/model_selector_layout.dart';
import 'package:conduit_core/models/chat_title.dart';
import 'package:conduit_core/ports/app_lifecycle.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/host_ports.dart'
    show appLifecycleProvider;
import 'package:conduit_core/providers/primary_account_providers.dart';

import 'package:conduit_core/services/file_refusal.dart';
import 'package:conduit_core/services/interaction_activity.dart';

import '../../../core/services/native_sheet_hydration_service.dart';

import 'package:conduit_core/services/performance_profiler.dart';

import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/services/settings_service.dart';

import 'package:conduit_core/database/database_provider.dart';

import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/models/chat_transcript_window.dart';

import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart';
import 'package:conduit_core/features/direct_connections/services/direct_chat_bridge.dart';
import 'package:conduit_core/features/direct_connections/services/direct_model_registry.dart';
import 'package:conduit_core/features/terminal/providers/computer_providers.dart';

import '../../direct_connections/widgets/direct_mcp_message_interactions.dart';
import '../../terminal/widgets/computer_page.dart';

import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/composer/composer_placeholder.dart';
import 'package:conduit_core/features/chat/composer/left_in_box.dart';
import 'package:conduit_core/features/chat/composer/openwebui_prompt_answers.dart';
import 'package:conduit_core/features/chat/providers/openwebui_chat_prompt_provider.dart';
import 'package:conduit_core/features/chat/providers/openwebui_prompt_resolution.dart';
import 'package:conduit_core/features/chat/providers/temporary_chat_save.dart';

import 'package:conduit_core/features/hermes/models/hermes_files_rule.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/providers/hermes_background_work_providers.dart';
import 'package:conduit_core/features/navigation/providers/chat_opening.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/providers/hermes_todo_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_bot_chat.dart';
import 'package:conduit_core/features/hermes/services/hermes_decision_projection.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_local_document_trust_store.dart';
import 'package:conduit_core/features/hermes/services/hermes_history_edit.dart'
    show hermesTranscriptRowId;
import 'package:conduit_core/features/hermes/services/hermes_message_mapper.dart';
import 'package:conduit_core/features/hermes/services/hermes_pending_decision_store.dart';
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart';
import 'package:conduit_core/features/librechat/models/librechat_tools.dart'
    show LibreChatPendingAction;
import 'package:conduit_core/features/librechat/models/librechat_model.dart'
    show isLibreChatModel;

import '../../hermes/widgets/hermes_background_work_chip.dart';
import '../../hermes/widgets/hermes_bot_avatar.dart';
import '../../hermes/widgets/hermes_context_usage_sheet.dart';
import '../../hermes/widgets/hermes_session_tile.dart'
    show hermesSessionCommandAction;
import '../../hermes/widgets/hermes_message_interactions.dart';
import '../../hermes/widgets/hermes_read_only_session_notice.dart';
import '../../hermes/widgets/hermes_todo_card.dart';
import '../widgets/live_connection_button.dart';
import '../../librechat/widgets/librechat_prompt_overlay.dart';
import '../../navigation/providers/chat_back_provider.dart';
import '../../navigation/utils/chat_list_back.dart';

import 'package:conduit_core/utils/debug_logger.dart';
import 'package:conduit_core/utils/model_display_name.dart';
import 'package:conduit_core/utils/user_display_name.dart'
    show deriveGreetingName;

import '../../../core/utils/model_icon_utils.dart';
import '../../../shared/widgets/markdown/markdown_compile_service.dart';

import '../../../platform/android_assistant_handler.dart';
import '../../../platform/conduit_platform_apis.g.dart'
    show
        PlatformNativeChatPicker,
        PlatformNativeChatTemporaryAction,
        PlatformNativeChatWebPageRefusal;
import '../../../platform/native_chat_page.dart';
import '../../../platform/native_drawer.dart' show NativeDrawer;
import '../../../platform/native_screen_launch.dart' show whereFlutterShows;
import '../../../platform/native_screens.dart' show nativeScreenPushedProvider;
import '../../navigation/utils/open_listed_chat.dart';
import '../../navigation/widgets/drawer_shell_page.dart' show openAppSettings;
import 'native_chat_page_link.dart';
import '../widgets/chat_backend_not_ready_notice.dart';
import '../widgets/chat_header_words.dart';
import '../widgets/chat_reading_direction.dart';
import '../widgets/chat_send_refusal_notice.dart';
import '../widgets/earlier_messages_question.dart';
import '../widgets/shared_link_notice.dart';
import '../widgets/unlisted_chat_navigation.dart';
import '../widgets/hermes_files_refused_notice.dart';
import '../widgets/hermes_turn_refused_notice.dart';
import '../widgets/not_sent_notice.dart';
import '../services/once_stored.dart';
import '../widgets/chat_branch_actions.dart';
import '../widgets/chat_export_sheet.dart';
import '../widgets/model_selector_sheet.dart';
import '../widgets/openwebui_chat_settings_sheet.dart';
import '../widgets/modern_chat_input.dart';
import '../widgets/chat_send_flight.dart';
import '../widgets/context_compaction_line.dart';
import '../widgets/server_written_rows.dart';
import '../widgets/user_message_bubble.dart';
import '../widgets/assistant_message_widget.dart' as assistant;
import '../widgets/new_chat_folder_menu.dart';
import '../widgets/composer_notice_area.dart';
import '../widgets/context_attachment_widget.dart';
import '../widgets/server_file_picker_sheet.dart';
import '../services/clipboard_attachment_service.dart';
import '../services/file_attachment_service.dart';
import '../services/lost_photo_pick.dart';

import 'package:conduit_core/features/chat/composer/attach_owner.dart';
import 'package:conduit_core/features/navigation/providers/handed_back_chat.dart'
    show resolveNativeHandedChat;
import 'package:conduit_core/services/share_staging_cleanup.dart'
    show cleanupTerminalAttachmentFile;

import 'package:conduit_core/features/chat/services/chat_draft_queue.dart'
    show chatDraftQueueProvider;
import 'package:conduit_core/features/chat/services/chat_message_actions.dart';
import 'package:conduit_core/features/chat/services/chat_send_route.dart';
import 'package:conduit_core/features/chat/services/historical_message_regeneration.dart';

import '../voice_mode/chat_voice_mode_controller.dart';
import '../voice_mode/chat_voice_mode_overlay.dart';
import '../voice_mode/voice_mode_error_text.dart';
import '../voice_call/presentation/voice_call_launcher.dart';
import '../voice_call/presentation/voice_call_not_started.dart';
import '../../../core/services/media_upload_controller.dart';


import '../../release_notes/widgets/release_notes_banner.dart';

import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/openwebui_chat_prompt.dart';

import 'package:conduit_core/features/chat/providers/context_attachments_provider.dart';

import '../../../shared/utils/adaptive_glass.dart';
import '../../../shared/widgets/themed_dialogs.dart';
import '../../../shared/widgets/themed_sheets.dart';
import '../../../shared/widgets/measure_size.dart';
import '../../../shared/widgets/page_touches.dart'
    show PageOpenedNotification, PagePartNotification;
import '../../../shared/widgets/server_version_warning_card.dart';
import '../../../shared/widgets/adaptive_toolbar_components.dart';
import '../../../shared/widgets/chrome_gradient_fade.dart';
import '../../../shared/widgets/markdown/markdown_loading_skeleton.dart';
import '../../../shared/utils/chat_action_notices.dart';
import '../../../shared/utils/chat_title_text.dart';
import '../../../shared/utils/conversation_context_menu.dart';
import '../../../shared/utils/ui_utils.dart';

import 'package:conduit_core/features/chat/views/chat_bottom_anchor_controller.dart';
import 'package:conduit_core/features/chat/views/chat_page_rules.dart';
import 'package:conduit_core/features/chat/views/chat_timeline_render_model.dart';
import 'package:conduit_core/features/chat/views/chat_turn_render_state.dart';
import 'package:conduit_core/features/hermes/providers/hermes_thoughts_shown.dart';
import 'package:conduit_core/features/hermes/services/hermes_answer_text.dart'
    show withThoughts, withWordsAlone;
import 'package:conduit_core/features/chat/views/transcript_actions.dart';
import 'package:conduit_core/features/chat/read_aloud/text_to_speech_controller.dart'
    show
        readAloudTextOfMessages,
        shownAnswerWriter,
        textToSpeechControllerProvider;
import 'package:conduit_core/features/chat/views/transcript_rows.dart';
import 'package:conduit_core/features/chat/views/transcript_time_lines.dart';

import '../widgets/reads_finished_answers.dart';
import '../widgets/streaming_turn_footer.dart';
import '../widgets/openwebui_prompt_overlay.dart';
import '../widgets/openwebui_task_list.dart';
import '../widgets/chat_row_layout_metadata.dart';
import 'hermes_transcript_refresh.dart';
import 'kept_places.dart';
import 'shown_turns.dart';
import '../widgets/answer_words.dart' show AnswerNotification;
import '../widgets/chat_timeline_row.dart';
import '../widgets/chat_timeline_viewport.dart';
import '../widgets/transcript_time_line.dart';
import '../widgets/chat_scroll_to_latest_button.dart';
import '../widgets/docked_by_itself.dart';
import '../../../platform/frame_profiler.dart';
import 'package:conduit/shared/services/navigation_service.dart';

export 'package:conduit_core/features/chat/composer/composer_placeholder.dart'
    show kChatComposerPlaceholderMaxNameLength;

part 'chat_page_more_menu.dart';

@visibleForTesting
bool? chatResizeToAvoidBottomInset({
  required bool isAndroid,
  required bool isIOSAppOnMac,
}) => isAndroid || isIOSAppOnMac ? false : null;

/// Keeps the assistant row's element ancestry identical while it moves from
/// the live-tail slot into stable history. This matters for generated images:
/// remounting them briefly replaces the decoded image with its loading extent,
/// which fights the follow-up prompt's scroll anchor.
@visibleForTesting
Widget debugBuildAssistantTimelineSlotForTesting({
  required Widget assistantRow,
}) {
  return assistantRow;
}

Widget _buildArchivedAssistantPlaceholder({Key? key}) =>
    SizedBox.shrink(key: key);

@visibleForTesting
Widget debugBuildArchivedAssistantPlaceholderForTesting({Key? key}) =>
    _buildArchivedAssistantPlaceholder(key: key);

class _ChatToolbarActionDescriptor {
  const _ChatToolbarActionDescriptor({
    required this.id,
    required this.widget,
    required this.nativeAction,
    this.icon,
  });

  /// Stable identity of the action, so the bar's grouped actions fade only
  /// the ones that change.
  final String id;
  final Widget widget;
  final ConduitNativeToolbarAction nativeAction;
  final IconData? icon;

  ConduitToolbarClusterItem get clusterItem => ConduitToolbarClusterItem(
    id: id,
    action: nativeAction,
    fallbackIcon: icon,
  );
}

/// How long a new chat's bar actions wait, after its first send, for the
/// conversation to exist before showing a chat's actions anyway.
const Duration kChatHeaderNewChatActionsHold = Duration(milliseconds: 1200);

/// Whether the header keeps a new chat's actions (the Temporary Chat toggle)
/// for now: the first message is on its way but the conversation it creates
/// does not exist yet, or exists only as the local placeholder the server's
/// chat will replace.
///
/// Its bar actions depend on that conversation (More needs it), so without
/// the hold the trailing glass stepped through every state in between:
/// toggle, toggle and New Chat, New Chat alone, then New Chat and More.
/// Holding lets them change once, to their final set. [holdExpired] ends the
/// hold should the conversation take unusually long (offline, say).
@visibleForTesting
bool chatHeaderHoldsNewChatActions({
  required bool hasMessages,
  required bool hasSettledConversation,
  required bool holdExpired,
}) => hasMessages && !hasSettledConversation && !holdExpired;

@visibleForTesting
Widget debugBuildChatEmptyStateViewportForTesting({
  required EdgeInsetsGeometry padding,
  required List<Widget> children,
}) => _ScrollableCenteredEmptyState(padding: padding, children: children);

class _ScrollableCenteredEmptyState extends StatelessWidget {
  const _ScrollableCenteredEmptyState({
    required this.padding,
    required this.children,
  });

  final EdgeInsetsGeometry padding;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final resolvedPadding = padding.resolve(Directionality.of(context));
        return SingleChildScrollView(
          key: const ValueKey('chat-empty-state-scroll-view'),
          padding: resolvedPadding,
          child: ConstrainedBox(
            constraints: BoxConstraints(
              minHeight: math.max(
                0,
                constraints.maxHeight - resolvedPadding.vertical,
              ),
            ),
            child: Column(
              mainAxisAlignment: MainAxisAlignment.center,
              crossAxisAlignment: CrossAxisAlignment.center,
              mainAxisSize: MainAxisSize.min,
              children: children,
            ),
          ),
        );
      },
    );
  }
}

// A 120 px streaming cache extent evicted rows almost immediately when
// scrolling up mid-stream; remounting a settled row runs a synchronous
// markdown compile, so the small extent bought hitches, not savings. Now that
// remounts resolve from the prepared/compiled/extent caches (O(1) for
// anything seen this session), a larger extent inflates rows further
// off-screen instead of inside the visible fling.
const double _chatMessageScrollCachePixels = 1200.0;

const double _kScrollToLatestButtonSize = 40.0;

@visibleForTesting
bool shouldShowChatModelDropdown({
  required Model? selectedModel,
  required bool isHermesOnly,
  bool isHermesBot = false,
}) {
  return !isHermesBot &&
      (selectedModel == null || !isHermesModel(selectedModel) || !isHermesOnly);
}

@visibleForTesting
String? chatHermesBotTitle(Conversation? conversation) {
  return chatHermesBotPresentation(conversation)?.title;
}

@visibleForTesting
Widget debugBuildHermesBotToolbarTitleForTesting({
  required HermesBotChatPresentation bot,
  required double maxWidth,
  bool active = false,
}) => _HermesBotToolbarTitle(bot: bot, maxWidth: maxWidth, active: active);

class _HermesBotToolbarTitle extends StatelessWidget {
  const _HermesBotToolbarTitle({
    required this.bot,
    required this.maxWidth,
    required this.active,
  });

  final HermesBotChatPresentation bot;
  final double maxWidth;
  final bool active;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      label: bot.title,
      header: true,
      excludeSemantics: true,
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: maxWidth),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            HermesBotAvatar(
              key: const ValueKey('hermes-bot-toolbar-avatar'),
              size: 28,
              label: bot.title,
              imageUrl: bot.avatar,
              shape: bot.shape,
              color: bot.color,
              imageKind: bot.imageKind,
              active: active,
            ),
            const SizedBox(width: Spacing.sm),
            Flexible(
              child: Text(
                bot.title,
                key: const ValueKey('hermes-bot-toolbar-title'),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: conduitAdaptiveToolbarLeadingTitleTextStyle(context)
                    .copyWith(fontWeight: FontWeight.w600),
              ),
            ),
            if (active) ...[
              const SizedBox(width: Spacing.sm),
              const _HermesBotActivityDot(),
            ],
          ],
        ),
      ),
    );
  }
}

class _HermesBotActivityDot extends StatefulWidget {
  const _HermesBotActivityDot();

  @override
  State<_HermesBotActivityDot> createState() => _HermesBotActivityDotState();
}

class _HermesBotActivityDotState extends State<_HermesBotActivityDot>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: AnimationDuration.slow,
  );
  late final Animation<double> _opacity = Tween<double>(begin: 1, end: 0.35)
      .animate(
        CurvedAnimation(parent: _controller, curve: AnimationCurves.easeInOut),
      );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (context.reduceMotion) {
      _controller
        ..stop()
        ..value = 0;
    } else if (!_controller.isAnimating) {
      _controller.repeat(reverse: true);
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return FadeTransition(
      opacity: _opacity,
      child: DecoratedBox(
        key: const ValueKey('hermes-bot-activity-dot'),
        decoration: BoxDecoration(
          color: context.conduitTheme.accentGraphic,
          shape: BoxShape.circle,
        ),
        child: const SizedBox.square(dimension: 6),
      ),
    );
  }
}

@visibleForTesting
List<String>? chatLocalFilePickerExtensions(
  Model? selectedModel, {
  bool desktopHermes = false,
  bool hermesResponsesFiles = false,
}) => localFilePickerExtensionsForModel(
  selectedModel,
  desktopHermes: desktopHermes,
  hermesResponsesFiles: hermesResponsesFiles,
);

/// Refreshes only an unchanged OpenWebUI-owned active conversation.
///
/// Native Hermes and direct-local shells can legally share a raw id with a
/// server row. They must never be replaced by a colliding OpenWebUI response.
@visibleForTesting
Future<void> refreshActiveOpenWebUiConversation(dynamic ref) async {
  final api = ref.read(apiServiceProvider) as ApiService?;
  final active = ref.read(activeConversationProvider) as Conversation?;
  if (api == null ||
      active == null ||
      isSharedLinkChatId(active.id) ||
      !conversationUsesOpenWebUiStorage(active)) {
    return;
  }

  final full = await api.getConversation(active.id);
  final currentApi = ref.read(apiServiceProvider) as ApiService?;
  final current = ref.read(activeConversationProvider) as Conversation?;
  if (!identical(currentApi, api) ||
      !identical(current, active) ||
      current == null ||
      !conversationUsesOpenWebUiStorage(current) ||
      full.id != active.id) {
    return;
  }
  ref
      .read(activeConversationProvider.notifier)
      .set(withChatStorageProvenance(full, ChatStorageKind.openWebUi));
}

class _PinToTopState {
  const _PinToTopState._({
    required this.isActive,
    required this.isAutoFollowing,
    this.userMessageId,
    this.streamingMessageId,
  });

  const _PinToTopState.inactive()
    : this._(isActive: false, isAutoFollowing: false);

  const _PinToTopState.active({
    required String userMessageId,
    required String streamingMessageId,
  }) : this._(
         isActive: true,
         isAutoFollowing: true,
         userMessageId: userMessageId,
         streamingMessageId: streamingMessageId,
       );

  final bool isActive;
  final bool isAutoFollowing;
  final String? userMessageId;
  final String? streamingMessageId;

  _PinToTopState cancelAutomaticFollow() {
    if (!isActive || !isAutoFollowing) return this;
    return _PinToTopState._(
      isActive: true,
      isAutoFollowing: false,
      userMessageId: userMessageId,
      streamingMessageId: streamingMessageId,
    );
  }
}

class ChatPage extends ConsumerStatefulWidget {
  const ChatPage({super.key});

  @override
  ConsumerState<ChatPage> createState() => _ChatPageState();
}

class _ChatPageState extends ConsumerState<ChatPage> {
  static const double _scrollButtonShowThreshold = 48.0;
  static const double _scrollButtonHideThreshold = 12.0;
  static const int _pinScrollMaxAttempts = 12;
  static const double _scrollCorrectionEpsilon = 1.0;
  static const double _pinnedMeasurementEpsilon = 0.5;
  static const Duration _pinTransitionDuration = Duration(milliseconds: 220);

  final ChatTimelineViewportController _timelineViewportController =
      ChatTimelineViewportController();
  late final ChatBottomAnchorController _bottomAnchorController =
      ChatBottomAnchorController(
        showThreshold: _scrollButtonShowThreshold,
        hideThreshold: _scrollButtonHideThreshold,
      );
  bool _showScrollToBottom = false;

  /// Whether the transcript has scrolled under the header, so the header
  /// names the chat above its model.
  final ValueNotifier<bool> _headerShowsTitle = ValueNotifier<bool>(false);

  /// Ends the hold that keeps a new chat's bar actions while its first send
  /// creates the conversation (see [chatHeaderHoldsNewChatActions]).
  Timer? _newChatActionsHoldTimer;
  bool _newChatActionsHoldExpired = false;

  bool _scrollToBottomVisibilitySyncScheduled = false;
  bool _scrollToBottomPrewarmPending = false;
  bool _isDeactivated = false;
  double _inputHeight = 0;
  double _dockedHeight = 0;
  late final _docked = DockedHeights(
    onChanged: () {
      if (mounted) _handleComposerHeightChange(_inputHeight);
    },
  );
  final _voiceOverlayKey = GlobalKey();
  final _sendFlight = ChatPageSendFlight();
  bool _didStartupFocus = false; // one-time auto-focus on startup
  String? _lastConversationId;
  int _conversationOwnerGeneration = 0;

  final _turns = ShownTurns();
  // The conversation a transcript drag started in.
  int _dragOwnerGeneration = 0;
  int? _timelineHistoryIndexDesyncLogGeneration;
  int? _timelineTailMetadataDesyncLogGeneration;
  OpenWebUiOwner _savedScrollAnchorsOwner = (user: null, account: null);
  final _savedPlaces = KeptPlaces();
  final MarkdownPrewarmThrottle _markdownPrewarmThrottle =
      MarkdownPrewarmThrottle();
  String? _lastMarkdownPrewarmSignature;
  bool _hasPrewarmedAttachedViewport = false;
  Set<String> _lastVisibleMessageIds = const <String>{};
  String? _activeScrollProfileTaskKey;
  // Pin-to-top: scroll user message to top of viewport when sending
  _PinToTopState _pinToTopState = const _PinToTopState.inactive();
  double _pinToTopEndSpaceExtent = 0;
  bool _pinGeometryReady = false;
  bool _pinShouldSettleImmediately = false;
  bool _pinToTopPositionSettled = false;
  bool _pinPrepositionAttempted = false;
  int? _pinLifecycleReconciliationGeneration;
  int _pinPositionGeneration = 0;
  ChatTimelineScrollMode _timelineScrollMode =
      ChatTimelineScrollMode.followingLatest;
  final _stableLayoutCache = _ChatListStableLayoutCache();
  // Identity-stable render model and rowBuilder. The shell
  // rebuilds far more often than the transcript changes (drag setState,
  // keyboard insets, pin transitions); keeping these identities stable lets
  // the viewport's sliver delegate skip rebuilding every mounted row, and lets
  // the stable-layout cache hit its identity fast path.
  List<ChatMessage>? _timelineModelSource;
  int _timelineModelGeneration = -1;
  ChatTimelineRenderModel? _timelineModelMemo;
  ChatTimelineRenderModel? _rowBuilderTimeline;
  _ChatListStableLayoutMetadata? _rowBuilderLayout;
  bool _rowBuilderSuppressHaptics = false;
  ChatTimelineRowBuilder? _rowBuilderMemo;
  List<Object?> _rowRebuildKeysMemo = const <Object?>[];
  String? _cachedGreetingName;
  // Whose name [_cachedGreetingName] is: it never greets another account.
  Object? _greetingAccount;
  bool _greetingReady = false;
  ProviderSubscription<ScreenRequest?>? _screenRequestSub;
  ProviderSubscription<bool>? _conversationLoadingSub;
  ProviderSubscription<bool>? _reviewerModeSub;
  ProviderSubscription<Conversation?>? _conversationIdSub;
  // Each page has its own view, so a page leaving never takes back the chat
  // of the page that replaced it.
  static int _shownChatViews = 0;
  final String _shownChatView = 'chatPage/${_shownChatViews++}';
  late final ShownChats _shownChats;
  // The app's providers, for the read once the page is gone: `ref` is
  // unusable by then.
  late final ProviderContainer _providers;
  StreamSubscription<AppLifecyclePhase>? _appLifecycleSub;
  bool _appResumed = true;
  bool _pageVisible = false;
  // A native screen pushed over this page hides the chat, although the app
  // stays in front and the page keeps drawing.
  late final ValueListenable<bool> _nativeScreenPushed;

  /// The native chat page over this one, in a build with native screens.
  NativeChatPageLink? _nativePage;

  /// The top bar's buttons as this build's bar works them out, for the
  /// native page's bar.
  ({ChatBarActions actions, bool temporaryEnabled})? _nativeBar;
  ProviderSubscription<Object>? _authEpochSub;
  ProviderSubscription<ApiService?>? _apiOwnerSub;
  ProviderSubscription<AppDatabase?>? _databaseOwnerSub;
  ProviderSubscription<AsyncValue<HermesTranscriptChange>>?
  _hermesTranscriptSub;
  ProviderSubscription<bool>? _hermesStreamingSub;
  late final OpenWebUiLivePromptNotifier _livePromptNotifier;
  String? _pendingHermesTranscriptRefresh;
  int _hermesTranscriptRefreshGeneration = 0;
  bool _viewportOwnerChangeScheduled = false;
  bool? _lastProfiledMessageCacheStreamingState;
  bool _explicitLatestNavigationInFlight = false;
  int _explicitLatestNavigationGeneration = 0;
  ChatScrollAnchor? _initialScrollAnchor;
  final _keptPlace = KeptPlace();
  final ChatMessageSendAdmissionGuard _messageSendAdmission =
      ChatMessageSendAdmissionGuard();
  bool _screenRequestScheduled = false;
  // A page summary waits until the page has chosen its first model, or it
  // would be sent on whichever model happens to be listed first.
  bool _initialModelChosen = false;
  bool _screenRequestInFlight = false;
  ({Object? draft, ChatSendPlaceholderHandle handle})? _firstSend;

  bool get _wantsPinToTop => _pinToTopState.isActive;
  bool get _shouldAutoFollowPinnedTurn =>
      _pinToTopState.isActive && _pinToTopState.isAutoFollowing;
  String? get _pinnedUserMessageId =>
      _currentMessageId(_pinToTopState.userMessageId);

  /// The pinned reply, by the id it has now: a LibreChat turn swaps the ids
  /// minted here for the server's while it runs.
  String? get _pinnedStreamingMessageId =>
      _currentMessageId(_pinToTopState.streamingMessageId);

  String? _currentMessageId(String? id) => id == null
      ? null
      : ref.read(chatMessagesProvider.notifier).currentMessageId(id);

  /// The id the list keeps message [id]'s place under: a new id from the
  /// server must not build its row anew.
  String _rowId(String id) =>
      ref.read(chatMessagesProvider.notifier).shownIds.first(id);

  bool get _isUserInteractingWithScroll =>
      _bottomAnchorController.isUserInteractingWithScroll;
  set _isUserInteractingWithScroll(bool value) {
    _bottomAnchorController.isUserInteractingWithScroll = value;
    _syncLayoutBottomAnchor();
  }

  bool get _isAnchoredToBottom => _bottomAnchorController.isAnchoredToBottom;
  set _isAnchoredToBottom(bool value) {
    _bottomAnchorController.isAnchoredToBottom = value;
    _syncLayoutBottomAnchor();
  }

  void _invalidateChatListStableLayoutMetadata() {
    _stableLayoutCache.invalidate();
  }

  _ChatListStableLayoutMetadata _resolveChatListStableLayoutMetadata({
    required List<ChatMessage> messages,
    required List<Model>? models,
    required ApiService? apiService,
  }) {
    final active = ref.read(activeConversationProvider);
    final paging = ref.read(hermesTranscriptPagingProvider);
    return _stableLayoutCache.resolve(
      messages: messages,
      models: models,
      apiService: apiService,
      directModelRegistry: ref.read(directModelRegistryProvider),
      hermesBot: chatHermesBotPresentation(active),
      followsUnloadedRows:
          paging != null &&
          paging.hasOlder &&
          paging.sessionId == active?.metadata['hermesSessionId']?.toString(),
    );
  }

  void _syncLayoutBottomAnchor() {
    if (_shouldFollowStreamingGrowth) {
      _timelineViewportController.requestLayoutMaintenance();
    }
  }

  bool get _shouldFollowStreamingGrowth => debugShouldFollowStreamingForTesting(
    hasRunningTurn: _hasActiveStreamingAssistant(
      ref.read(chatMessagesProvider),
    ),
    isAnchoredToBottom: _isAnchoredToBottom,
    isUserInteracting: _isUserInteractingWithScroll,
    isExplicitNavigationInFlight: _explicitLatestNavigationInFlight,
    wantsPinToTop: _wantsPinToTop,
    followLatestRequested:
        _timelineScrollMode == ChatTimelineScrollMode.followingLatest,
    pinnedEndSpaceExhausted:
        _pinToTopEndSpaceExtent <= _pinnedMeasurementEpsilon,
  );

  void _handleViewportMetricsChanged(ChatTimelineViewportMetrics metrics) {
    if (!mounted || _isDeactivated) return;
    _headerShowsTitle.value = chatHeaderShowsTitle(
      scrolledFromTop: metrics.pixels - metrics.minScrollExtent,
      currentlyShowing: _headerShowsTitle.value,
      contentOverflowsViewport: metrics.hasRealContentOverflow,
    );
    if (_isUserInteractingWithScroll &&
        metrics.distanceFromLatest > _scrollButtonHideThreshold) {
      _bottomAnchorController.detachByUser();
    }
    final below = metrics.distanceFromLatest;
    final atEnd = !metrics.hasRealContentOverflow || below <= _wayToEnd;
    if (_timelineScrollMode == ChatTimelineScrollMode.freeScrolling &&
        !_wantsPinToTop &&
        _keptPlace.shows(_timelineViewportController, atEnd: atEnd) &&
        below <= _scrollButtonHideThreshold) {
      _resumeLatestPresentation();
    }
    final visibleMessageIds = metrics.visibleMessageIds.toSet();
    final shouldPrewarm =
        visibleMessageIds.isNotEmpty &&
        (!_hasPrewarmedAttachedViewport ||
            _visibleMessageIdsGained(
              previous: _lastVisibleMessageIds,
              current: visibleMessageIds,
            ));
    _lastVisibleMessageIds = visibleMessageIds;
    if (shouldPrewarm) _hasPrewarmedAttachedViewport = true;
    _scheduleScrollToBottomVisibilitySync(prewarm: shouldPrewarm);
  }

  void _cancelExplicitLatestNavigation() {
    _explicitLatestNavigationGeneration += 1;
    _explicitLatestNavigationInFlight = false;
  }

  bool validateFileSize(int fileSize, int maxSizeMB) {
    return fileSize <= (maxSizeMB * 1024 * 1024);
  }

  void startNewChat() {
    _attachGenerations.newChat();
    resetHermesForNewChat(ref);
    resetDirectRunsForNewChat(ref);
    clearSelectedFiltersForConversationBoundary(ref);

    // Clear current conversation
    ref.read(chatMessagesProvider.notifier).clearMessages();
    ref.read(activeConversationProvider.notifier).clear();
    // Before the list is moved below: it remembers where the chat was left.
    _handleConversationChanged(null);

    // Clear any pending folder selection
    ref.read(pendingFolderIdProvider.notifier).clear();

    // A new chat starts without settings picked for the previous draft.
    ref.read(pendingOpenWebUiChatSettingsProvider.notifier).replace(const {});

    // Reset to default model for new conversations (fixes #296)
    unawaited(restoreNewChatModel(ref));

    if (_timelineViewportController.hasClients) {
      _timelineViewportController.jumpToLatest();
    }
    _cancelPendingViewportNavigation();
    _clearPinToTopAnchor();
    _invalidateChatListStableLayoutMetadata();
    _isAnchoredToBottom = true;

    // Reset temporary chat state based on user preference
    ref.read(temporaryChatEnabledProvider.notifier).startNewChat();
  }

  bool _isSavingTemporary = false;

  /// Whether Save Chat can be pressed: not while an answer is on its way, which
  /// is not all there yet. Asked as the page builds.
  bool get _temporarySavable =>
      !_isSavingTemporary &&
      !_messageSendAdmission.isHeld &&
      !ref.watch(isChatStreamingProvider);

  /// Persists a temporary chat to the server, transitioning it
  /// into a permanent conversation (conduit_core's saveTemporaryChat).
  Future<void> _saveTemporaryChat() async {
    if (_isSavingTemporary) return;
    if (_messageSendAdmission.isHeld || ref.read(isChatStreamingProvider)) {
      return;
    }
    if (ref.read(activeConversationProvider) == null ||
        ref.read(apiServiceProvider) == null) {
      return;
    }
    final sourceConversationGeneration = _conversationOwnerGeneration;
    final sourceId = conversationScopedId(ref.read(activeConversationProvider)!);
    final ended = startChatSave(context, sourceId);
    if (ended == null) return;
    setState(() {
      _isSavingTemporary = true;
    });
    try {
      // Not `ref`: the chat is saved also when this page is gone by then.
      final outcome = await saveTemporaryChat(
        _providers,
        isCurrentOwner: () =>
            mounted &&
            _conversationOwnerGeneration == sourceConversationGeneration,
      ).whenComplete(ended);
      if (!mounted) return;
      switch (outcome) {
        case TemporaryChatSaveOutcome.saved:
        case TemporaryChatSaveOutcome.savedAside:
          if (ref.read(activeConversationProvider) case final saved?
              when outcome == TemporaryChatSaveOutcome.saved) {
            ref
                .read(screenRequestProvider)
                ?.chatMoved(from: sourceId, to: conversationScopedId(saved));
          }
          AdaptiveSnackBar.show(
            context,
            message: AppLocalizations.of(context)!.chatSaved,
            type: AdaptiveSnackBarType.success,
          );
        case TemporaryChatSaveOutcome.failed:
          AdaptiveSnackBar.show(
            context,
            message: AppLocalizations.of(context)!.chatSaveFailed,
            type: AdaptiveSnackBarType.error,
          );
        case TemporaryChatSaveOutcome.skipped:
          break;
      }
    } finally {
      if (mounted) {
        setState(() {
          _isSavingTemporary = false;
        });
        _scheduleScreenRequest();
      } else {
        _isSavingTemporary = false;
      }
    }
  }

  Future<void> _checkAndAutoSelectModel() async {
    // Check if a model is already selected
    final selectedModel = ref.read(selectedModelProvider);
    if (selectedModel != null) {
      DebugLogger.log(
        'selected',
        scope: 'chat/model',
        data: {'name': selectedModel.name},
      );
      return;
    }

    // Use shared restore logic which handles settings priority and fallbacks
    await restoreNewChatModel(ref);
  }

  Future<void> _checkAndLoadDemoConversation() async {
    if (!context.mounted) return;
    final isReviewerMode = ref.read(reviewerModeProvider);
    if (!isReviewerMode) return;

    // Check if there's already an active conversation
    if (!context.mounted) return;
    final activeConversation = ref.read(activeConversationProvider);
    if (activeConversation != null) {
      DebugLogger.log(
        'active',
        scope: 'chat/demo',
        data: {'title': activeConversation.title},
      );
      return;
    }

    // Force refresh conversations provider to ensure we get the demo conversations
    if (!mounted) return;
    refreshConversationsCache(ref);

    // Try to load demo conversation
    for (int i = 0; i < 10; i++) {
      if (!mounted) return;
      final conversationsAsync = ref.read(conversationsProvider);

      if (conversationsAsync.hasValue && conversationsAsync.value!.isNotEmpty) {
        // Find and load the welcome conversation
        final welcomeConv = conversationsAsync.value!.firstWhere(
          (conv) => conv.id == 'demo-conv-1',
          orElse: () => conversationsAsync.value!.first,
        );

        if (!mounted) return;
        ref.read(activeConversationProvider.notifier).set(welcomeConv);
        DebugLogger.log('Auto-loaded demo conversation', scope: 'chat/page');
        return;
      }

      // If conversations are still loading, wait a bit and retry
      if (conversationsAsync.isLoading || i == 0) {
        await Future.delayed(const Duration(milliseconds: 200));
        if (!mounted) return;
        continue;
      }

      // If there was an error or no conversations, break
      break;
    }

    DebugLogger.log(
      'Failed to auto-load demo conversation',
      scope: 'chat/page',
    );
  }

  @override
  void initState() {
    super.initState();
    _livePromptNotifier = ref.read(openWebUiLivePromptProvider.notifier);
    _shownChats = ref.read(shownChatsProvider.notifier);
    if (kNativeScreensBuilt) {
      _nativePage = NativeChatPageLink(
        handOffs: _nativeChatPageHandOffs,
        onCoveredChanged: () {
          if (mounted) setState(() {});
        },
      );
    }
    _providers = ProviderScope.containerOf(context, listen: false);
    final appLifecycle = ref.read(appLifecycleProvider);
    _appResumed = _isResumed(appLifecycle.current);
    _appLifecycleSub = appLifecycle.changes.listen((phase) {
      _appResumed = _isResumed(phase);
      _reportShownChat();
    });
    _nativeScreenPushed = ref.read(nativeScreenPushedProvider)
      ..addListener(_reportShownChat);

    _screenRequestSub = ref.listenManual(
      screenRequestProvider,
      (_, _) => _scheduleScreenRequest(),
    );
    _conversationLoadingSub = ref.listenManual(isLoadingConversationProvider, (
      _,
      isLoading,
    ) {
      if (!isLoading) _scheduleScreenRequest();
    });
    _reviewerModeSub = ref.listenManual(reviewerModeProvider, (_, next) {
      if (!next || ref.read(selectedModelProvider) != null) return;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _checkAndAutoSelectModel();
      });
    });
    String? idOf(Conversation? chat) =>
        chat == null ? null : conversationScopedId(chat);
    _savedPlaces.shown = ref.read(activeConversationProvider);
    _attachModelSub = ref.listenManual(
      selectedModelProvider.select((model) => model?.id),
      (_, _) => _observeAttachOwner(),
      fireImmediately: true,
    );
    _conversationIdSub = ref.listenManual(activeConversationProvider, (old, _) {
      final id = idOf(ref.read(activeConversationProvider));
      if (id != idOf(old)) {
        _observeAttachOwner();
        _handleConversationChanged(id);
        _reportShownChat();
      }
      // This can change the chat again before the one shown until now is left.
      final now = ref.read(activeConversationProvider);
      if (idOf(now) == _lastConversationId) _savedPlaces.shown = now;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _handleConversationChanged(idOf(ref.read(activeConversationProvider)));
    });
    _authEpochSub = ref.listenManual(openWebUiAuthSessionEpochProvider, (
      previous,
      next,
    ) {
      // A live prompt ends with the socket it came over, which an account
      // change replaces (`OpenWebUiLivePromptNotifier`).
      if (!identical(previous, next)) _scheduleViewportOwnerChanged();
    });
    _apiOwnerSub = ref.listenManual(apiServiceProvider, (previous, next) {
      if (!identical(previous, next)) _scheduleViewportOwnerChanged();
    });
    _databaseOwnerSub = ref.listenManual(appDatabaseProvider, (previous, next) {
      if (!identical(previous, next)) _scheduleViewportOwnerChanged();
    });
    _hermesTranscriptSub = ref.listenManual(
      hermesDesktopTranscriptChangesProvider,
      (_, next) => next.whenData(
        (change) => unawaited(_refreshDesktopHermesTranscript(change.storedId)),
      ),
    );
    // A message that waited in Hermes's queue goes where a sent one does, but for a
    // reader who is elsewhere in the chat.
    ref.listenManual(hermesTurnBegunHereProvider, (_, begun) {
      final away = _timelineScrollMode == ChatTimelineScrollMode.freeScrolling;
      if (begun == null || away && !_keptPlace.isEnd) return;
      _activatePinToTopAnchor(
        begun.questionId,
        begun.answerId,
        settleImmediately: false,
      );
    });
    ref.listenManual(hermesStopsRefusedProvider, (_, _) {
      if (!mounted) return;
      AdaptiveSnackBar.show(
        context,
        message: AppLocalizations.of(context)!.chatStopResponseFailed,
        type: AdaptiveSnackBarType.error,
      );
    });
    _hermesStreamingSub = ref.listenManual(isChatStreamingProvider, (
      wasStreaming,
      isStreaming,
    ) {
      if (isStreaming || wasStreaming != true) return;
      final storedId = _pendingHermesTranscriptRefresh;
      _pendingHermesTranscriptRefresh = null;
      if (storedId != null) {
        unawaited(_refreshDesktopHermesTranscript(storedId));
      }
    });

    // Initialize chat page components
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted) return;

      // First, ensure a model is selected
      try {
        await _checkAndAutoSelectModel();
      } finally {
        _initialModelChosen = true;
      }
      if (!mounted) return;

      // The assistant can store a page to summarize before this page exists,
      // on a cold start, or while it chose its model. Send it now.
      _scheduleScreenRequest();

      // Then check for demo conversation in reviewer mode
      await _checkAndLoadDemoConversation();
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // A page pushed over this one, or another sidebar section, mutes its
    // tickers. A dialog or sheet over it doesn't: the chat still shows.
    final visible = TickerMode.valuesOf(context).enabled;
    // The native chat page shows over this one only in the phone layout.
    _nativePage?.pageVisible(visible && !usesPersistentTabletSidebar(context));
    if (visible != _pageVisible) {
      _pageVisible = visible;
      // Providers can't change while the tree builds.
      scheduleMicrotask(_reportShownChat);
    }
  }

  /// Inactive counts as away: a call, the app switcher or Control Center is
  /// over the chat. No phase yet is the foreground, as the core takes it.
  static bool _isResumed(AppLifecyclePhase? phase) =>
      (phase ?? AppLifecyclePhase.resumed) == AppLifecyclePhase.resumed;

  /// Whether the page is on screen with the app in the foreground.
  bool get _onScreen =>
      _pageVisible && _appResumed && !_nativeScreenPushed.value;

  /// Tells the core which chat this page shows, so it keeps that chat read
  /// while it does: the open chat while the page is on screen and the app in
  /// the foreground, none otherwise.
  void _reportShownChat() {
    if (!mounted) return;
    final active = ref.read(activeConversationProvider);
    _shownChats.show(
      _shownChatView,
      _onScreen && active != null ? conversationScopedId(active) : null,
    );
  }

  @override
  void dispose() {
    // Leaving the chat on screen reads it, as leaving it for another chat
    // does; one left off screen keeps what came meanwhile unread. Providers
    // can't change while the tree is torn down, and `ref` is gone here, so
    // the read and the report wait for the tree to settle, through what
    // initState kept.
    final left = _onScreen ? _lastConversationId : null;
    if (left != null) {
      scheduleMicrotask(() => markConversationRead(_providers, left));
    }
    _appLifecycleSub?.cancel();
    _nativeScreenPushed.removeListener(_reportShownChat);
    scheduleMicrotask(() => _shownChats.show(_shownChatView, null));
    _livePromptNotifier.pageClosed();
    _screenRequestSub?.close();
    _conversationLoadingSub?.close();
    _reviewerModeSub?.close();
    _conversationIdSub?.close();
    _attachModelSub?.close();
    _authEpochSub?.close();
    _apiOwnerSub?.close();
    _databaseOwnerSub?.close();
    _hermesTranscriptSub?.close();
    _hermesStreamingSub?.close();
    _hermesTranscriptRefreshGeneration++;
    _markdownPrewarmThrottle.cancel();
    _cancelExplicitLatestNavigation();
    _cancelPendingViewportNavigation();
    _endScrollProfile(reason: 'disposed');
    // A drag interrupted by page disposal never delivers onUserDragEnd;
    // release the interaction hold so background work isn't deferred until
    // the maxDeferral timeout.
    if (_isUserInteractingWithScroll) {
      InteractionActivity.instance.endInteraction();
    }
    _timelineViewportController.dispose();
    _headerShowsTitle.dispose();
    _newChatActionsHoldTimer?.cancel();
    _nativePage?.dispose();
    super.dispose();
  }

  @override
  void deactivate() {
    _isDeactivated = true;
    _cancelExplicitLatestNavigation();
    super.deactivate();
  }

  @override
  void activate() {
    super.activate();
    _isDeactivated = false;
    _timelineViewportController.requestLayoutMaintenance();
  }

  Future<void> _handleMessageSend(String text) async {
    await _sendMessage(text, sentFiles: _captureSentFiles());
  }

  /// The composer's uploaded files, taken for a send that did not take them
  /// itself. Read before the send waits on anything.
  MediaAttachmentOwnershipSnapshot _captureSentFiles() =>
      ref.read(mediaUploadControllerProvider).captureSentAttachments();

  Future<ChatSendPlaceholderHandle?> _handleDraftSend(
    String text,
    MediaAttachmentOwnershipSnapshot files,
    void Function(ChatSendPlaceholderHandle) onPrepared, {
    List<Model>? compareModels,
  }) => onceStored(
    (onStored) => _sendMessage(
      text,
      sentFiles: files,
      compareModels: compareModels,
      onShownAhead: _sendFlight.launch,
      onSendPrepared: _sendFlight.launching(onPrepared),
      onDraftCommitted: onStored,
    ),
  );

  /// Sends the composer's message to the chosen models as one comparison turn.
  Future<ChatSendPlaceholderHandle?> _handleCompareSend(
    String text,
    List<Model> models,
    MediaAttachmentOwnershipSnapshot files,
    void Function(ChatSendPlaceholderHandle) onPrepared,
  ) => _handleDraftSend(text, files, onPrepared, compareModels: models);

  Future<void> _refreshDesktopHermesTranscript(
    String storedId, {
    bool retried = false,
  }) async {
    final active = ref.read(activeConversationProvider);
    if (active == null ||
        !isNativeHermesConversation(active) ||
        active.metadata['hermesSessionId'] != storedId) {
      return;
    }
    final visibleTail = ref.read(chatMessagesProvider).lastOrNull;
    if (ref.read(isChatStreamingProvider) &&
        !isRestoredHermesDesktopRunningMessage(visibleTail)) {
      _pendingHermesTranscriptRefresh = storedId;
      return;
    }
    final service = ref.read(hermesApiServiceProvider);
    if (service is! HermesDesktopApiService) return;
    final generation = ++_hermesTranscriptRefreshGeneration;
    final shownBefore = ref.read(chatMessagesProvider);
    try {
      final page = await service.getSessionMessagesPage(storedId);
      List<HermesPendingDesktopDecision> pending;
      try {
        pending = await service.pendingDecisionsForSession(storedId);
      } catch (error) {
        DebugLogger.warning(
          'pending-decisions-refresh-failed',
          scope: 'hermes/transcript',
          data: {'errorType': error.runtimeType.toString()},
        );
        pending = const [];
      }
      if (!mounted ||
          generation != _hermesTranscriptRefreshGeneration ||
          !identical(ref.read(hermesApiServiceProvider), service) ||
          ref.read(activeConversationProvider)?.id != active.id) {
        return;
      }
      final wasShortened = [
        service.takeShortenedTranscript(storedId),
        service.takeCompactedTranscript(storedId),
      ].any((taken) => taken);
      final paging = ref.read(hermesTranscriptPagingProvider);
      final existingPaging = paging != null && paging.sessionId == storedId
          ? paging
          : null;
      final merged = mergeHermesTranscriptTailPage(
        existingRaw: existingPaging?.loadedRaw ?? const [],
        freshPage: page,
        existingHasOlder: existingPaging?.hasOlder ?? false,
        existingNextOffset: existingPaging?.nextOffset,
        existingNextCursor: existingPaging?.nextCursor,
        shortened: wasShortened,
      );
      final selected = ref.read(selectedModelProvider);
      final model = selected != null && isHermesModel(selected)
          ? selected
          : hermesSyntheticModel(name: service.config.name);
      final endpoint = HermesConfigController.connectionEndpoint(
        service.config.baseUrl,
      );
      final principal = ref
          .read(hermesConfigProvider.notifier)
          .documentTrustPrincipalId();
      final connectionIdentity = endpoint == null
          ? null
          : HermesLocalDocumentTrustStore.connectionIdentity(
              endpointIdentity: endpoint,
              principalId: principal,
            );
      final trustedKeys = connectionIdentity == null
          ? const <String>{}
          : HermesLocalDocumentTrustStore.trustedDocumentKeys(
              connectionIdentity: connectionIdentity,
              sessionId: storedId,
            );
      var messages =
          keepUnsentHermesPrompts(
            keepShownHermesMessageIds(
              hermesMessagesToChatMessages(
                merged.raw,
                modelId: model.id,
                trustedLocalDocumentKeys: trustedKeys,
                sensitiveValues: hermesSentSecrets(service),
              ),
              shownBefore,
            ),
            shownBefore,
          )..addAll(
            hermesPendingDesktopDecisionMessages(pending, modelId: model.id),
          );
      messages = restoreHermesDesktopRunningMessage(
        messages,
        sessionId: storedId,
        modelId: model.id,
        isRunning:
            service.turnStateFor(storedId) == HermesDesktopTurnState.running,
      );
      final currentMessages = ref.read(chatMessagesProvider);
      final shownChanged = !identical(currentMessages, shownBefore);
      final currentAuthoritativeCount = currentMessages
          .where(
            (message) =>
                message.metadata?['restoredDesktopDecision'] != true &&
                !isRestoredHermesDesktopRunningPlaceholder(message),
          )
          .length;
      final candidateAuthoritativeCount = messages
          .where(
            (message) =>
                message.metadata?['restoredDesktopDecision'] != true &&
                !isRestoredHermesDesktopRunningPlaceholder(message),
          )
          .length;
      final step = hermesTranscriptRefreshStep(
        shownChanged: shownChanged,
        streaming: ref.read(isChatStreamingProvider),
        retried: retried,
        shownCount: currentAuthoritativeCount,
        readCount: candidateAuthoritativeCount,
        // A read that starts past what the chat holds (more rows arrived
        // elsewhere than a page holds) is shorter because the pages between
        // it and the chat are not loaded: show it rather than keep stale
        // messages above.
        shortened: () => wasShortened || merged.gap,
      );
      switch (step) {
        case HermesTranscriptRefreshStep.keep:
        case HermesTranscriptRefreshStep.afterReply:
        case HermesTranscriptRefreshStep.retry:
          // The marks were used up by this read, and it is not the one
          // shown: the read that is compared next starts with them again.
          if (wasShortened) service.refreshShortenedTranscript(storedId);
          if (step == HermesTranscriptRefreshStep.keep) return;
          if (step == HermesTranscriptRefreshStep.afterReply) {
            _pendingHermesTranscriptRefresh = storedId;
            return;
          }
          unawaited(_refreshDesktopHermesTranscript(storedId, retried: true));
          return;
        case HermesTranscriptRefreshStep.apply:
          break;
      }
      ref
          .read(hermesTranscriptPagingProvider.notifier)
          .set(
            HermesTranscriptPagingState(
              sessionId: storedId,
              loadedRaw: merged.raw,
              hasOlder: merged.hasOlder,
              nextOffset: merged.nextOffset,
              nextCursor: merged.nextCursor,
              honoredLatest: page.honoredLatest,
              byCursor: page.byCursor,
              isLoadingOlder: existingPaging?.isLoadingOlder ?? false,
              olderRequest: existingPaging?.olderRequest,
            ),
          );
      ref.read(chatMessagesProvider.notifier).setMessages(messages);
      ref
          .read(activeConversationProvider.notifier)
          .set(
            inheritNativeHermesConversationProvenance(
              active,
              active.copyWith(messages: messages, updatedAt: DateTime.now()),
            ),
          );
    } catch (error) {
      DebugLogger.warning(
        'desktop-transcript-refresh-failed',
        scope: 'hermes/recovery',
        data: {'errorType': error.runtimeType.toString()},
      );
    }
  }

  Future<void> _loadOlderHermesMessages() async {
    final active = ref.read(activeConversationProvider);
    if (active == null || !isNativeHermesConversation(active)) return;
    final sessionId = active.metadata['hermesSessionId']?.toString();
    if (sessionId == null || sessionId.isEmpty) return;
    final paging = ref.read(hermesTranscriptPagingProvider);
    if (paging == null ||
        paging.sessionId != sessionId ||
        !paging.hasOlder ||
        paging.isLoadingOlder) {
      return;
    }
    final service = ref.read(hermesApiServiceProvider);
    if (service is! HermesDesktopApiService) return;
    // Held rather than read again: the page can leave the tree while this
    // read is pending, and the spinner belongs to the chat, not the widget.
    final pagingNotifier = ref.read(hermesTranscriptPagingProvider.notifier);
    final request = pagingNotifier.beginLoadingOlder(sessionId);
    try {
      final olderPage = await service.getSessionMessagesPage(
        sessionId,
        offset: paging.nextOffset ?? 0,
        cursor: paging.nextCursor,
        before: paging.nextCursor == null
            ? hermesOldestRowId(paging.loadedRaw)
            : null,
      );
      if (!mounted ||
          !identical(ref.read(hermesApiServiceProvider), service) ||
          ref.read(activeConversationProvider)?.id != active.id) {
        _releaseOlderLoading(
          sessionId,
          notifier: pagingNotifier,
          request: request,
        );
        return;
      }
      final latestPaging = ref.read(hermesTranscriptPagingProvider);
      // Anything that moves the window while this page is read (an undo, a
      // reset, a fresh tail) leaves the page short of where the chat now
      // starts: the next ask fetches from the moved window instead, and this
      // one stops waiting.
      if (latestPaging == null ||
          latestPaging.sessionId != sessionId ||
          !identical(latestPaging.loadedRaw, paging.loadedRaw)) {
        _releaseOlderLoading(
          sessionId,
          notifier: pagingNotifier,
          request: request,
        );
        return;
      }
      final prepended = prependHermesOlderTranscriptPage(
        latestPaging.loadedRaw,
        olderPage,
      );
      // The same page answered again: asking once more would ask the same
      // question, so the chat says the page did not come rather than offer
      // the same tap forever.
      if (hermesOlderPageStalled(
        olderPage,
        askedCursor: paging.nextCursor,
        addedRows: prepended.keptOlder.isNotEmpty,
      )) {
        _releaseOlderLoading(
          sessionId,
          notifier: pagingNotifier,
          request: request,
        );
        UiUtils.showMessage(
          context,
          AppLocalizations.of(context)!.chatShowEarlierFailed,
          isError: true,
        );
        return;
      }
      final selected = ref.read(selectedModelProvider);
      final model = selected != null && isHermesModel(selected)
          ? selected
          : hermesSyntheticModel(name: service.config.name);
      final endpoint = HermesConfigController.connectionEndpoint(
        service.config.baseUrl,
      );
      final principal = ref
          .read(hermesConfigProvider.notifier)
          .documentTrustPrincipalId();
      final connectionIdentity = endpoint == null
          ? null
          : HermesLocalDocumentTrustStore.connectionIdentity(
              endpointIdentity: endpoint,
              principalId: principal,
            );
      final trustedKeys = connectionIdentity == null
          ? const <String>{}
          : HermesLocalDocumentTrustStore.trustedDocumentKeys(
              connectionIdentity: connectionIdentity,
              sessionId: sessionId,
            );
      final currentMessages = ref.read(chatMessagesProvider);
      final List<ChatMessage> updatedMessages;
      if (prepended.reset) {
        // The reset replaces the server's rows, not what this device adds to
        // them: a decision the server still waits on stays on screen.
        updatedMessages = mergeHermesTranscriptResetPage(
          hermesMessagesToChatMessages(
            prepended.raw,
            modelId: model.id,
            trustedLocalDocumentKeys: trustedKeys,
            sensitiveValues: hermesSentSecrets(service),
          ),
          currentMessages,
        );
      } else {
        // Mapped as one record: an older page can end with the call whose
        // result opens the page already shown, and only a whole read pairs
        // the two.
        final mapped = keepShownHermesMessageIds(
          hermesMessagesToChatMessages(
            prepended.raw,
            modelId: model.id,
            trustedLocalDocumentKeys: trustedKeys,
            sensitiveValues: hermesSentSecrets(service),
          ),
          currentMessages,
        );
        // Mapped as one record, so a tool result on this page finds the call
        // the window ends with, but imported from this page alone: a message
        // deleted from the chat is still in the window's rows.
        final shownIds = <String>{
          for (final message in currentMessages) message.id,
        };
        final olderRowIds = <int>{
          for (final row in prepended.keptOlder) ?hermesTranscriptRowId(row),
        };
        updatedMessages = <ChatMessage>[
          for (final message in mapped)
            if (!shownIds.contains(message.id) &&
                (olderRowIds.isEmpty ||
                    hermesChatMessageRowId(message) == null ||
                    olderRowIds.contains(hermesChatMessageRowId(message))))
              message,
          ...currentMessages,
        ];
      }
      ref
          .read(hermesTranscriptPagingProvider.notifier)
          .set(
            HermesTranscriptPagingState(
              sessionId: sessionId,
              loadedRaw: prepended.raw,
              hasOlder: prepended.hasOlder,
              nextOffset: prepended.nextOffset,
              nextCursor: prepended.nextCursor,
              honoredLatest: latestPaging.honoredLatest,
              byCursor: latestPaging.byCursor,
              isLoadingOlder: false,
            ),
          );
      ref.read(chatMessagesProvider.notifier).setMessages(updatedMessages);
      // Read again: a rename can land while this page was out, and its title
      // is part of the conversation this commit writes.
      final current = ref.read(activeConversationProvider) ?? active;
      ref
          .read(activeConversationProvider.notifier)
          .set(
            inheritNativeHermesConversationProvenance(
              current,
              current.copyWith(messages: updatedMessages),
            ),
          );
    } catch (error) {
      DebugLogger.warning(
        'desktop-load-older-failed',
        scope: 'hermes/transcript',
        data: {'errorType': error.runtimeType.toString()},
      );
      _releaseOlderLoading(
        sessionId,
        notifier: pagingNotifier,
        request: request,
      );
      if (!mounted) return;
      final latestPaging = ref.read(hermesTranscriptPagingProvider);
      final stillThisWindow =
          latestPaging != null &&
          latestPaging.sessionId == sessionId &&
          identical(latestPaging.loadedRaw, paging.loadedRaw);
      if (stillThisWindow) {
        UiUtils.showMessage(
          context,
          AppLocalizations.of(context)!.chatShowEarlierFailed,
          isError: true,
        );
      }
    }
  }

  /// Ends this chat's older-page spinner. A newer request keeps its own: the
  /// window shows loading only while one is pending, so the flag belongs to
  /// the request that set it. [notifier] is the one held when the request
  /// began, so a page that has left the tree can still release it.
  void _releaseOlderLoading(
    String sessionId, {
    required HermesTranscriptPaging notifier,
    required int request,
  }) {
    notifier.clearLoadingOlder(sessionId, request: request);
  }

  Widget? _buildHermesShowEarlierHeader(BuildContext context) {
    final active = ref.watch(activeConversationProvider);
    if (active == null || !isNativeHermesConversation(active)) return null;
    final sessionId = active.metadata['hermesSessionId']?.toString();
    if (sessionId == null || sessionId.isEmpty) return null;
    final paging = ref.watch(hermesTranscriptPagingProvider);
    if (paging == null ||
        paging.sessionId != sessionId ||
        (!paging.hasOlder && !paging.isLoadingOlder)) {
      return null;
    }
    final l10n = AppLocalizations.of(context)!;
    final loading = paging.isLoadingOlder;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: Spacing.sm),
      child: Center(
        // The spinner shows in the button's place at the button's size: the
        // chat below would move if the header changed height.
        child: Stack(
          alignment: Alignment.center,
          children: [
            Visibility(
              visible: !loading,
              maintainSize: true,
              maintainAnimation: true,
              maintainState: true,
              child: AdaptiveButton(
                key: const ValueKey<String>('chat-show-earlier-button'),
                onPressed: _loadOlderHermesMessages,
                label: l10n.chatShowEarlier,
                style: AdaptiveButtonStyle.tinted,
                size: AdaptiveButtonSize.small,
              ),
            ),
            if (loading)
              const SizedBox(
                width: 20,
                height: 20,
                child: AdaptiveProgressIndicator(strokeWidth: 2),
              ),
          ],
        ),
      ),
    );
  }

  /// Sends [text], a tapped follow-up or a visualization's words, alone:
  /// what the user attached stays for their own next message. While an answer
  /// runs it waits in the queue, as a typed one does. Whether the chat took it:
  /// true as soon as it waits or its question is in the chat, since a Hermes or
  /// Direct send returns only when its turn ends.
  Future<bool> _handleFollowUpSend(String text) {
    final queue = ref.read(chatDraftQueueProvider.notifier);
    if (queue.enqueue(text, alone: true) != null) {
      sayQueuedDraftsLifetime(context, queue);
      return Future.value(true);
    }

    final taken = Completer<bool>();
    void settle(bool value) {
      if (!taken.isCompleted) taken.complete(value);
    }

    _sendMessage(
      text,
      contextAttachments: const [],
      onSendPrepared: (_) => settle(true),
    ).then(
      (outcome) => settle(outcome.dispatched),
      onError: (Object error, StackTrace stackTrace) {
        DebugLogger.error(
          'follow-up-send-failed',
          scope: 'chat/page',
          error: error,
          stackTrace: stackTrace,
        );
        settle(false);
      },
    );
    return taken.future;
  }

  Future<bool> _handleVisualizationMessage(String text) =>
      _handleFollowUpSend(text.trim());

  /// Sends a waiting screen request, into the chat it was asked in or nowhere.
  /// While the page can't send, whatever it waits for calls this again.
  void _scheduleScreenRequest() {
    final request = ref.read(screenRequestProvider);
    if (request == null || !_initialModelChosen) return;
    request.askIn(ref);
    if (!_canTakeScreenRequest || _screenRequestScheduled) return;
    _screenRequestScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      _screenRequestScheduled = false;
      if (!mounted || !_canTakeScreenRequest) return;
      final request = ref.read(screenRequestProvider);
      if (request == null) return;
      request.askIn(ref);

      _screenRequestInFlight = true;
      final unsaid =
          !request.isForOpenChat(ref, firstSend: _firstSend) ||
          (await _sendMessage(
            'Here is the content of my screen:\n\n${request.text}\n\n'
            'Can you summarize this?',
            sentFiles: _captureSentFiles(),
          )).unsaid;
      _screenRequestInFlight = false;
      if (!mounted) return;
      ref.read(screenRequestProvider.notifier).end(request);
      if (unsaid) {
        AdaptiveSnackBar.show(
          context,
          message: AppLocalizations.of(context)!.assistantScreenNotSent,
          type: AdaptiveSnackBarType.error,
        );
      }
      _scheduleScreenRequest();
    });
  }

  bool get _canTakeScreenRequest =>
      !_screenRequestInFlight &&
      debugCanSubmitChatMessageForTesting(
        isLoadingConversation: ref.read(isLoadingConversationProvider),
        isSavingTemporary: _isSavingTemporary,
        isPreparingMessageSend: _messageSendAdmission.isHeld,
      );

  void _activatePinToTopAnchor(
    String? userMessageId,
    String assistantMessageId, {
    required bool settleImmediately,
  }) {
    if (!mounted || userMessageId == null) return;

    _cancelExplicitLatestNavigation();
    _cancelPendingViewportNavigation();
    _bottomAnchorController.requestBottomAnchor();
    final generation = ++_pinPositionGeneration;
    final topInset =
        MediaQuery.paddingOf(context).top +
        conduitAdaptiveToolbarHeightOf(context) +
        Spacing.md;
    _pinToTopEndSpaceExtent = math.max(
      0,
      MediaQuery.sizeOf(context).height - topInset,
    );
    _pinGeometryReady = false;
    _pinShouldSettleImmediately = settleImmediately;
    _pinToTopPositionSettled = false;
    _pinPrepositionAttempted = false;
    _pinLifecycleReconciliationGeneration = null;
    _timelineScrollMode = ChatTimelineScrollMode.anchoringNewTurn;
    setState(() {
      _pinToTopState = _PinToTopState.active(
        userMessageId: userMessageId,
        streamingMessageId: assistantMessageId,
      );
    });
    _syncLayoutBottomAnchor();
    _scrollToUserMessage(generation: generation);
  }

  /// As one that is sent, where its chat is still open.
  void _bringToTop(String question, String answer) {
    if (!mounted || ref.read(chatMessageByIdProvider(question)) == null) return;
    _activatePinToTopAnchor(question, answer, settleImmediately: false);
  }

  void _cancelPinnedTurnAutomaticFollow() {
    _cancelExplicitLatestNavigation();
    final cancelPinPositioning = _shouldAutoFollowPinnedTurn;
    if (!cancelPinPositioning &&
        _timelineScrollMode == ChatTimelineScrollMode.freeScrolling) {
      return;
    }
    setState(() {
      _timelineScrollMode = ChatTimelineScrollMode.freeScrolling;
      if (cancelPinPositioning) {
        _pinPositionGeneration += 1;
        _pinToTopState = _pinToTopState.cancelAutomaticFollow();
        _pinShouldSettleImmediately = false;
      }
    });
    _syncLayoutBottomAnchor();
  }

  /// Sends [text] with [sentFiles], the composer's files taken for it; a send
  /// with none (a tapped follow-up) takes no file. [contextAttachments]
  /// replaces the composer's context, which it leaves in place. `unsaid`: it
  /// went nowhere, and the user wasn't told.
  Future<({bool unsaid, bool dispatched})> _sendMessage(
    String text, {
    MediaAttachmentOwnershipSnapshot? sentFiles,
    List<ChatContextAttachment>? contextAttachments,
    List<Model>? compareModels,
    void Function(String userMessageId)? onShownAhead,
    void Function(ChatSendPlaceholderHandle)? onSendPrepared,
    void Function(ChatSendPlaceholderHandle)? onDraftCommitted,
  }) async {
    final media = ref.read(mediaUploadControllerProvider);
    try {
      return await _sendMessageWithFiles(
        text,
        sentFiles: sentFiles,
        contextAttachments: contextAttachments,
        compareModels: compareModels,
        onShownAhead: onShownAhead,
        onSendPrepared: onSendPrepared,
        onDraftCommitted: onDraftCommitted,
      );
    } finally {
      if (sentFiles != null) unawaited(media.releaseSentAttachments(sentFiles));
    }
  }

  Future<({bool unsaid, bool dispatched})> _sendMessageWithFiles(
    String text, {
    required MediaAttachmentOwnershipSnapshot? sentFiles,
    List<ChatContextAttachment>? contextAttachments,
    List<Model>? compareModels,
    void Function(String userMessageId)? onShownAhead,
    void Function(ChatSendPlaceholderHandle)? onSendPrepared,
    void Function(ChatSendPlaceholderHandle)? onDraftCommitted,
  }) async {
    // Named as the send is asked for, with its files: after any wait below,
    // the message goes only to this account and chat.
    final owner = captureChatSendOwner(ref);
    if (!debugCanSubmitChatMessageForTesting(
      isLoadingConversation: ref.read(isLoadingConversationProvider),
      isSavingTemporary: _isSavingTemporary,
      isPreparingMessageSend: _messageSendAdmission.isHeld,
    )) {
      return (unsaid: true, dispatched: false);
    }
    final sendOwner = _messageSendAdmission.tryAcquire();
    if (sendOwner == null) return (unsaid: true, dispatched: false);
    if (mounted) setState(() {});
    final ahead = compareModels != null
        ? null
        : showTurnOnItsWay(
            ref,
            message: text,
            owner: owner,
            files: sentFiles?.attachments ?? const [],
            contextAttachments: contextAttachments,
          );
    if (ahead != null) {
      onShownAhead?.call(ahead.userMessageId);
      _activatePinToTopAnchor(
        ahead.userMessageId,
        ahead.assistantMessageId,
        settleImmediately: debugShouldSettlePinImmediatelyForTesting(
          transcriptWasEmpty: ref.read(chatMessagesProvider).isEmpty,
        ),
      );
    }
    late final bool? dispatched;
    try {
      // Its model and its backend are waited for before the core's send counts
      // it itself.
      dispatched = await ref
          .read(messagesOnTheirWayProvider)
          .during(
            () => _sendMessageAfterAdmission(
              text,
              owner: owner,
              sentFiles: sentFiles,
              contextAttachments: contextAttachments,
              sendOwner: sendOwner,
              compareModels: compareModels,
              ahead: ahead,
              onSendPrepared: onSendPrepared,
              onDraftCommitted: onDraftCommitted,
            ),
          );
    } finally {
      ahead?.over();
      _releaseMessageSendAdmission(sendOwner);
    }
    return (unsaid: dispatched == null, dispatched: dispatched ?? false);
  }

  /// Null: it went nowhere, and nothing was said.
  Future<bool?> _sendMessageAfterAdmission(
    String text, {
    required ChatSendOwner owner,
    required MediaAttachmentOwnershipSnapshot? sentFiles,
    required List<ChatContextAttachment>? contextAttachments,
    required Object sendOwner,
    List<Model>? compareModels,
    TurnOnItsWay? ahead,
    void Function(ChatSendPlaceholderHandle)? onSendPrepared,
    void Function(ChatSendPlaceholderHandle)? onDraftCommitted,
  }) async {
    final container = ProviderScope.containerOf(context, listen: false);
    final settlePinImmediately = debugShouldSettlePinImmediatelyForTesting(
      transcriptWasEmpty: ref.read(chatMessagesProvider).isEmpty,
    );
    dynamic selectedModel = ref.read(selectedModelProvider);

    // Resolve model on-demand if none selected yet. An open chat with a model
    // of its own has it asked for below, which waits while it is loading and
    // knows why it can't be had.
    if (selectedModel == null) {
      final model = await takeModelForSend(
        container,
        owner,
        stillSends: () =>
            mounted &&
            (contextAttachments != null || chatSendTrayIsCurrent(ref, owner)),
      );
      if (!mounted || model == ModelForSend.overtaken) return null;
      if (model != ModelForSend.taken) {
        showNoModelToSendWith(context, unread: model == ModelForSend.unread);
        return false;
      }
      selectedModel = ref.read(selectedModelProvider);
    }

    ChatSendPlaceholderHandle? pendingSend;
    void Function()? retireFiles;
    // The message is in its chat, failed: its files go out of the box with it,
    // unless only the box can send it again.
    void leaveFiles() {
      final (id, retire) = (pendingSend?.userMessageId, retireFiles);
      if (id == null || retire == null) return;
      if (!pendingSend!.backInBox) return retire();
      container.read(leftInBoxProvider).left(id, retire);
    }

    var pendingSends = const <ChatSendPlaceholderHandle>[];
    var didDispatch = false;
    EarlierMessagesYes? agreed;
    try {
      if (compareModels == null) {
        final asked = await runAskingForEarlierMessages(
          context,
          container,
          (yes) async {
            agreed = yes;
            final preparing = prepareChatTurnBackend(
              container,
              temporary: owner.temporary,
              agreed: yes,
              question: owner.question,
              model: owner.model,
            );
            if (preparing != null) await preparing;
          },
        );
        if (!asked) return false;
        if (!mounted || !chatMutationTokenStillActive(ref, owner.chat)) {
          return null;
        }
        selectedModel = turnModelNow(ref, agreed, owner.model);
      }
      // Collect uploaded file IDs (including data URLs for images)
      final attachedFiles = sentFiles?.attachments ?? const <FileUploadState>[];
      final mediaUploadController = ref.read(mediaUploadControllerProvider);
      var retiredSentFiles = false;
      void retireSentFilesOnce() {
        if (retiredSentFiles || sentFiles == null) return;
        retiredSentFiles = true;
        unawaited(
          mediaUploadController.retireAttachmentOwnership(sentFiles).catchError(
            (Object error, StackTrace stackTrace) {
              DebugLogger.error(
                'sent-attachment-cleanup-failed',
                scope: 'chat/attachment',
                error: error,
                stackTrace: stackTrace,
              );
            },
          ),
        );
      }
      retireFiles = retireSentFilesOnce;

      final uploadedFileIds = attachedFiles
          .where(
            (file) =>
                file.status == FileUploadStatus.completed &&
                file.fileId != null,
          )
          .map((file) => file.fileId!)
          .toList();

      // The tools belong to the chat, not the draft: a tapped follow-up
      // takes them too.
      final toolIds = ref.read(toolIdsInUseProvider);
      final wasOffline = !ref.read(isOnlineProvider);
      final activeChat = ref.read(activeConversationProvider);
      final routeFacts = chatSendRouteFactsFor(
        ref,
        chat: activeChat,
        model: selectedModel,
        temporary: owner.temporary,
      );
      final usesOutbox = chatSendRoute(routeFacts) == ChatSendRoute.outbox;

      var admissionConfirmed = false;
      var signalsTurnStart = false;

      // Durable send: persists rows + outbox op in one tx (survives a
      // force-quit) and drives streaming via the requestCompletion op.
      if (compareModels != null) {
        // One admission for every model: the answers are siblings of the same
        // user message, so the first one anchors the turn's position.
        late final ChatSendPlaceholderHandle compared;
        final handles = await durableCompareSend(
          ref,
          text,
          uploadedFileIds.isNotEmpty ? uploadedFileIds : null,
          models: compareModels,
          onAssistantPlaceholderCreated: (handle) {
            compared = handle;
            onSendPrepared?.call(handle);
          },
          toolIds: toolIds.isNotEmpty ? toolIds : null,
          attachmentStates: sentFiles?.attachments,
          // The words leave the composer once the turn is stored, as another
          // message's do, not once it has gone to the server.
          onCommitted: () {
            retireSentFilesOnce();
            onDraftCommitted?.call(compared);
          },
        );
        pendingSends = handles;
        _noteFirstSend(owner, handles.first);
        onDraftCommitted?.call(handles.first);
        _releaseMessageSendAdmission(sendOwner);
        _activatePinToTopAnchor(
          handles.first.userMessageId,
          handles.first.assistantMessageId,
          settleImmediately: settlePinImmediately,
        );
      } else {
        signalsTurnStart = chatSendSignalsTurnStart(routeFacts);
        await durableSend(
          ref,
          text,
          uploadedFileIds.isNotEmpty ? uploadedFileIds : null,
          toolIds: toolIds.isNotEmpty ? toolIds : null,
          contextAttachments: contextAttachments,
          askedBy: owner,
          backendPrepared: true,
          agreed: agreed,
          attachmentStates: sentFiles?.attachments,
          shownAhead: ahead,
          onAssistantPlaceholderCreated: (handle) {
            didDispatch = true;
            _noteFirstSend(owner, handle);
            _releaseMessageSendAdmission(sendOwner);
            pendingSend = handle;
            onSendPrepared?.call(handle);
            if (ahead?.userMessageId == handle.userMessageId) return;
            _activatePinToTopAnchor(
              handle.userMessageId,
              handle.assistantMessageId,
              settleImmediately: settlePinImmediately,
            );
          },
          onAdmissionCommitted: usesOutbox && onDraftCommitted != null
              ? (_) {
                  admissionConfirmed = true;
                  retireSentFilesOnce();
                  onDraftCommitted(pendingSend!);
                }
              : null,
          // A Hermes or Direct send lasts the whole turn: its words and files
          // leave the composer once the turn is handed to its run, not when an
          // approval or question that holds the turn open is answered.
          onTurnStarted: () {
            if (admissionConfirmed || pendingSend == null) return;
            admissionConfirmed = true;
            retireSentFilesOnce();
            onDraftCommitted?.call(pendingSend!);
          },
        );
        // Inline backends have no outbox receipt. Keep their draft until
        // the existing send path has accepted it successfully. A Hermes turn
        // that never went to its run (a new session that could not be made)
        // keeps it too, and a device Direct one its chat does not have.
        if (!admissionConfirmed && pendingSend != null && !signalsTurnStart) {
          onDraftCommitted?.call(pendingSend!);
        }
      }
      didDispatch = true;

      // Clear only after durableSend has transferred every attachment needed
      // by the message/outbox. Retire only the exact identities/generations
      // captured for this send: a paste or picker result published while the
      // send awaited still belongs to the next composer turn.
      if (compareModels != null || !signalsTurnStart || admissionConfirmed) {
        retireSentFilesOnce();
      } else {
        leaveFiles();
      }

      if (wasOffline && (usesOutbox || compareModels != null) && mounted) {
        AdaptiveSnackBar.show(
          context,
          message: AppLocalizations.of(context)!.chatQueuedSnackBar,
          type: AdaptiveSnackBarType.info,
          duration: const Duration(seconds: 3),
        );
      }
    } catch (e, stackTrace) {
      // Refused before anything was written: the draft and its files stay.
      if (chatSendRefusalNotice(ref, e) case final say?) {
        if (mounted) say(context);
        return false;
      }
      // With no turn in the chat, it was refused before anything was written.
      // Said only in the chat it was asked for, while that is on screen.
      final refusal = pendingSend == null ? fileRefusalOf(e) : null;
      if (refusal != null) {
        if (!mounted || !_onScreen) return null;
        if (!chatMutationTokenStillActive(ref, owner.chat)) return null;
        showSendFileRefused(context, refusal);
        return false;
      }
      // durableSend persists rows + drains synchronously; on failure (DB error,
      // lock failure, …) recover the UI by finishing the streaming placeholder
      // so it does not hang in `isStreaming: true` forever.
      DebugLogger.error(
        'durable-send-failed',
        scope: 'chat/page',
        error: e,
        stackTrace: stackTrace,
      );
      recoverFailedChatSend(ref, e, pendingSend);
      leaveFiles();
      for (final handle in pendingSends) {
        recoverFailedChatSend(ref, e, handle);
      }
      if (pendingSend == null && pendingSends.isEmpty) return null;
    }
    return didDispatch;
  }

  void _noteFirstSend(ChatSendOwner owner, ChatSendPlaceholderHandle handle) {
    if (owner.chat.conversation != null) return;
    _firstSend = (draft: owner.chat.draft, handle: handle);
  }

  void _releaseMessageSendAdmission(Object sendOwner) {
    if (!_messageSendAdmission.release(sendOwner)) return;
    if (mounted) setState(() {});
    _scheduleScreenRequest();
  }

  // Inline voice input now handled directly inside ModernChatInput.

  /// Whether a Hermes model's files are refused in the open chat, which its
  /// server keeps with its files ([hermesFilesAllowedInChat]): then says so,
  /// before a picker opens or anything is read.
  bool _refuseHermesFilesHere() {
    final model = ref.read(selectedModelProvider);
    if (model == null ||
        !isHermesModel(model) ||
        hermesFilesAllowedInChat(ref.read(activeConversationProvider)?.id)) {
      return false;
    }
    _showHermesFilesOnlyInHermesChats();
    return true;
  }

  void _showHermesFilesOnlyInHermesChats() {
    if (!mounted) return;
    // Under the native chat page a snack bar would be drawn under it.
    if (_nativePage?.composerNotice(
          hermesFilesRefusedMessage(
            AppLocalizations.of(context)!,
            HermesFilesRefusal.notItsOwnChat,
          ),
        ) ??
        false) {
      return;
    }
    showHermesFilesRefused(context, HermesFilesRefusal.notItsOwnChat);
  }

  /// Takes the tray item [key] (as the native page names it) out of the
  /// composer's tray, as its card's remove does.
  void _removeTrayItem(String key) {
    for (final file in ref.read(attachedFilesProvider)) {
      if (composerTrayFileKey(file) == key) {
        unawaited(
          ref
              .read(mediaUploadControllerProvider)
              .removeAttachment(file.file.path),
        );
        return;
      }
    }
    for (final attachment in ref.read(contextAttachmentsProvider)) {
      if (composerTrayContextKey(attachment) == key) {
        ref.read(contextAttachmentsProvider.notifier).remove(attachment.id);
        return;
      }
    }
  }

  /// Whether the native chat page covers this page: its own pickers and
  /// alerts present over it, where this page's would be drawn under it.
  bool get _nativePageCovers => _nativePage?.covered ?? false;

  /// The Files picker's types for the selected model.
  List<String>? _localFilePickerExtensions() => chatLocalFilePickerExtensions(
    ref.read(selectedModelProvider),
    desktopHermes:
        ref.read(hermesConfigProvider).mode == HermesBackendMode.desktopGateway,
    hermesResponsesFiles:
        ref.read(hermesCapabilitiesProvider).asData?.value.inputFiles == true,
  );

  /// Moves on with every chat, model and New Chat: a pick or a page read
  /// belongs to the one it was asked in, even if the person comes back.
  final _attachGenerations = AttachGenerations();
  ProviderSubscription<String?>? _attachModelSub;

  void _observeAttachOwner() => _attachGenerations.observe(
    chat: switch (ref.read(activeConversationProvider)) {
      final conversation? => conversationScopedId(conversation),
      null => null,
    },
    model: ref.read(selectedModelProvider)?.id,
  );

  /// What each of the native page's pickers was opened for, until its
  /// result arrives.
  final _nativePicks = PickerOwners<_AttachOwner>();

  /// What a picker or a page read is asked for: the account and its
  /// session, the chat, and the model, whose backend decides where a pick
  /// goes.
  _AttachOwner _captureAttachOwner() {
    _observeAttachOwner();
    return (
      send: captureChatSendOwner(ref),
      generation: _attachGenerations.current,
    );
  }

  bool _attachOwnerIsCurrent(_AttachOwner owner) {
    if (!mounted) return false;
    _observeAttachOwner();
    return _attachGenerations.holds(owner.generation) &&
        chatSendOwnerIsCurrent(ref, owner.send);
  }

  /// A pick or a page read that came back for another chat, account or
  /// model: nothing was attached, and the person is told.
  void _sayAttachOwnerChanged() {
    if (!mounted) return;
    final message = AppLocalizations.of(context)!.attachmentOwnerChanged;
    if (_nativePage?.composerNotice(message) ?? false) return;
    AdaptiveSnackBar.show(
      context,
      message: message,
      type: AdaptiveSnackBarType.warning,
    );
  }

  /// Presents the native page's [picker], remembering what it is for.
  void _presentNativePicker(
    PlatformNativeChatPicker picker,
    List<String>? extensions,
  ) {
    final token = _nativePicks.open(_captureAttachOwner());
    _nativePage!.presentPicker(picker, extensions, token);
  }

  /// What the native picker [token] was opened for; null once its result
  /// has been taken, or long after it closed.
  _AttachOwner? _nativePickOwner(int token) => _nativePicks.owner(token);

  /// What the native chat page's pickers picked, or its field had pasted,
  /// and copied ([paths], shown as [names]) for [owner]: taken as this
  /// page's own picks are, after the same Hermes check its plus runs
  /// before a picker opens; the copies go when they are not taken.
  Future<void> _attachNativePicks(
    List<String> paths,
    List<String> names, {
    required bool images,
    required _AttachOwner? owner,
  }) async {
    Future<void> discard(String path) async {
      await cleanupTerminalAttachmentFile(path);
    }

    if (owner == null ||
        !_attachOwnerIsCurrent(owner) ||
        paths.isEmpty ||
        paths.length != names.length ||
        _refuseHermesFilesHere()) {
      for (final path in paths) {
        await discard(path);
      }
      if (owner == null || !_attachOwnerIsCurrent(owner)) {
        _sayAttachOwnerChanged();
      }
      return;
    }
    await _acceptPicked(
      [
        for (var i = 0; i < paths.length; i++)
          LocalAttachment(file: File(paths[i]), displayName: names[i]),
      ],
      convertImages: images,
      owner: owner,
      discardStaged: discard,
    );
  }

  /// What each attach generation told to the native page was issued for,
  /// account and session included.
  final _pastes = PasteOwners<_AttachOwner>();

  /// Images pasted into the native page's field in the attach generation
  /// [pastedIn] ([_pasteOwner]): as its Photos picks, for the owner that
  /// generation was issued with, as a pick is for the owner its picker
  /// opened with. A chat, model, New Chat, account or session since then
  /// drops them, and their copies. Where the model reads no images any
  /// more, they go unsaid, as this page's own paste.
  Future<void> _attachNativePaste(
    List<String> paths,
    List<String> names,
    int pastedIn,
  ) {
    if (composerAcceptsImageInput(ref.read)) {
      final owner = _pastes.owner(pastedIn);
      return _attachNativePicks(paths, names, images: true, owner: owner);
    }
    return Future.wait(paths.map(cleanupTerminalAttachmentFile));
  }

  /// The attach generation a paste on the native page is taken for, where
  /// the model reads images; watched from the page's build.
  int? _pasteOwner() {
    if (!composerAcceptsImageInput(ref.watch)) return null;
    _observeAttachOwner();
    return _pastes.issue(
      _attachGenerations,
      capture: _captureAttachOwner,
      holds: (owner) => chatSendOwnerIsCurrent(ref, owner.send),
    );
  }

  void _handleFileAttachment() async {
    final owner = _captureAttachOwner();
    if (_refuseHermesFilesHere()) return;
    if (!composerTakesPickedFiles(ref.read)) return;

    if (_nativePageCovers) {
      _presentNativePicker(
        PlatformNativeChatPicker.files,
        _localFilePickerExtensions(),
      );
      return;
    }

    final fileService = ref.read(fileAttachmentServiceProvider);
    if (fileService == null) {
      return;
    }

    try {
      final attachments = await fileService.pickFiles(
        allowedExtensions: _localFilePickerExtensions(),
      );
      if (!mounted) return await discardPicks(attachments);
      if (attachments.isEmpty) return;
      await _acceptPicked(attachments, convertImages: false, owner: owner);
    } catch (e) {
      if (!mounted) return;
      DebugLogger.log('File selection failed: $e', scope: 'chat/page');
    }
  }

  void _handleServerFileAttachment() {
    final fileUploadCapableModels = ref.read(fileUploadCapableModelsProvider);
    if (fileUploadCapableModels.isEmpty || !mounted) {
      return;
    }

    unawaited(
      showServerFilePicker(
        context,
        // This page's sheet would be drawn under the native chat page.
        sayInstead: (message) => _nativePage?.composerNotice(message) ?? false,
        onSelected: (file) =>
            ref.read(attachedFilesProvider.notifier).addRemoteFile(file),
      ),
    );
  }

  void _handleImageAttachment({bool fromCamera = false}) async {
    DebugLogger.log(
      'Starting image attachment process - fromCamera: $fromCamera',
      scope: 'chat/page',
    );
    final owner = _captureAttachOwner();
    if (_refuseHermesFilesHere()) return;

    if (!composerTakesPickedImages(ref.read)) return;

    if (_nativePageCovers) {
      _presentNativePicker(
        fromCamera
            ? PlatformNativeChatPicker.camera
            : PlatformNativeChatPicker.photos,
        null,
      );
      return;
    }

    final fileService = ref.read(fileAttachmentServiceProvider);
    if (fileService == null) {
      DebugLogger.log(
        'File service is null - cannot proceed',
        scope: 'chat/page',
      );
      return;
    }

    try {
      DebugLogger.log('Picking image...', scope: 'chat/page');
      final attachments = await pickPhotosForChat(
        ref.read,
        fromCamera: fromCamera,
      );

      if (attachments.isEmpty) {
        DebugLogger.log('No images selected', scope: 'chat/page');
        return;
      }

      if (!mounted) return await discardPicks(attachments);
      // The picker converted as it picked.
      await _acceptPicked(attachments, convertImages: false, owner: owner);
    } catch (e) {
      DebugLogger.log('Image attachment error: $e', scope: 'chat/page');
      if (!mounted) return;
    }
  }

  /// Handles images/files pasted from clipboard into the chat input.
  Future<void> _handlePastedAttachments(List<LocalAttachment> attachments) {
    if (attachments.isEmpty) return Future<void>.value();

    DebugLogger.log(
      'Processing ${attachments.length} pasted attachment(s)',
      scope: 'chat/page',
    );

    final mediaUpload = ref.read(mediaUploadControllerProvider);
    // Keep this callback non-async. The native paste lease commits only if
    // [addFiles] returns synchronously; an `async` wrapper would turn a
    // notifier exception into a later Future error and falsely acknowledge the
    // native payload.
    final preparation = acceptPastedAttachments(
      attachments: attachments,
      addFiles: ref.read(attachedFilesProvider.notifier).addFiles,
      upload: (attachment, fileSize) => mediaUpload.enqueueUpload(
        filePath: attachment.file.path,
        fileName: attachment.displayName,
        fileSize: fileSize,
      ),
      rollback: (attachment) async {
        await mediaUpload.removeAttachment(attachment.file.path);
      },
      logScope: 'chat/page',
      onNotReady: _sayNotReady,
    );
    return preparation.then<void>(
      (_) => DebugLogger.log(
        'Added ${attachments.length} pasted attachment(s)',
        scope: 'chat/page',
      ),
      onError: (Object _, StackTrace _) {
        // The helper logs preparation and rollback failures. Composer
        // ownership has already been restored.
      },
    );
  }

  /// Reads the web page at [url] into the composer's context; null when it
  /// did, else why not, in the app's words. The Web Page dialog, and the
  /// native chat page's own, both read through here. The page lands only
  /// in the chat, account and model it was asked for ([owner]; the ones
  /// shown now when null).
  ///
  /// Refused, it says why, and whether asking again with another address
  /// can work: not once [owner] no longer shows.
  Future<PlatformNativeChatWebPageRefusal?> _attachWebPage(
    String url, {
    _AttachOwner? owner,
  }) async {
    final asked = owner ?? _captureAttachOwner();
    final api = ref.read(apiServiceProvider);
    final l10n = AppLocalizations.of(context)!;
    final refusal = await attachUrlContext(
      url,
      ownerIsCurrent: () => _attachOwnerIsCurrent(asked),
      read: api == null ? null : (url) => readUrlContext(api, url),
      attach: ref.read(contextAttachmentsProvider.notifier).addUrlContext,
    );
    return switch (refusal) {
      null => null,
      UrlContextRefusal.ownerChanged => PlatformNativeChatWebPageRefusal(
        words: l10n.attachmentOwnerChanged,
        retry: false,
      ),
      UrlContextRefusal.invalidUrl => PlatformNativeChatWebPageRefusal(
        words: l10n.invalidHttpUrl,
        retry: true,
      ),
      UrlContextRefusal.noTranscript => PlatformNativeChatWebPageRefusal(
        words: l10n.youtubeTranscriptFetchFailed,
        retry: true,
      ),
      UrlContextRefusal.noReadableContent => PlatformNativeChatWebPageRefusal(
        words: l10n.webpageNoReadableContent,
        retry: true,
      ),
      UrlContextRefusal.failed => PlatformNativeChatWebPageRefusal(
        words: l10n.failedToAttachContent,
        retry: true,
      ),
    };
  }

  Future<void> _promptAttachWebpage() async {
    final api = ref.read(apiServiceProvider);
    if (api == null) return;
    if (_nativePageCovers) {
      _presentNativePicker(PlatformNativeChatPicker.webPage, null);
      return;
    }
    final l10n = AppLocalizations.of(context)!;
    String url = '';
    bool submitting = false;
    await ThemedDialogs.showCustom<void>(
      context: context,
      builder: (dialogContext) {
        String? errorText;
        return StatefulBuilder(
          builder: (innerContext, setState) {
            void setError(String? msg) {
              setState(() {
                errorText = msg;
              });
            }

            return ThemedDialogs.buildBase(
              context: innerContext,
              title: l10n.webPage,
              content: SizedBox(
                width: 400,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      l10n.attachWebpageDescription,
                      style: Theme.of(innerContext).textTheme.bodySmall,
                    ),
                    const SizedBox(height: 12),
                    AdaptiveTextField(
                      placeholder: 'https://example.com/article',
                      decoration: innerContext.conduitInputStyles
                          .standard(
                            hint: 'https://example.com/article',
                            error: errorText,
                          )
                          .copyWith(labelText: l10n.webpageUrlLabel),
                      onChanged: (value) {
                        url = value;
                        if (errorText != null) setError(null);
                      },
                      autofocus: true,
                      keyboardType: TextInputType.url,
                    ),
                  ],
                ),
              ),
              actions: [
                AdaptiveButton(
                  onPressed: submitting
                      ? null
                      : () {
                          Navigator.of(dialogContext).pop();
                        },
                  label: l10n.cancel,
                  style: AdaptiveButtonStyle.plain,
                ),
                AdaptiveButton.child(
                  style: AdaptiveButtonStyle.filled,
                  onPressed: submitting
                      ? null
                      : () async {
                          final parsed = Uri.tryParse(url.trim());
                          if (parsed == null ||
                              !(parsed.isScheme('http') ||
                                  parsed.isScheme('https'))) {
                            setError(l10n.invalidHttpUrl);
                            return;
                          }
                          setState(() {
                            submitting = true;
                            errorText = null;
                          });
                          try {
                            final failure = await _attachWebPage(url);
                            if (failure != null) {
                              setError(failure.words);
                              return;
                            }
                            if (!mounted || !dialogContext.mounted) {
                              return;
                            }
                            Navigator.of(dialogContext).pop();
                          } finally {
                            if (mounted) {
                              setState(() => submitting = false);
                            }
                          }
                        },
                  child: submitting
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: AdaptiveProgressIndicator(strokeWidth: 2),
                        )
                      : Text(l10n.attach),
                ),
              ],
            );
          },
        );
      },
    );
  }

  void _handleNewChat() {
    // Start a new chat using the existing function
    startNewChat();

    // Hide scroll-to-bottom button for a fresh chat
    if (mounted) {
      setState(() {
        _showScrollToBottom = false;
      });
    }
  }

  void _dismissComposerFocus() {
    try {
      ref.read(composerAutofocusEnabledProvider.notifier).set(false);
    } catch (_) {}
    FocusManager.instance.primaryFocus?.unfocus();
    try {
      SystemChannels.textInput.invokeMethod('TextInput.hide');
    } catch (_) {}
  }

  void _handleComposerHeightChange(double nextInputHeight) {
    final docked = _docked.total;
    if ((nextInputHeight - _inputHeight).abs() < _scrollCorrectionEpsilon &&
        (docked - _dockedHeight).abs() < _scrollCorrectionEpsilon) {
      return;
    }
    // The viewport moves the transcript with its new bottom padding in the
    // layout that applies it.
    setState(() {
      _inputHeight = nextInputHeight;
      _dockedHeight = docked;
    });
  }

  void _scheduleScrollToBottomVisibilitySync({bool prewarm = false}) {
    _scrollToBottomPrewarmPending |= prewarm;
    if (_scrollToBottomVisibilitySyncScheduled) return;
    _scrollToBottomVisibilitySyncScheduled = true;
    final binding = WidgetsBinding.instance;
    binding.addPostFrameCallback((_) {
      _scrollToBottomVisibilitySyncScheduled = false;
      final shouldPrewarm = _scrollToBottomPrewarmPending;
      _scrollToBottomPrewarmPending = false;
      if (!mounted) return;
      _updateScrollToBottomButtonVisibility();
      if (shouldPrewarm) _prewarmVisibleMarkdownRows();
    });
    binding.scheduleFrame();
  }

  void _handlePinEndSpaceChanged(double extent) {
    if (!mounted || !_wantsPinToTop) return;
    _pinGeometryReady = true;
    final exhausted = extent <= _pinnedMeasurementEpsilon;
    final wasExhausted = _pinToTopEndSpaceExtent <= _pinnedMeasurementEpsilon;
    final changed =
        (extent - _pinToTopEndSpaceExtent).abs() > _pinnedMeasurementEpsilon;
    _pinToTopEndSpaceExtent = extent;
    if (changed || exhausted != wasExhausted) {
      _scheduleScrollToBottomVisibilitySync();
      _syncLayoutBottomAnchor();
    }
  }

  ({bool hasScrollableContent, double distanceFromBottom})
  _recomputeBottomAnchorState() {
    final hasScrollableContent = _hasScrollableTranscriptContent();
    final distanceFromBottom = _latestPresentationDistance();
    final wasAnchored = _bottomAnchorController.isAnchoredToBottom;
    _bottomAnchorController.updateAnchor(
      hasScrollableContent: hasScrollableContent,
      distanceFromBottom: distanceFromBottom,
    );
    // Only re-arm layout maintenance when the anchored state actually
    // transitions. This runs on every metrics tick; while streaming and
    // anchored, an unconditional sync scheduled a full measurement pass
    // (row-rect snapshot + pin geometry) every frame of a downward scroll.
    if (_bottomAnchorController.isAnchoredToBottom != wasAnchored) {
      _syncLayoutBottomAnchor();
    }
    return (
      hasScrollableContent: hasScrollableContent,
      distanceFromBottom: distanceFromBottom,
    );
  }

  double _latestPresentationDistance() {
    final pinnedDistance = _pinnedPresentationDistance();
    return debugResolveLatestPresentationDistanceForTesting(
      pinnedTurnActive: _wantsPinToTop,
      userDetached: _bottomAnchorController.isUserDetachedFromBottom,
      pinnedDistance: pinnedDistance,
      physicalLatestDistance: _timelineViewportController.distanceFromLatest,
    );
  }

  double? _pinnedPresentationDistance() {
    final pinnedMessageId = _wantsPinToTop ? _pinnedUserMessageId : null;
    return pinnedMessageId == null
        ? null
        : _timelineViewportController.distanceFromMessageTop(
            _rowId(pinnedMessageId),
          );
  }

  void _updateBottomAnchorTracking() {
    _recomputeBottomAnchorState();
  }

  Future<void> _refreshActiveConversation() async {
    try {
      await refreshActiveOpenWebUiConversation(ref);
    } catch (error, stackTrace) {
      DebugLogger.error(
        'active-conversation-refresh-failed',
        scope: 'chat/page',
        error: error,
        stackTrace: stackTrace,
      );
    }

    try {
      refreshConversationsCache(ref);
      await ref.read(conversationsProvider.future);
    } catch (error, stackTrace) {
      DebugLogger.error(
        'conversation-list-refresh-failed',
        scope: 'chat/page',
        error: error,
        stackTrace: stackTrace,
      );
    }

    await Future.delayed(const Duration(milliseconds: 300));
  }

  Future<void> _handleVoiceCall() async {
    try {
      final launcher = ref.read(voiceCallLauncherProvider);
      await runAskingForEarlierMessages(
        context,
        ProviderScope.containerOf(context, listen: false),
        (agreed) =>
            launcher.launch(startNewConversation: false, agreed: agreed),
        // Only the system's own alert shows over the native page.
        onAsk: () {
          if (!PlatformUiCapabilities.usesNativeIOS26) {
            _nativePage?.flutterPageNeeded();
          }
        },
        tell: _nativePage?.composerNotice,
      );
    } catch (error, stackTrace) {
      DebugLogger.error(
        'launch-failed',
        scope: 'chat/voice_call',
        error: error,
        stackTrace: stackTrace,
      );
      if (!mounted) return;
      if (error is VoiceCallStartException && error.chatCovered) return;
      final text = voiceCallFailure(AppLocalizations.of(context)!, error).text;
      // Started from the native page, which stays: said there.
      if (_nativePage?.composerNotice(text) ?? false) return;
      sayVoiceCallNotStarted(context, error);
    }
  }

  void _prewarmVisibleMarkdownRows() {
    if (!mounted || _isDeactivated) return;

    final messages = ref.read(chatMessagesProvider);
    if (messages.isEmpty) {
      return;
    }
    final modelsAsync = ref.read(modelsProvider);
    final models = modelsAsync.hasValue ? modelsAsync.value : null;
    final layoutMetadata = _resolveChatListStableLayoutMetadata(
      messages: messages,
      models: models,
      apiService: ref.read(apiServiceProvider),
    );
    _scheduleMarkdownPrewarm(messages, layoutMetadata: layoutMetadata);
  }

  void _updateScrollToBottomButtonVisibility() {
    if (!mounted || _isDeactivated) return;

    final anchorState = _recomputeBottomAnchorState();
    final showButton = _shouldExposeScrollToBottomButton(
      hasScrollableContent: anchorState.hasScrollableContent,
      distanceFromLatest: anchorState.distanceFromBottom,
    );
    if (showButton == _showScrollToBottom) return;
    setState(() => _showScrollToBottom = showButton);
  }

  bool _shouldExposeScrollToBottomButton({
    required bool hasScrollableContent,
    required double distanceFromLatest,
  }) {
    if (!_timelineViewportController.hasClients) return false;
    return offersWayToLatest(
      hasScrollableContent: hasScrollableContent,
      pinAutoFollowing: _shouldAutoFollowPinnedTurn,
      freeScrolling: _turns.staysPut(_timelineScrollMode),
      bottomAnchorDetached: _bottomAnchorController.isUserDetachedFromBottom,
      currentlyShowing: _showScrollToBottom,
      distanceFromLatest: distanceFromLatest,
      pinnedTurnPlaced: _pinnedTurnPlaced,
      contentBelowPinnedTurn:
          _timelineViewportController.liveDistanceFromLatest,
      showThreshold: _scrollButtonShowThreshold,
      hideThreshold: _scrollButtonHideThreshold,
    );
  }

  /// A pinned turn that has reached its place at the top (or stopped
  /// following, e.g. the user touched the transcript mid-move). Before that
  /// the transcript is still moving to it, and what lies below is not yet
  /// meaningful.
  bool get _pinnedTurnPlaced =>
      _wantsPinToTop &&
      (_pinToTopPositionSettled || !_shouldAutoFollowPinnedTurn);

  /// While a turn is pinned, the live distance to the end of the transcript
  /// can change with no scroll (a reply streaming on under the composer), so
  /// the button is re-decided whenever it moves; this is a single comparison
  /// until the decision actually flips.
  void _handleLatestDistanceChanged(double distance) {
    if (!mounted || _isDeactivated || !_pinnedTurnPlaced) return;
    if ((distance > _wayToEnd) == _showScrollToBottom) return;
    _scheduleScrollToBottomVisibilitySync();
  }

  double get _wayToEnd => _showScrollToBottom
      ? _scrollButtonHideThreshold
      : _scrollButtonShowThreshold;

  bool _hasScrollableTranscriptContent() {
    return _timelineViewportController.hasRealContentOverflow;
  }

  double _messageListBottomPadding() {
    final voice = ref.read(chatVoiceModeControllerProvider);
    final voiceOverlayHeight = voice.isActive
        ? (voice.isCollapsed ? 72.0 : 180.0)
        : 0.0;
    // The measured composer includes transparent headroom for the scroll fade.
    // The last message already has its own bottom margin.
    return voice.isActive
        ? Spacing.lg + _inputHeight + voiceOverlayHeight
        : math.max(0, _inputHeight - Spacing.xl);
  }

  /// Distance from the bottom of the page body to the composer's top edge.
  ///
  /// The measured composer section includes [Spacing.xl] of transparent
  /// headroom above the composer itself. Before it is measured, assume a
  /// one-line composer above the home indicator.
  double _composerTopInset(BuildContext context) => _inputHeight > 0
      ? math.max(0, _inputHeight - Spacing.xl)
      : MediaQuery.viewPaddingOf(context).bottom + Spacing.xxl;

  /// The soft edge under the header: the transcript stays in view as it
  /// passes under the floating glass, easing into the page background behind
  /// the status bar.
  Widget _buildHeaderScrollEdge(BuildContext context) {
    return ConduitChromeGradientFade.top(
      contentHeight:
          MediaQuery.viewPaddingOf(context).top +
          conduitAdaptiveToolbarHeightOf(context),
    );
  }

  /// The same soft edge behind the floating composer.
  Widget _buildComposerScrollEdge(BuildContext context) {
    return ConduitChromeGradientFade.bottom(
      contentHeight: math.max(
        _composerTopInset(context),
        MediaQuery.viewPaddingOf(context).bottom + Spacing.xxl,
      ),
      fadeHeight: Spacing.md,
    );
  }

  /// User-initiated scroll to bottom (e.g. button tap).
  void _userScrollToBottom() {
    ConduitHaptics.selectionClick();
    if (debugShouldReleasePinnedTurnForManualNavigationForTesting(
      pinActive: _wantsPinToTop,
      userDragStarted: false,
      latestRequested: true,
    )) {
      _releasePinToRealLatest(smooth: true, explicitNavigation: true);
      return;
    }
    _resumeLatestPresentation();
    _scrollToBottom(smooth: true, explicitNavigation: true);
  }

  Future<void> _handleNativeScrollToTop() async {
    if (!mounted || !_timelineViewportController.hasClients) return;
    final ownerGeneration = _conversationOwnerGeneration;

    // A status-bar tap is a direct user navigation command. Transfer scroll
    // ownership before moving so pin/latest maintenance cannot pull the
    // viewport back toward the streaming tail.
    _releasePinForUserDrag();
    _cancelPendingViewportNavigation();
    _leavesEnd();

    await WidgetsBinding.instance.endOfFrame;
    if (!mounted || ownerGeneration != _conversationOwnerGeneration) return;

    if (context.reduceMotion) {
      await _timelineViewportController.jumpToOldest();
    } else {
      await _timelineViewportController.animateToOldest(
        duration: const Duration(milliseconds: 500),
        curve: Curves.linearToEaseOut,
      );
    }
    if (!mounted || ownerGeneration != _conversationOwnerGeneration) return;
    _scheduleScrollToBottomVisibilitySync(prewarm: true);
  }

  void _releasePinToRealLatest({
    required bool smooth,
    required bool explicitNavigation,
  }) {
    if (!_wantsPinToTop) {
      _resumeLatestPresentation();
      _scrollToBottom(smooth: smooth, explicitNavigation: explicitNavigation);
      return;
    }
    _bottomAnchorController.requestBottomAnchor();
    setState(() {
      // Keep both automatic engines off for the support-removal frame. The
      // single real-footer navigation below becomes the only scroll owner.
      _clearPinToTopAnchor(nextMode: ChatTimelineScrollMode.anchoringNewTurn);
    });
    final releaseGeneration = _pinPositionGeneration;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted ||
          !debugShouldContinuePinReleaseForTesting(
            pinActive: _wantsPinToTop,
            isUserInteracting: _isUserInteractingWithScroll,
            releaseGeneration: releaseGeneration,
            currentGeneration: _pinPositionGeneration,
          )) {
        return;
      }
      _scrollToBottom(
        smooth: smooth,
        explicitNavigation: explicitNavigation,
        onSettled: () {
          if (!mounted ||
              !debugShouldContinuePinReleaseForTesting(
                pinActive: _wantsPinToTop,
                isUserInteracting: _isUserInteractingWithScroll,
                releaseGeneration: releaseGeneration,
                currentGeneration: _pinPositionGeneration,
              )) {
            return;
          }
          setState(
            () => _timelineScrollMode = ChatTimelineScrollMode.followingLatest,
          );
          _bottomAnchorController.requestBottomAnchor();
          _syncLayoutBottomAnchor();
        },
      );
    });
    WidgetsBinding.instance.scheduleFrame();
  }

  void _scrollToBottom({
    bool smooth = true,
    Duration duration = const Duration(milliseconds: 220),
    bool explicitNavigation = false,
    VoidCallback? onSettled,
  }) {
    if (_isUserInteractingWithScroll ||
        !_timelineViewportController.hasClients) {
      onSettled?.call();
      return;
    }
    _bottomAnchorController.requestBottomAnchor();
    final shouldAnimate = smooth && !context.reduceMotion;

    PerformanceProfiler.instance.instant(
      'chat_auto_scroll',
      scope: 'chat',
      data: {'smooth': shouldAnimate, 'target': 'latest'},
    );

    if (shouldAnimate) {
      final navigationGeneration = explicitNavigation
          ? ++_explicitLatestNavigationGeneration
          : null;
      if (navigationGeneration != null) {
        _explicitLatestNavigationInFlight = true;
      }
      unawaited(
        _timelineViewportController
            .animateToLatest(duration: duration)
            .whenComplete(() {
              if (!mounted) return;
              if (navigationGeneration != null &&
                  !debugCompletionOwnsExplicitLatestNavigationForTesting(
                    completedGeneration: navigationGeneration,
                    currentGeneration: _explicitLatestNavigationGeneration,
                  )) {
                return;
              }
              if (debugCompletionOwnsExplicitLatestNavigationForTesting(
                completedGeneration: navigationGeneration,
                currentGeneration: _explicitLatestNavigationGeneration,
              )) {
                _explicitLatestNavigationInFlight = false;
              }
              _scheduleScrollToBottomVisibilitySync(prewarm: true);
              _syncLayoutBottomAnchor();
              onSettled?.call();
            }),
      );
    } else {
      _cancelExplicitLatestNavigation();
      _timelineViewportController.jumpToLatest();
      _scheduleScrollToBottomVisibilitySync(prewarm: true);
      _syncLayoutBottomAnchor();
      onSettled?.call();
    }
  }

  void _resumeLatestPresentation() {
    if (_wantsPinToTop) {
      _releasePinToRealLatest(smooth: false, explicitNavigation: false);
      return;
    }
    if (_timelineScrollMode != ChatTimelineScrollMode.followingLatest ||
        _turns.passesAnswer) {
      setState(() {
        _timelineScrollMode = ChatTimelineScrollMode.followingLatest;
        _turns.goAlong();
      });
    }
    _bottomAnchorController.requestBottomAnchor();
    _syncLayoutBottomAnchor();
  }

  void _beginScrollProfile(String interaction) {
    if (_activeScrollProfileTaskKey != null) {
      return;
    }
    FrameProfiler.instance.startFrameCadence();
    _activeScrollProfileTaskKey = PerformanceProfiler.instance.startTask(
      'chat_scroll',
      scope: 'chat',
      key: 'chat-scroll:${identityHashCode(this)}',
      data: {
        'interaction': interaction,
        'conversationId': _lastConversationId ?? 'none',
      },
    );
  }

  void _endScrollProfile({required String reason}) {
    final taskKey = _activeScrollProfileTaskKey;
    if (taskKey == null) {
      return;
    }
    _activeScrollProfileTaskKey = null;
    FrameProfiler.instance.stopFrameCadence(reason: reason);
    PerformanceProfiler.instance.finishTask(
      taskKey,
      data: {
        'reason': reason,
        'visibleItems': _timelineViewportController.visibleMessageIds.length
            .toString(),
      },
    );
  }

  void _handleConversationChanged(String? conversationId) {
    if (conversationId == _lastConversationId) return;

    final outgoingId = _lastConversationId;
    if (debugShouldPreservePinnedFirstTurnForConversationBindingForTesting(
      pinActive: _wantsPinToTop,
      previousConversationId: outgoingId,
      nextConversationId: conversationId,
    )) {
      _lastConversationId = conversationId;
      markConversationRead(ref, conversationId);
      return;
    }
    if (isActiveConversationInPlaceRemap(ref, outgoingId, conversationId)) {
      if (outgoingId != null && conversationId != null) {
        _savedPlaces.renamed(outgoingId, conversationId);
      }
      _lastConversationId = conversationId;
      markConversationRead(ref, conversationId);
      return;
    }

    ref.read(openWebUiLivePromptProvider.notifier).leftConversation(outgoingId);

    // A new chat's messages, on screen before it had an id. A branch holds the
    // ids of the chat it came from, so they alone don't make it the same one.
    final opened = ref.read(activeConversationProvider);
    if (outgoingId == null &&
        opened != null &&
        opened.messages.isNotEmpty &&
        listEquals(
          [for (final message in opened.messages) _rowId(message.id)],
          [
            for (final message in _timelineModelSource ?? const <ChatMessage>[])
              _rowId(message.id),
          ],
        )) {
      _lastConversationId = conversationId;
      markConversationRead(ref, conversationId);
      return;
    }

    _conversationOwnerGeneration += 1;
    _turns.reset();
    // Another chat: its own scroll decides whether the bar names it, and once
    // it is laid out, whether there is a way down.
    _headerShowsTitle.value = false;
    _showScrollToBottom = false;
    markConversationRead(ref, outgoingId);
    markConversationRead(ref, conversationId);
    // The rows are still those of the chat that is left.
    _saveCurrentScrollAnchor(conversationId: outgoingId);
    // New Chat shows none: the same chat, opened next, is not one made of it.
    if (conversationId == null) _timelineModelSource = null;

    _lastConversationId = conversationId;
    _cancelPendingViewportNavigation();
    _markdownPrewarmThrottle.cancel();
    _lastMarkdownPrewarmSignature = null;
    _hasPrewarmedAttachedViewport = false;
    _lastVisibleMessageIds = const <String>{};
    _clearPinToTopAnchor();
    _invalidateChatListStableLayoutMetadata();
    final anchor = _savedPlaces.opens(conversationId, opened);
    _keptPlace.opens(atPlace: anchor != null);
    if (anchor != null) {
      _bottomAnchorController.detachByUser();
      _timelineScrollMode = ChatTimelineScrollMode.freeScrolling;
      _initialScrollAnchor = anchor;
    } else {
      _timelineScrollMode = ChatTimelineScrollMode.followingLatest;
      _initialScrollAnchor = null;
      if (conversationId != null) {
        _bottomAnchorController.resetForDetachedScroll();
      }
    }
  }

  void _handleViewportOwnerChanged() {
    if (!mounted) return;
    _forgetOthersScrollAnchors();
    // The core keeps the messages only for the account they are of: the page
    // stays where it is then.
    if (ref.read(chatMessagesProvider).isNotEmpty) return;
    _initialScrollAnchor = null;
    _hasPrewarmedAttachedViewport = false;
    _lastVisibleMessageIds = const <String>{};
    _conversationOwnerGeneration += 1;
    _turns.reset();
    _headerShowsTitle.value = false;
    _cancelExplicitLatestNavigation();
    _cancelPendingViewportNavigation();
    setState(() {
      _clearPinToTopAnchor();
      _timelineScrollMode = ChatTimelineScrollMode.followingLatest;
      _showScrollToBottom = false;
    });
  }

  void _scheduleViewportOwnerChanged() {
    if (_viewportOwnerChangeScheduled) return;
    _viewportOwnerChangeScheduled = true;
    final binding = WidgetsBinding.instance;
    binding.addPostFrameCallback((_) {
      _viewportOwnerChangeScheduled = false;
      if (!mounted) return;
      _handleViewportOwnerChanged();
    });
    binding.scheduleFrame();
  }

  void _forgetOthersScrollAnchors() {
    final owner = readOpenWebUiOwner(ref, _savedScrollAnchorsOwner);
    if (owner == _savedScrollAnchorsOwner) return;
    _savedPlaces.clear();
    _savedScrollAnchorsOwner = owner;
  }

  void _saveCurrentScrollAnchor({String? conversationId}) {
    final id = conversationId ?? _lastConversationId;
    if (id == null) return;
    // With an answer at the end the page is there again, and goes along.
    if (_turns.goesAlong(_timelineScrollMode)) {
      _savedPlaces.forget(id);
      return;
    }
    final anchor = _timelineViewportController.captureTopVisibleAnchor();
    if (anchor == null) return;
    _forgetOthersScrollAnchors();
    final below = _timelineViewportController.distanceFromLatest;
    _savedPlaces.keep(
      id,
      anchor,
      atTop: _timelineViewportController.captureWordsAtTop(),
      // A Hermes chat that was left at its end opens at its end.
      among: below > _scrollButtonShowThreshold ? _timelineModelSource : null,
      shownAs: _rowId,
    );
  }

  void _cancelPendingViewportNavigation() {
    _timelineViewportController.cancelProgrammaticNavigation();
  }

  String? _activeStreamingAssistantId(List<ChatMessage> messages) {
    if (messages.isEmpty) {
      return null;
    }
    final lastMessage = messages.last;
    // Use the same phase rule as the timeline's hasRunningTurn so the
    // scroll-keepalive agrees with the footer/pin logic across the responseDone
    // gap (isStreaming still set, responseDone already true => settled).
    if (chatTurnPhaseForMessage(lastMessage) == ChatTurnPhase.running) {
      return lastMessage.id;
    }
    return null;
  }

  bool _hasActiveStreamingAssistant(List<ChatMessage> messages) {
    return _activeStreamingAssistantId(messages) != null;
  }

  void _schedulePinnedTurnLifecycleReconciliation(
    ChatTurnPhase? assistantPhase,
  ) {
    if (!_shouldAutoFollowPinnedTurn) return;
    final assistantMessageId = _pinnedStreamingMessageId;
    if (assistantMessageId == null) return;
    if (!debugShouldSettlePinnedTurnForLifecycleForTesting(
      pinActive: true,
      assistantPhase: assistantPhase,
    )) {
      return;
    }

    final scheduledGeneration = _pinPositionGeneration;
    if (_pinLifecycleReconciliationGeneration == scheduledGeneration) return;
    _pinLifecycleReconciliationGeneration = scheduledGeneration;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_pinLifecycleReconciliationGeneration == scheduledGeneration) {
        _pinLifecycleReconciliationGeneration = null;
      }
      if (!mounted ||
          scheduledGeneration != _pinPositionGeneration ||
          _pinnedStreamingMessageId != assistantMessageId) {
        return;
      }
      ChatMessage? currentAssistant;
      for (final message in ref.read(chatMessagesProvider)) {
        if (message.id == assistantMessageId) {
          currentAssistant = message;
          break;
        }
      }
      final currentPhase = currentAssistant == null
          ? null
          : chatTurnPhaseForMessage(currentAssistant);
      if (!debugShouldSettlePinnedTurnForLifecycleForTesting(
        pinActive: _shouldAutoFollowPinnedTurn,
        assistantPhase: currentPhase,
      )) {
        return;
      }

      // Keep the synthetic support that holds short turns at the prompt;
      // manual navigation or the next turn releases or replaces the pin.
      _bottomAnchorController.detachByUser();
      _cancelPinnedTurnAutomaticFollow();
      _scheduleScrollToBottomVisibilitySync(prewarm: true);
    });
    WidgetsBinding.instance.scheduleFrame();
  }

  /// A pin outlives its turn's reply, keeping a viewport of room below the
  /// prompt. Once the prompt leaves the chat (an undo, a delete, a shorter
  /// branch) that room would be all the screen shows, so the chat rests on
  /// its latest message instead, as when it is opened.
  void _releasePinWhosePromptLeft(List<ChatMessage> messages) {
    final pinnedId = _wantsPinToTop ? _pinnedUserMessageId : null;
    if (pinnedId == null) return;
    for (var index = messages.length - 1; index >= 0; index--) {
      if (messages[index].id == pinnedId) return;
    }
    _bottomAnchorController.requestBottomAnchor();
    _clearPinToTopAnchor();
    _scheduleScrollToBottomVisibilitySync();
  }

  void _leavesEnd() {
    _keptPlace.touched();
    _bottomAnchorController.detachByUser();
  }

  /// A page opened in an answer grows downwards from where it is. Following the
  /// chat's end would take its top out of view at once.
  void _stayWherePageOpened() {
    _cancelPinnedTurnAutomaticFollow();
    _leavesEnd();
    _scheduleScrollToBottomVisibilitySync();
  }

  void _releasePinForUserDrag() {
    _cancelExplicitLatestNavigation();
    final shouldReleasePin =
        debugShouldReleasePinnedTurnForManualNavigationForTesting(
          pinActive: _wantsPinToTop,
          userDragStarted: true,
          latestRequested: false,
        );
    if (!shouldReleasePin) {
      if (_timelineScrollMode != ChatTimelineScrollMode.freeScrolling) {
        setState(
          () => _timelineScrollMode = ChatTimelineScrollMode.freeScrolling,
        );
      }
      return;
    }
    setState(() {
      _clearPinToTopAnchor(nextMode: ChatTimelineScrollMode.freeScrolling);
    });
  }

  void _scrollToUserMessage({required int generation, int attempt = 0}) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted ||
          generation != _pinPositionGeneration ||
          !_shouldAutoFollowPinnedTurn) {
        return;
      }

      final pinnedId = _pinnedUserMessageId;
      final targetId = pinnedId == null ? null : _rowId(pinnedId);
      if (targetId == null) {
        _cancelFailedPinToTopSettlement(
          generation: generation,
          reason: 'target-missing',
        );
        return;
      }
      final targetRowMounted =
          _timelineViewportController.rowRect(targetId) != null;
      final geometryReady = _pinGeometryReady && targetRowMounted;
      if ((!_timelineViewportController.hasClients || !geometryReady) &&
          attempt < _pinScrollMaxAttempts) {
        if (debugShouldPrepositionPinnedTurnForTesting(
          hasClients: _timelineViewportController.hasClients,
          targetRowMounted: targetRowMounted,
          prepositionAttempted: _pinPrepositionAttempted,
        )) {
          // A send from deep history can append the target outside the lazy
          // build range. Pre-position once at the trailing viewport so the
          // exact row and end sentinel exist before the single pin animation.
          _pinPrepositionAttempted = true;
          _timelineViewportController.prepositionOneViewportFromLatest();
        }
        _scrollToUserMessage(generation: generation, attempt: attempt + 1);
        WidgetsBinding.instance.scheduleFrame();
        return;
      }
      if (!_timelineViewportController.hasClients) {
        _cancelFailedPinToTopSettlement(
          generation: generation,
          reason: 'controller-not-attached',
        );
        return;
      }
      if (!geometryReady) {
        DebugLogger.log(
          'pin-measurement-timeout',
          scope: 'chat/scroll',
          data: {'attempts': attempt},
        );
        _cancelFailedPinToTopSettlement(
          generation: generation,
          reason: 'measurements-unavailable',
        );
        return;
      }

      if (context.reduceMotion || _pinShouldSettleImmediately) {
        unawaited(
          _timelineViewportController
              .jumpMessageToTop(targetId)
              .then(
                (moved) {
                  if (moved) {
                    _markPinToTopPositionSettled(generation);
                  } else {
                    _cancelFailedPinToTopSettlement(
                      generation: generation,
                      reason: 'target-not-visible',
                    );
                  }
                },
                onError: (Object error, StackTrace stackTrace) {
                  DebugLogger.error(
                    'pin-jump-failed',
                    scope: 'chat/scroll',
                    error: error,
                    stackTrace: stackTrace,
                  );
                  _cancelFailedPinToTopSettlement(
                    generation: generation,
                    reason: 'jump-failed',
                  );
                },
              ),
        );
        return;
      }
      unawaited(
        _timelineViewportController
            .animateMessageToTop(targetId, duration: _pinTransitionDuration)
            .then(
              (moved) {
                if (moved) {
                  _markPinToTopPositionSettled(generation);
                } else {
                  _cancelFailedPinToTopSettlement(
                    generation: generation,
                    reason: 'target-not-visible',
                  );
                }
              },
              onError: (Object error, StackTrace stackTrace) {
                DebugLogger.error(
                  'pin-animation-failed',
                  scope: 'chat/scroll',
                  error: error,
                  stackTrace: stackTrace,
                );
                _cancelFailedPinToTopSettlement(
                  generation: generation,
                  reason: 'animation-failed',
                );
              },
            ),
      );
    });
  }

  void _cancelFailedPinToTopSettlement({
    required int generation,
    required String reason,
  }) {
    if (!mounted || generation != _pinPositionGeneration) return;
    DebugLogger.log(
      'pin-settlement-cancelled',
      scope: 'chat/scroll',
      data: {'reason': reason},
    );
    setState(_clearPinToTopAnchor);
  }

  void _markPinToTopPositionSettled(int generation) {
    if (!mounted ||
        generation != _pinPositionGeneration ||
        !_shouldAutoFollowPinnedTurn ||
        _pinToTopPositionSettled) {
      return;
    }
    setState(() => _pinToTopPositionSettled = true);
    // A reply already longer than the screen now runs on under the composer.
    _scheduleScrollToBottomVisibilitySync();
  }

  void _clearPinToTopAnchor({
    ChatTimelineScrollMode nextMode = ChatTimelineScrollMode.followingLatest,
  }) {
    _cancelExplicitLatestNavigation();
    _pinPositionGeneration += 1;
    _pinToTopState = const _PinToTopState.inactive();
    _pinToTopEndSpaceExtent = 0;
    _pinGeometryReady = false;
    _pinShouldSettleImmediately = false;
    _pinToTopPositionSettled = false;
    _pinPrepositionAttempted = false;
    _pinLifecycleReconciliationGeneration = null;
    _timelineScrollMode = nextMode;
    _syncLayoutBottomAnchor();
  }

  /// Builds a styled container with high-contrast background for app bar
  /// widgets, matching the floating chat input styling.
  Widget _buildScrollToBottomButton(BuildContext context, String name) {
    final icon = Platform.isIOS
        ? CupertinoIcons.chevron_down
        : Icons.keyboard_arrow_down;
    const buttonSize = _kScrollToLatestButtonSize;
    const iconSize = IconSize.medium;
    final theme = context.conduitTheme;
    final usesOpaqueFallback = conduitUsesOpaqueGlassFallback();
    final style = usesOpaqueFallback
        ? AdaptiveButtonStyle.filled
        : AdaptiveButtonStyle.glass;

    if (conduitSupportsNativeGlass()) {
      return NativeGlassIconButton(
        onPressed: _userScrollToBottom,
        symbol: SFSymbol(
          'chevron.down',
          size: iconSize,
          color: theme.textPrimary,
        ),
        dimension: buttonSize,
        semanticLabel: name,
      );
    }

    return AdaptiveButton.child(
      onPressed: _userScrollToBottom,
      style: style,
      color: usesOpaqueFallback
          ? theme.surfaceContainerHighest.withValues(alpha: 0.95)
          : null,
      size: AdaptiveButtonSize.medium,
      minSize: const Size.square(buttonSize),
      padding: EdgeInsets.zero,
      borderRadius: BorderRadius.circular(buttonSize),
      useSmoothRectangleBorder: false,
      child: Icon(
        icon,
        size: iconSize,
        color: theme.textPrimary,
        semanticLabel: name,
      ),
    );
  }

  Widget _buildMessagesList(ThemeData theme, WidgetRef watchRef) {
    watchRef.watch(chatMessageStructureSignatureProvider);
    // Rebuild the list shell only when streaming starts or ends so pin-to-top
    // cleanup runs on completion without rebuilding on every streamed chunk.
    final isStreaming = watchRef.watch(isChatStreamingProvider);
    // History is already in memory. Let the sliver lazily build the full list
    // so revealing earlier messages cannot change the scrollbar's range.
    final messages = watchRef.read(shownChatMessagesProvider);
    _releasePinWhosePromptLeft(messages);
    final pinnedAssistantId = _pinnedStreamingMessageId;
    final pinnedAssistantPhase = pinnedAssistantId == null
        ? null
        : watchRef.watch(
            chatMessageByIdProvider(pinnedAssistantId).select(
              (message) =>
                  message == null ? null : chatTurnPhaseForMessage(message),
            ),
          );
    _schedulePinnedTurnLifecycleReconciliation(pinnedAssistantPhase);
    final isLoadingConversation = watchRef.watch(isLoadingConversationProvider);
    final showLoadingSkeleton = isLoadingConversation && messages.isEmpty;
    if (showLoadingSkeleton) {
      return _buildLoadingMessagesList();
    }
    return _buildActualMessagesList(
      messages,
      watchRef,
      isStreaming: isStreaming,
    );
  }

  Widget _buildLoadingMessagesList() {
    // Use slivers to align with the actual messages view.
    // Do not attach the primary scroll controller here; the actual message
    // list owns it.
    // Add padding for the floating app bar and overlaid composer skeleton.
    final topPadding =
        MediaQuery.paddingOf(context).top +
        conduitAdaptiveToolbarHeightOf(context) +
        Spacing.md;
    final bottomPadding = _messageListBottomPadding();
    return CustomScrollView(
      key: const ValueKey('loading_messages'),
      controller: null,
      keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
      physics: platformAlwaysScrollablePhysics(context),
      scrollCacheExtent: const ScrollCacheExtent.pixels(300),
      slivers: [
        SliverPadding(
          padding: EdgeInsets.fromLTRB(
            Spacing.inputPadding,
            topPadding,
            Spacing.inputPadding,
            bottomPadding,
          ),
          sliver: SliverList(
            delegate: SliverChildBuilderDelegate((context, index) {
              final isUser = index.isOdd;
              return _buildLoadingMessagePlaceholder(
                index: index,
                isUser: isUser,
              );
            }, childCount: 6),
          ),
        ),
      ],
    );
  }

  Widget _buildLoadingMessagePlaceholder({
    required int index,
    required bool isUser,
  }) {
    final lineCount = isUser
        ? (index % 3 == 0 ? 2 : 3)
        : (index % 3 == 0 ? 3 : 4);
    final widthFactors = isUser
        ? const <double>[0.68, 0.9, 0.46, 0.78]
        : const <double>[0.88, 0.95, 0.73, 0.58];
    final visualWeight = isUser
        ? 1200 + (index % 2) * 400
        : 2400 + (index % 3) * 800;

    return Align(
      alignment: isUser ? Alignment.centerRight : Alignment.centerLeft,
      child: Container(
        margin: const EdgeInsets.only(bottom: Spacing.md),
        constraints: BoxConstraints(
          maxWidth: MediaQuery.sizeOf(context).width * 0.82,
        ),
        padding: const EdgeInsets.all(Spacing.md),
        decoration: BoxDecoration(
          color: isUser
              ? context.conduitTheme.buttonPrimary.withValues(alpha: 0.15)
              : context.conduitTheme.cardBackground,
          borderRadius: BorderRadius.circular(AppBorderRadius.messageBubble),
          border: Border.all(
            color: context.conduitTheme.cardBorder,
            width: BorderWidth.regular,
          ),
          boxShadow: ConduitShadows.messageBubble(context),
        ),
        child: MarkdownLoadingSkeleton(
          contentLength: visualWeight,
          lineCount: lineCount,
          widthFactors: widthFactors,
        ),
      ),
    );
  }

  Widget _buildActualMessagesList(
    List<ChatMessage> messages,
    WidgetRef watchRef, {
    required bool isStreaming,
  }) {
    if (messages.isEmpty) {
      final empty = _buildEmptyState(Theme.of(context));
      // An undo can take the last visible turn off a chat that still has
      // older pages: the way back to them stays on screen.
      final earlier = _buildHermesShowEarlierHeader(context);
      if (earlier == null) return empty;
      return Column(
        children: [
          Padding(
            padding: EdgeInsets.only(
              top:
                  MediaQuery.paddingOf(context).top +
                  conduitAdaptiveToolbarHeightOf(context) +
                  Spacing.md,
            ),
            child: earlier,
          ),
          Expanded(child: empty),
        ],
      );
    }

    final apiService = watchRef.watch(apiServiceProvider);

    final topPadding =
        MediaQuery.paddingOf(context).top +
        conduitAdaptiveToolbarHeightOf(context) +
        Spacing.md;
    final bottomPadding = _messageListBottomPadding();

    // Watch models once here instead of per-message in the item builder.
    final modelsAsync = watchRef.watch(modelsProvider);
    final models = modelsAsync.hasValue ? modelsAsync.value : null;
    final suppressAssistantStreamingHaptics = watchRef.watch(
      chatVoiceModeControllerProvider.select((voice) => voice.isActive),
    );
    final layoutMetadata = _resolveChatListStableLayoutMetadata(
      messages: messages,
      models: models,
      apiService: apiService,
    );
    final timeline = _resolveTimelineRenderModel(messages);
    _scheduleMarkdownPrewarm(messages, layoutMetadata: layoutMetadata);
    _syncLayoutBottomAnchor();

    if (_lastProfiledMessageCacheStreamingState != isStreaming) {
      _lastProfiledMessageCacheStreamingState = isStreaming;
      PerformanceProfiler.instance.instant(
        'sliver_message_window',
        scope: 'platform_views',
        data: <String, Object?>{
          'streaming': isStreaming,
          'loadedCount': messages.length,
        },
      );
    }

    final messageIds = timeline.messageIds;
    final rowBuilder = _resolveTimelineRowBuilder(
      timeline: timeline,
      layoutMetadata: layoutMetadata,
      suppressStreamingHaptics: suppressAssistantStreamingHaptics,
    );
    final hideForInitialPin = debugShouldHideTranscriptForInitialPinForTesting(
      settleImmediately: _pinShouldSettleImmediately,
      positionSettled: _pinToTopPositionSettled,
    );

    final viewportWidth = MediaQuery.sizeOf(context).width;
    final textScale = MediaQuery.textScalerOf(context).scale(1);
    final boldText = MediaQuery.boldTextOf(context);
    final extentMemory = ChatRowExtentMemory.instance;
    ChatMessage? historyMessageAtRenderIndex(int renderIndex) {
      final sourceIndex = timeline.sourceIndexAtRenderIndex(renderIndex);
      if (sourceIndex == null ||
          sourceIndex < 0 ||
          sourceIndex >= timeline.historyMessages.length) {
        return null;
      }
      return timeline.historyMessages[sourceIndex];
    }

    ChatRowLayoutMetadata? layoutRow(String messageId) {
      final row = layoutMetadata.indexByMessageId[messageId];
      return row == null ? null : layoutMetadata.rows[row];
    }

    String extentKeyFor(ChatMessage message) => ChatRowExtentMemory.keyFor(
      messageId: message.id,
      layoutSignature: Object.hash(
        message.content,
        message.isStreaming,
        message.statusHistory.length,
        message.followUps.length,
        message.attachmentIds?.length,
        message.files?.length,
        message.codeExecutions.length,
        message.sources.length,
        message.versions.length,
        layoutRow(message.id)?.isArchivedVariant,
        layoutRow(message.id)?.timeLine == null,
        boldText,
      ),
      viewportWidth: viewportWidth,
      textScale: textScale,
    );
    double? estimateRowExtent(int renderIndex) {
      final message = historyMessageAtRenderIndex(renderIndex);
      if (message == null) return null;
      return extentMemory.lookup(extentKeyFor(message)) ??
          estimateChatRowExtent(
            text: message.content,
            viewportWidth: viewportWidth,
            textScale: textScale,
            isUser: message.role == 'user',
            attachmentCount: message.attachmentIds?.length ?? 0,
            imageCount: message.files?.length ?? 0,
            followUpCount: message.followUps.length,
            hasTimeLine: layoutRow(message.id)?.timeLine != null,
          );
    }

    void rememberRowExtent(int renderIndex, double extent) {
      final message = historyMessageAtRenderIndex(renderIndex);
      if (message == null || message.isStreaming) return;
      extentMemory.record(extentKeyFor(message), extent);
    }

    final rowIds = [for (final id in messageIds) _rowId(id)];
    final running = _activeStreamingAssistantId(messages);
    _turns.show(
      rowIds,
      running: running == null ? null : _rowId(running),
      askedHere: ref
          .read(chatMessagesProvider.notifier)
          .wasAskedHere(running ?? messages.lastOrNull?.id ?? ''),
      unfinished: isUnfinishedAnswer(messages.lastOrNull),
      mode: _timelineScrollMode,
    );
    final viewport = ChatTimelineViewport(
      controller: _timelineViewportController,
      ownerGeneration: _conversationOwnerGeneration,
      messageIds: rowIds,
      rowRebuildKeys: _rowRebuildKeysMemo,
      estimateRowExtent: estimateRowExtent,
      onRowExtentMeasured: rememberRowExtent,
      initialAnchor: _initialScrollAnchor,
      initialWords: _savedPlaces.words,
      pinnedUserMessageId: switch (_pinnedUserMessageId) {
        final id? when _wantsPinToTop => _rowId(id),
        _ => null,
      },
      leadingContent: _buildHermesShowEarlierHeader(context),
      liveFooter: timeline.runningFooterHost == null
          ? null
          : Consumer(
              builder: (context, rowRef, _) {
                final latestMessage = rowRef.watch(
                  chatMessageByIdProvider(
                    timeline.runningFooterHost!.messageId,
                  ),
                );
                if (latestMessage == null) return const SizedBox.shrink();
                return StreamingTurnFooter(
                  message: latestMessage,
                  suppressStreamingHaptics: suppressAssistantStreamingHaptics,
                );
              },
            ),
      topContentInset: topPadding,
      bottomPadding: bottomPadding,
      dockedHeight: _dockedHeight,
      horizontalPadding: Spacing.inputPadding,
      cacheExtent: _chatMessageScrollCachePixels,
      physics: platformAlwaysScrollablePhysics(context),
      maintainVisibleAnchor: _turns.staysPut(_timelineScrollMode),
      followLatest: _turns.goesAlong(_timelineScrollMode),
      pinAutomatic: _shouldAutoFollowPinnedTurn,
      hideUntilSettled: hideForInitialPin,
      turnEnded: _turns.rest,
      restsAtEnd: _turns.restsAtEnd(_timelineScrollMode),
      onPointerDown: () {
        // Ramp the ProMotion panel before the drag even clears touch slop;
        // waiting for drag-start leaves the fling's first stretch at 40 Hz.
        InteractionActivity.instance.notifyTouchDown();
        if (_explicitLatestNavigationInFlight ||
            _timelineScrollMode == ChatTimelineScrollMode.anchoringNewTurn ||
            _shouldAutoFollowPinnedTurn) {
          _cancelPinnedTurnAutomaticFollow();
        }
      },
      onUserDragStart: () {
        _dragOwnerGeneration = _conversationOwnerGeneration;
        InteractionActivity.instance.beginInteraction();
        final pinnedTurnWasActive = _wantsPinToTop;
        if (!_isUserInteractingWithScroll) {
          _releasePinForUserDrag();
          _cancelPendingViewportNavigation();
          _beginScrollProfile('user_drag');
        }
        _isUserInteractingWithScroll = true;
        _leavesEnd();
        if (debugShouldExposePinnedLatestOnDragForTesting(
              pinnedTurnActive: pinnedTurnWasActive,
              hasScrollableContent: _hasScrollableTranscriptContent(),
            ) &&
            !_showScrollToBottom) {
          setState(() => _showScrollToBottom = true);
        }
        try {
          ref.read(composerAutofocusEnabledProvider.notifier).set(false);
        } catch (_) {}
      },
      onUserDragEnd: () {
        // A viewport removed mid-drag ends it after the frame, possibly
        // after this page has gone or already released the hold.
        if (!mounted || !_isUserInteractingWithScroll) return;
        InteractionActivity.instance.endInteraction();
        _endScrollProfile(reason: 'idle');
        _isUserInteractingWithScroll = false;
        // A drag cut short by switching chats says nothing about where the
        // new chat should rest.
        if (_dragOwnerGeneration != _conversationOwnerGeneration) return;
        _updateBottomAnchorTracking();
        _scheduleScrollToBottomVisibilitySync(prewarm: true);
        final naturallyReturnedToLatest = _wantsPinToTop
            ? (_pinnedPresentationDistance() ?? double.infinity) <=
                  _scrollButtonHideThreshold
            : _timelineViewportController.distanceFromLatest <=
                  _scrollButtonHideThreshold;
        if (naturallyReturnedToLatest) {
          _resumeLatestPresentation();
        }
      },
      onMetricsChanged: _handleViewportMetricsChanged,
      onLatestDistanceChanged: _handleLatestDistanceChanged,
      onPinEndSpaceChanged: _handlePinEndSpaceChanged,
      onTrailingRefresh: _refreshActiveConversation,
      onNativeScrollToTop: _handleNativeScrollToTop,
      rowBuilder: rowBuilder,
    );
    return NotificationListener<AnswerNotification>(
      onNotification: (answer) {
        final running = _hasActiveStreamingAssistant(
          ref.read(chatMessagesProvider),
        );
        if (_turns.note(answer, running: running)) setState(() {});
        return true;
      },
      child: NotificationListener<PageOpenedNotification>(
        onNotification: (_) {
          _stayWherePageOpened();
          return true;
        },
        child: NotificationListener<PagePartNotification>(
          onNotification: (part) {
            _stayWherePageOpened();
            unawaited(
              _timelineViewportController.animateToTop(part.globalTop),
            );
            return true;
          },
          child: viewport,
        ),
      ),
    );
  }

  ChatTimelineRenderModel _resolveTimelineRenderModel(
    List<ChatMessage> messages,
  ) {
    final memo = _timelineModelMemo;
    if (memo != null &&
        identical(_timelineModelSource, messages) &&
        _timelineModelGeneration == _conversationOwnerGeneration) {
      return memo;
    }
    _timelineModelSource = messages;
    _timelineModelGeneration = _conversationOwnerGeneration;
    return _timelineModelMemo = ChatTimelineRenderModel.fromMessages(
      messages,
      duplicateReportScope:
          '${identityHashCode(this)}:$_conversationOwnerGeneration',
    );
  }

  /// Returns an identity-stable rowBuilder for unchanged inputs so the
  /// viewport's sliver delegate can skip rebuilding mounted rows on
  /// shell-only rebuilds. Rows read live message state through their own
  /// Consumers, so the closure only needs to change when the timeline
  /// structure or stable layout metadata does.
  ChatTimelineRowBuilder _resolveTimelineRowBuilder({
    required ChatTimelineRenderModel timeline,
    required _ChatListStableLayoutMetadata layoutMetadata,
    required bool suppressStreamingHaptics,
  }) {
    final memo = _rowBuilderMemo;
    if (memo != null &&
        identical(_rowBuilderTimeline, timeline) &&
        identical(_rowBuilderLayout, layoutMetadata) &&
        _rowBuilderSuppressHaptics == suppressStreamingHaptics) {
      return memo;
    }
    final messageIds = timeline.messageIds;
    // Reversed iteration plus map overwrite preserves the first source row for
    // malformed duplicate IDs while keeping the indexed fast path allocation-free.
    late final historyMessagesById = <String, ChatMessage>{
      for (final message in timeline.historyMessages.reversed)
        message.id: message,
    };
    late final layoutRowsByMessageId = <String, ChatRowLayoutMetadata>{
      for (final row in layoutMetadata.rows.reversed) row.messageId: row,
    };
    ChatMessage? historyMessageById(String messageId) =>
        historyMessagesById[messageId];
    ChatRowLayoutMetadata? layoutRowByMessageId(String messageId) =>
        layoutRowsByMessageId[messageId];
    Widget contentOf(int renderIndex) {
      final sourceIndex = timeline.sourceIndexAtRenderIndex(renderIndex);
      if (sourceIndex == null || renderIndex >= messageIds.length) {
        return const SizedBox.shrink();
      }
      final renderedMessageId = messageIds[renderIndex];
      final tailRenderIndex = timeline.tailAssistantRenderIndex;
      if (tailRenderIndex != null && renderIndex == tailRenderIndex) {
        return _buildTailAssistantRow(
          timeline: timeline,
          layoutMetadata: layoutMetadata,
          sourceIndex: sourceIndex,
          layoutRowByMessageId: layoutRowByMessageId,
          suppressStreamingHaptics: suppressStreamingHaptics,
        );
      }
      return _buildHistoryRow(
        timeline: timeline,
        layoutMetadata: layoutMetadata,
        requestedMessageId: renderedMessageId,
        sourceIndex: sourceIndex,
        historyMessageById: historyMessageById,
        layoutRowByMessageId: layoutRowByMessageId,
        suppressStreamingHaptics: suppressStreamingHaptics,
      );
    }

    Widget rowBuilder(BuildContext context, int renderIndex) {
      final time = renderIndex < messageIds.length
          ? layoutRowByMessageId(messageIds[renderIndex])?.timeLine
          : null;
      return ChatTimelineRow(
        lead: time == null ? null : TranscriptTimeLine(time),
        child: contentOf(renderIndex),
      );
    }

    _rowBuilderTimeline = timeline;
    _rowBuilderLayout = layoutMetadata;
    _rowBuilderSuppressHaptics = suppressStreamingHaptics;
    _rowRebuildKeysMemo = List<Object?>.unmodifiable([
      for (var renderIndex = 0; renderIndex < messageIds.length; renderIndex++)
        if (timeline.sourceIndexAtRenderIndex(renderIndex) case final index?)
          (
            layout: index < layoutMetadata.rows.length
                ? layoutMetadata.rows[index]
                : null,
            isTail: timeline.tailAssistantRenderIndex == renderIndex,
            suppressStreamingHaptics: suppressStreamingHaptics,
          )
        else
          null,
    ]);
    return _rowBuilderMemo = rowBuilder;
  }

  Widget _buildTailAssistantRow({
    required ChatTimelineRenderModel timeline,
    required _ChatListStableLayoutMetadata layoutMetadata,
    required int sourceIndex,
    required ChatRowLayoutMetadata? Function(String) layoutRowByMessageId,
    required bool suppressStreamingHaptics,
  }) {
    final tailAssistant = timeline.tailAssistant;
    final liveSourceIndex = timeline.tailAssistantSourceIndex;
    if (tailAssistant == null || liveSourceIndex == null) {
      return const SizedBox.shrink();
    }
    final indexedTailRowMetadata =
        liveSourceIndex >= 0 && liveSourceIndex < layoutMetadata.rows.length
        ? layoutMetadata.rows[liveSourceIndex]
        : null;
    if (indexedTailRowMetadata == null &&
        _timelineTailMetadataDesyncLogGeneration !=
            _conversationOwnerGeneration) {
      _timelineTailMetadataDesyncLogGeneration = _conversationOwnerGeneration;
      DebugLogger.log(
        'timeline-tail-source-index-invalid',
        scope: 'chat/layout',
        data: {
          'sourceIndex': sourceIndex,
          'liveSourceIndex': liveSourceIndex,
          'rowCount': layoutMetadata.rows.length,
          'messageId': tailAssistant.id,
        },
      );
    } else if (indexedTailRowMetadata != null &&
        indexedTailRowMetadata.messageId != tailAssistant.id &&
        _timelineTailMetadataDesyncLogGeneration !=
            _conversationOwnerGeneration) {
      _timelineTailMetadataDesyncLogGeneration = _conversationOwnerGeneration;
      DebugLogger.log(
        'timeline-tail-metadata-mismatch',
        scope: 'chat/layout',
        data: {
          'liveSourceIndex': liveSourceIndex,
          'expectedMessageId': tailAssistant.id,
          'actualMessageId': indexedTailRowMetadata.messageId,
        },
      );
    }
    final tailRowMetadata =
        indexedTailRowMetadata?.messageId == tailAssistant.id
        ? indexedTailRowMetadata
        : layoutRowByMessageId(tailAssistant.id);
    if (tailRowMetadata == null) return const SizedBox.shrink();
    assert(
      tailRowMetadata.messageId == tailAssistant.id,
      'stable-layout tail metadata must resolve to the rendered message',
    );
    return debugBuildAssistantTimelineSlotForTesting(
      assistantRow: Consumer(
        builder: (context, rowRef, _) {
          final liveMessage = rowRef.watch(
            chatMessageByIdProvider(tailAssistant.id),
          );
          if (liveMessage == null) return const SizedBox.shrink();
          return _buildAssistantMessageRowContent(
            rowRef: rowRef,
            messageId: tailAssistant.id,
            latestMessage: liveMessage,
            rowMetadata: tailRowMetadata,
            suppressStreamingHaptics: suppressStreamingHaptics,
          );
        },
      ),
    );
  }

  Widget _buildHistoryRow({
    required ChatTimelineRenderModel timeline,
    required _ChatListStableLayoutMetadata layoutMetadata,
    required String requestedMessageId,
    required int sourceIndex,
    required ChatMessage? Function(String) historyMessageById,
    required ChatRowLayoutMetadata? Function(String) layoutRowByMessageId,
    required bool suppressStreamingHaptics,
  }) {
    final indexedMessage =
        sourceIndex >= 0 && sourceIndex < timeline.historyMessages.length
        ? timeline.historyMessages[sourceIndex]
        : null;
    final indexedRowMetadata =
        sourceIndex >= 0 && sourceIndex < layoutMetadata.rows.length
        ? layoutMetadata.rows[sourceIndex]
        : null;
    final indexedPairMatches =
        indexedMessage?.id == requestedMessageId &&
        indexedRowMetadata?.messageId == requestedMessageId;
    if (!indexedPairMatches &&
        _timelineHistoryIndexDesyncLogGeneration !=
            _conversationOwnerGeneration) {
      _timelineHistoryIndexDesyncLogGeneration = _conversationOwnerGeneration;
      DebugLogger.log(
        'timeline-history-index-desynced',
        scope: 'chat/layout',
        data: {
          'sourceIndex': sourceIndex,
          'historyCount': timeline.historyMessages.length,
          'rowCount': layoutMetadata.rows.length,
          'requestedMessageId': requestedMessageId,
          'indexedMessageId': indexedMessage?.id,
          'indexedMetadataId': indexedRowMetadata?.messageId,
        },
      );
    }
    final message = indexedPairMatches
        ? indexedMessage
        : historyMessageById(requestedMessageId);
    final rowMetadata = indexedPairMatches
        ? indexedRowMetadata
        : layoutRowByMessageId(requestedMessageId);
    if (message == null || rowMetadata == null) {
      return const SizedBox.shrink();
    }
    final messageId = message.id;
    assert(
      rowMetadata.messageId == messageId,
      'stable-layout row metadata must resolve to the rendered message',
    );
    if (rowMetadata.isArchivedVariant) {
      return _buildArchivedAssistantPlaceholder();
    }

    if (message.role == 'user') {
      return Consumer(
        builder: (context, rowRef, _) {
          final latestMessage = rowRef.watch(
            chatMessageByIdProvider(messageId),
          );
          if (latestMessage == null) return const SizedBox.shrink();
          final serverRows = serverWrittenRowsFor(latestMessage);
          if (serverRows != null) {
            return ContextCompactionLine.above(latestMessage, serverRows);
          }
          final undecided = rowRef.watch(replyMayHaveArrivedProvider(messageId));
          // Not in the chat yet: there is nothing to edit or delete.
          final coming = rowRef.watch(
            turnOnItsWayProvider.select(
              (turn) => turn?.userMessageId == messageId,
            ),
          );
          final bubble = UserMessageBubble(
            message: latestMessage,
            isUser: true,
            readOnly:
                !undecided &&
                (rowRef.watch(activeConversationReadOnlyProvider) ||
                    rowRef.watch(activeHermesSessionReadOnlyProvider)),
            isStreaming: latestMessage.isStreaming,
            modelName: rowMetadata.displayModelName,
            onCopy: () {
              final currentMessage = rowRef.read(
                chatMessageByIdProvider(messageId),
              );
              if (currentMessage != null) {
                Clipboard.setData(
                  ClipboardData(
                    text: messageCopyText([
                      currentMessage.content,
                    ], question: true),
                  ),
                );
              }
            },
            onDelete: !coming && (undecided || _messagesDeletable(rowRef))
                ? () => _deleteMessageGroup(<String>[messageId])
                : null,
            onRegenerate: () => _regenerateMessage(messageId),
            onAskedAgain: _bringToTop,
            allowsEdit:
                !coming &&
                !undecided &&
                rowRef.watch(activeChatPermissionsProvider).edit &&
                chatMessagesEditable(
                  terminalAgentChat: rowRef.watch(
                    activeChatUsesTerminalAgentProvider,
                  ),
                ),
          );
          // An edited message keeps each version as a sibling in the stored
          // graph. The branch controls offer a way to continue from another
          // one; the row is left exactly as it was when there is nothing to
          // choose between.
          if (!userMessageMayHaveVersions(latestMessage) ||
              !rowRef.watch(chatBranchControlsProvider)) {
            return bubble;
          }
          return Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              bubble,
              ChatBranchSwitcher(messageId: messageId),
            ],
          );
        },
      );
    }

    return debugBuildAssistantTimelineSlotForTesting(
      assistantRow: Consumer(
        builder: (context, rowRef, _) {
          final latestMessage = rowRef.watch(
            chatMessageByIdProvider(messageId),
          );
          if (latestMessage == null) return const SizedBox.shrink();
          return _buildAssistantMessageRowContent(
            rowRef: rowRef,
            messageId: messageId,
            latestMessage: latestMessage,
            rowMetadata: rowMetadata,
            suppressStreamingHaptics: suppressStreamingHaptics,
          );
        },
      ),
    );
  }

  /// Shared assistant-row body for both stable history and the live-tail slot.
  /// Each call site keeps its own Consumer / null-check so their
  /// rebuild scoping stays distinct; only the widget wiring is shared.
  Widget _buildAssistantMessageRowContent({
    required WidgetRef rowRef,
    required String messageId,
    required ChatMessage latestMessage,
    required ChatRowLayoutMetadata rowMetadata,
    required bool suppressStreamingHaptics,
  }) {
    final groupIds = rowMetadata.groupMessageIds;
    // A shared chat of another user's, or a Hermes session another Hermes
    // app owns: its messages are read here, never changed.
    final readOnly =
        rowRef.watch(activeConversationReadOnlyProvider) ||
        rowRef.watch(activeHermesSessionReadOnlyProvider);
    final displayedMessage = groupIds.length > 1
        ? _messageWithGroupedHermesToolStatuses(rowRef, latestMessage, groupIds)
        : latestMessage;
    if (displayedMessage.statusHistory.length <
            latestMessage.statusHistory.length &&
        canCollapseGroupedAssistantRow(
          displayedMessage,
          showModelHeader: rowMetadata.showModelHeader,
          showActionBar: rowMetadata.showActionBar,
          thoughtsShown: rowRef.watch(activeHermesThoughtsShownProvider),
        )) {
      return const SizedBox.shrink();
    }
    return assistant.AssistantMessageWidget(
      message: displayedMessage,
      isStreaming: latestMessage.isStreaming,
      showFollowUps: rowMetadata.showFollowUps,
      // Suppress the mount fade for a settled (completed or failed) assistant so
      // it doesn't re-animate when its widget remounts — either as the live tail
      // on first load, or when it migrates into the history sliver as a
      // follow-up turn begins. Genuinely running turns still animate.
      animateOnMount:
          !rowMetadata.replacesArchivedAssistant &&
          !chatTurnPhaseShowsCompletedFooter(
            chatTurnPhaseForMessage(latestMessage),
          ),
      modelName: rowMetadata.displayModelName,
      modelIconUrl: rowMetadata.modelIconUrl,
      showModelHeader: rowMetadata.showModelHeader,
      showActionBar: rowMetadata.showActionBar,
      answerIds: rowMetadata.showActionBar ? groupIds : const [],
      versionModelNames: rowMetadata.versionModelNames,
      versionModelIconUrls: rowMetadata.versionModelIconUrls,
      suppressStreamingHaptics: suppressStreamingHaptics,
      readOnly: readOnly,
      onFollowUpSelected: readOnly ? null : _handleFollowUpSend,
      onVisualizationMessage: readOnly ? null : _handleVisualizationMessage,
      // The bar owner acts on the whole grouped response: a Hermes turn is one
      // answer split across rows, so copying or reading back only this row's
      // share would hand over a fragment.
      resolveGroupedResponseText: groupIds.length > 1
          ? () => _joinGroupedResponseText(rowRef, groupIds, _shown)
          : null,
      onCopy: () {
        if (groupIds.length > 1) {
          _copyMessage(_joinGroupedResponseText(rowRef, groupIds, _words));
          return;
        }
        final currentMessage = rowRef.read(chatMessageByIdProvider(messageId));
        if (currentMessage != null) {
          _copyMessage(_words(currentMessage).content);
        }
      },
      // The whole turn: from this row itself, its earlier ones would be left
      // stranded above the replacement.
      onRegenerate: () => _regenerateMessage(rowMetadata.regenerateFrom),
      onRegenerateColumn: (answerId) =>
          _regenerateMessage(messageId, columnAnswerId: answerId),
      allowsReadAloud: rowRef.watch(activeChatPermissionsProvider).readAloud,
      allowsRegenerate:
          rowRef.watch(activeChatPermissionsProvider).regenerate &&
          assistantAllowsRegenerate(
            terminalAgentChat: rowRef.watch(
              activeChatUsesTerminalAgentProvider,
            ),
            answerModel: latestMessage.model,
            error: latestMessage.error,
            goesAgain: rowMetadata.goesAgain,
          ),
      onDelete: _messagesDeletable(rowRef)
          ? () => _deleteMessageGroup(
              groupIds.isEmpty ? <String>[messageId] : groupIds,
            )
          : null,
      citations: rowRef.watch(chatConversationCitationsProvider),
    );
  }

  /// Whether the open chat's messages can be deleted here: not a LibreChat
  /// chat's, which a delete here would not take off its server.
  bool _messagesDeletable(WidgetRef rowRef) =>
      rowRef.watch(activeChatPermissionsProvider).deleteMessage &&
      chatMessagesDeletable(
        libreChatChat: rowRef.watch(
          activeConversationProvider.select(isLibreChatConversation),
        ),
      );

  ChatMessage _messageWithGroupedHermesToolStatuses(
    WidgetRef rowRef,
    ChatMessage message,
    List<String> groupIds,
  ) {
    final histories = <List<ChatStatusUpdate>>[];
    for (final id in groupIds) {
      histories.add(
        rowRef.watch(chatMessageByIdProvider(id))?.statusHistory ??
            const <ChatStatusUpdate>[],
      );
    }
    final grouped = groupHermesToolStatuses(histories);
    final index = groupIds.indexOf(message.id);
    if (index < 0 || identical(grouped[index], message.statusHistory)) {
      return message;
    }
    return message.copyWith(statusHistory: grouped[index]);
  }

  /// Current text of every row in a grouped response, in display order.
  ///
  /// Read on demand rather than cached with the layout metadata, whose
  /// signature deliberately ignores message content.
  String _joinGroupedResponseText(
    WidgetRef rowRef,
    List<String> groupIds,
    ChatMessage Function(ChatMessage) as,
  ) => joinGroupedResponseText([
    for (final id in groupIds)
      if (rowRef.read(chatMessageByIdProvider(id)) case final message?)
        as(message).content,
  ]);

  ChatMessage _shown(ChatMessage message) => withThoughts(
    message,
    ref.read(activeConversationProvider)?.id,
    shown: ref.read(activeHermesThoughtsShownProvider),
  );

  ChatMessage _words(ChatMessage message) =>
      withWordsAlone(message, ref.read(activeConversationProvider)?.id);

  void _scheduleMarkdownPrewarm(
    List<ChatMessage> messages, {
    required _ChatListStableLayoutMetadata layoutMetadata,
  }) {
    // Prewarm at most twelve nearby rows in bounded worker batches.
    final candidateIndices = _selectMarkdownPrewarmCandidatesFromVisibleIds(
      messages: messages,
      layoutMetadata: layoutMetadata,
      visibleMessageIds: [
        for (final id in _timelineViewportController.visibleMessageIds)
          _currentMessageId(id)!,
      ],
      maxCount: 12,
    );
    final rawContents = <String>[];
    final signatureParts = <String>[];

    for (final index in candidateIndices) {
      final message = messages[index];
      final content = _shown(message).content.trim();
      rawContents.add(content);
      signatureParts.add(
        '$index:${message.id}:${_cheapMarkdownPrewarmContentSignature(content)}',
      );
    }

    if (rawContents.isEmpty) {
      _markdownPrewarmThrottle.cancel();
      _lastMarkdownPrewarmSignature = null;
      return;
    }

    final signature = signatureParts.join('|');
    if (signature == _lastMarkdownPrewarmSignature) {
      return;
    }

    _lastMarkdownPrewarmSignature = signature;
    _markdownPrewarmThrottle.schedule(rawContents, (pendingContents) {
      if (!mounted) return;
      unawaited(
        ref
            .read(markdownCompileServiceProvider)
            .prewarmContents(pendingContents, streaming: false),
      );
    });
  }

  void _copyMessage(String content) {
    Clipboard.setData(ClipboardData(text: messageCopyText([content])));
  }

  /// Deletes every row of one grouped assistant response.
  ///
  /// The action bar of a grouped response speaks for the whole answer, so a
  /// single-row delete would leave the rest of the same turn behind. Ids are
  /// applied bottom-up so each removal only ever reparents rows already
  /// visited.
  Future<void> _deleteMessageGroup(List<String> messageIds) async {
    if (messageIds.isEmpty) return;
    final l10n = AppLocalizations.of(context)!;
    final removedCount = messagesSeenToGo(
      ref.read(chatMessagesProvider),
      messageIds,
    );
    if (removedCount == 0) return;
    final confirmed = await ThemedDialogs.confirm(
      context,
      title: l10n.deleteMessagesTitle,
      message: l10n.deleteMessagesMessage(removedCount),
      confirmText: l10n.delete,
      cancelText: l10n.cancel,
      isDestructive: true,
    );
    if (!confirmed || !mounted) return;

    final outcome = await deleteChatMessageGroup(
      ref,
      messageIds,
      isStillCurrent: () => mounted,
    );
    if (outcome != ChatMessageDeleteOutcome.persistFailed || !mounted) return;
    AdaptiveSnackBar.show(
      context,
      message: AppLocalizations.of(context)!.errorMessage,
      type: AdaptiveSnackBarType.error,
    );
  }

  void _regenerateMessage(
    String assistantMessageId, {
    String? columnAnswerId,
  }) async {
    final container = ProviderScope.containerOf(context, listen: false);
    final whileMeant = whileChatShown(context);
    final placeIsHeld = _timelineViewportController.holdPlaceAbove(
      _rowId(assistantMessageId),
    );
    try {
      await runAskingForEarlierMessages(
        context,
        container,
        (agreed) => regenerateHistoricalMessageById(
          container,
          assistantMessageId,
          agreed: agreed,
          columnAnswerId: columnAnswerId,
        ),
      );
    } on ChatBackendNotReadyException catch (error) {
      if (mounted) showChatBackendNotReady(context, error.reason);
    } on HermesTurnRefused catch (refusal) {
      if (_onScreen && whileMeant()) {
        showHermesTurnRefused(context, refusal, whileMeant: whileMeant);
      }
    } catch (e) {
      if (_onScreen && whileMeant() && !showFilesRefused(context, e)) {
        _sayNotAskedAgain(e, whileMeant);
      }
      DebugLogger.log('Regenerate failed: $e', scope: 'chat/page');
    } finally {
      placeIsHeld();
    }
  }

  /// The answer asked for again is as it was, so nothing in the chat says
  /// that the new one was not asked for.
  void _sayNotAskedAgain(Object error, bool Function() whileMeant) {
    if (error is! HermesHistoryChanged &&
        !isNativeHermesConversation(ref.read(activeConversationProvider))) {
      return;
    }
    AdaptiveSnackBar.show(
      context,
      message: AppLocalizations.of(context)!.channelSendError,
      whileMeant: whileMeant,
      type: AdaptiveSnackBarType.error,
    );
  }

  // Inline editing handled by UserMessageBubble. Dialog flow removed.

  /// How much of the empty state's height the composer is taken to cover.
  ///
  /// The greeting centres above a single-line composer however long the
  /// draft grows, so typing never nudges it; only the keyboard moves it,
  /// which it does continuously because the area shrinks with the keyboard
  /// frame by frame (and the safe-area gap below the composer shrinks with
  /// it). The measured composer height arrives a frame late and in steps,
  /// so it is used only once a long draft would otherwise reach the
  /// greeting.
  double _emptyStateBottomReserve(BuildContext context) {
    final measured = _messageListBottomPadding();
    if (ref.read(chatVoiceModeControllerProvider).isActive) return measured;
    final singleLine =
        math.max(MediaQuery.paddingOf(context).bottom, Spacing.sm) +
        MediaQuery.textScalerOf(context)
            .scale(_emptyStateSingleLineComposerHeight);
    return math.max(singleLine, measured - _emptyStateComposerGrowthAllowance);
  }

  /// A one-line composer pill, unscaled.
  static const double _emptyStateSingleLineComposerHeight = 48;

  /// The new-chat greeting: Title 1 size and tracking, bold, as the large
  /// titles are.
  static const double _emptyStateGreetingFontSize = 28;
  static const double _emptyStateGreetingLineHeight = 34;
  static const double _emptyStateGreetingTracking = 0.38;

  /// How far the composer may grow past one line before the greeting makes
  /// room for it.
  static const double _emptyStateComposerGrowthAllowance = 120;

  Widget _buildEmptyState(ThemeData theme) {
    final l10n = AppLocalizations.of(context)!;
    // Whoever owns the Chats tab: an Open WebUI or a LibreChat user.
    final (:account, :user) = ref.watch(greetedPersonProvider);
    if (account != _greetingAccount) {
      _greetingAccount = account;
      _cachedGreetingName = null;
    }
    String? greetingName;
    if (user != null) {
      // "Hello, Robin", not a form letter's full name; the whole name when
      // it has no clear first name.
      final derived = deriveGreetingName(user.displayName);
      if (derived.isNotEmpty) {
        greetingName = derived;
        _cachedGreetingName = derived;
      }
    }
    greetingName ??= _cachedGreetingName;
    final hasGreetingName = greetingName != null && greetingName.isNotEmpty;
    if (!_greetingReady) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        setState(() {
          _greetingReady = true;
        });
      });
    }
    // A title, not a caption: 28 pt bold with Title 1 tracking, the weight
    // of the app's large titles, so the one line on an empty screen reads as
    // deliberate. The theme's display style keeps the display cut of the
    // system font at this size.
    final greetingStyle =
        (theme.textTheme.displaySmall ?? AppTypography.displaySmallStyle)
            .copyWith(
              fontSize: _emptyStateGreetingFontSize,
              height:
                  _emptyStateGreetingLineHeight / _emptyStateGreetingFontSize,
              letterSpacing: _emptyStateGreetingTracking,
              fontWeight: FontWeight.w700,
              color: context.conduitTheme.textPrimary,
            );
    final textScaler = MediaQuery.textScalerOf(context);
    final greetingHeight =
        textScaler.scale(greetingStyle.fontSize ?? 24) *
        (greetingStyle.height ?? 1.1);
    final String? resolvedGreetingName = hasGreetingName ? greetingName : null;
    final greetingText = resolvedGreetingName != null
        ? l10n.greetingTitle(resolvedGreetingName)
        : l10n.finishDirectSetup;
    final isTemporary = emptyChatStaysOutOfHistory(ref.watch);

    // Add top padding for the floating app bar and bottom padding for the
    // overlaid composer section.
    final topPadding =
        MediaQuery.paddingOf(context).top +
        conduitAdaptiveToolbarHeightOf(context) +
        Spacing.md;
    final bottomPadding = _emptyStateBottomReserve(context);
    return LayoutBuilder(
      builder: (context, constraints) {
        // Sit at the optical centre between the header and the composer, a
        // little above the geometric one.
        final opticalLift = debugChatEmptyStateOpticalLiftForTesting(
          availableHeight: constraints.maxHeight - topPadding - bottomPadding,
        );
        final greetingDisplay = greetingText;
        final temporaryChatNotice = Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              l10n.temporaryChat,
              style: AppTypography.labelStyle.copyWith(
                fontWeight: FontWeight.w600,
                color: context.conduitTheme.textPrimary,
              ),
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: Spacing.xs),
            Text(
              l10n.temporaryChatTooltip,
              style: AppTypography.bodyMediumStyle.copyWith(
                color: context.conduitTheme.textSecondary,
              ),
              textAlign: TextAlign.center,
            ),
          ],
        );

        return MediaQuery.removeViewInsets(
          context: context,
          removeBottom: true,
          child: SizedBox(
            width: double.infinity,
            height: constraints.maxHeight,
            child: _ScrollableCenteredEmptyState(
              padding: EdgeInsets.fromLTRB(
                Spacing.lg,
                topPadding,
                Spacing.lg,
                bottomPadding + 2 * opticalLift,
              ),
              children: [
                ConstrainedBox(
                  constraints: BoxConstraints(minHeight: greetingHeight),
                  child: AnimatedOpacity(
                    duration: context.motionDuration(
                      const Duration(milliseconds: 260),
                    ),
                    curve: Curves.easeOutCubic,
                    opacity: _greetingReady ? 1 : 0,
                    child: Align(
                      alignment: Alignment.center,
                      child: Text(
                        _greetingReady ? greetingDisplay : '',
                        style: greetingStyle,
                        textAlign: TextAlign.center,
                      ),
                    ),
                  ),
                ),
                const ReleaseNotesBanner(),
                if (isTemporary) ...[
                  const SizedBox(height: Spacing.md),
                  temporaryChatNotice,
                ],
                const ServerVersionWarningCard(),
              ],
            ),
          ),
        );
      },
    );
  }

  /// The prompt or approval the composer shows over its field for the open
  /// chat, by kind: a turn waits on it until it is answered.
  _ComposerPrompts _watchComposerPrompts(WidgetRef watchRef) {
    final isLoadingConversation = watchRef.watch(isLoadingConversationProvider);
    final activeConversation = watchRef.watch(activeConversationProvider);
    final activeConversationId = activeConversation?.id;
    final pendingPromptIdentity = watchRef.watch(
      chatMessagesProvider.select(
        (messages) => findPendingOpenWebUiToolPrompt(messages)?.prompt.identity,
      ),
    );
    final persistedPrompt =
        pendingPromptIdentity != null &&
            debugCanUsePersistedOpenWebUiPromptForTesting(
              isLoadingConversation: isLoadingConversation,
              ownerConversationId: activeConversationId,
              activeConversationId: activeConversationId,
            ) &&
            conversationUsesOpenWebUiStorage(activeConversation) &&
            !isTemporaryChat(activeConversation?.id)
        ? findPendingOpenWebUiToolPrompt(watchRef.read(chatMessagesProvider))
        : null;
    final livePrompt = watchRef.watch(openWebUiLivePromptProvider);
    final pendingDirectMcpMetadata = watchRef.watch(
      chatMessagesProvider.select(findPendingDirectMcpComposerPrompt),
    );
    watchRef.watch(directMcpApprovalRevisionProvider);
    final pendingLibreChatPrompt = watchRef.watch(
      chatMessagesProvider.select(findPendingLibreChatComposerPrompt),
    );
    return (
      persisted: persistedPrompt,
      live:
          livePrompt != null &&
              livePrompt.conversationId == activeConversationId
          ? livePrompt
          : null,
      hermes: watchRef.watch(
        chatMessagesProvider.select(findPendingHermesComposerPrompt),
      ),
      directMcp: pendingDirectMcpMetadata == null
          ? null
          : findPendingDirectMcpComposerPrompt(
              watchRef.read(chatMessagesProvider),
              isLive: watchRef
                  .read(directRunRegistryProvider)
                  .hasLiveMcpApproval,
            ),
      libreChat: pendingLibreChatPrompt,
      // Only a run live in this app can be answered.
      libreChatAction: pendingLibreChatPrompt == null
          ? null
          : libreChatPendingActionFor(watchRef, pendingLibreChatPrompt.id),
    );
  }

  /// A voice call's screen shows over this page: the call is up, or did
  /// not start and says why.
  static bool _callShown(ChatVoiceModeSnapshot voice) => voice.showsCall;

  /// Whether this page holds something the native chat page over it cannot
  /// show: a voice call's screen, or a draft with a model or a skill picked
  /// into it. Files and context in the tray show on the page. Open WebUI's
  /// prompts reach the native page over `chatPrompts.*`: it draws an
  /// approval or a confirmation, and steps aside itself for the kinds it
  /// does not draw. A Hermes approval or question, a Direct MCP approval and
  /// a LibreChat pause reach it over `ui.request`, which draws them.
  bool _nativePageNeedsFlutter(WidgetRef watchRef) {
    if (watchRef.watch(chatVoiceModeControllerProvider.select(_callShown))) {
      return true;
    }
    return _nativePage?.composer?.holdsMentions ?? false;
  }

  Widget _buildComposerSection(BuildContext context) {
    final hasAttachments =
        ref.watch(boxFilesProvider.select((files) => files.isNotEmpty)) ||
        ref.watch(
          boxContextProvider.select((attachments) => attachments.isNotEmpty),
        );
    return DockedHeightsScope(
      heights: _docked,
      child: _measuredComposer(context, hasAttachments),
    );
  }

  Widget _measuredComposer(BuildContext context, bool hasAttachments) {
    return RepaintBoundary(
      child: MeasureSize(
        onChange: (size) {
          if (!mounted) return;
          _handleComposerHeightChange(size.height);
        },
        child: SafeArea(
          top: false,
          left: false,
          right: false,
          bottom: !PlatformUiCapabilities.isAndroid,
          minimum: PlatformUiCapabilities.isAndroid
              ? EdgeInsets.zero
              : const EdgeInsets.only(bottom: Spacing.sm),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const SizedBox(height: Spacing.xl),
              DockedByItself(
                child: OpenWebUiTaskList(
                  keyboardVisible: MediaQuery.viewInsetsOf(context).bottom > 0,
                ),
              ),
              const NewChatFolderMenu(),
              const ComposerAttachments(),
              if (hasAttachments) const SizedBox(height: Spacing.sm),
              Consumer(
                builder: (context, composerRef, _) {
                  final isLoadingConversation = composerRef.watch(
                    isLoadingConversationProvider,
                  );
                  final activeConversation = composerRef.watch(
                    activeConversationProvider,
                  );
                  final activeConversationId = activeConversation?.id;
                  final prompts = _watchComposerPrompts(composerRef);
                  final persistedPrompt = prompts.persisted;
                  final matchingLivePrompt = prompts.live;
                  final pendingHermesPrompt = prompts.hermes;
                  final hermesPlan = composerRef
                      .watch(hermesActiveTodoProvider)
                      .asData
                      ?.value;
                  // Running subagents and processes; only their counts
                  // rebuild the composer. Listed only while this chat is
                  // in sight: the router keeps a hidden destination's page
                  // mounted with its tickers muted. The work sheet watches
                  // the list itself.
                  final hermesWork = TickerMode.valuesOf(context).enabled
                      ? composerRef.watch(
                          hermesBackgroundWorkProvider.select(
                            (work) => (
                              agents: work?.runningSubagents ?? 0,
                              processes: work?.runningProcesses ?? 0,
                            ),
                          ),
                        )
                      : (agents: 0, processes: 0);
                  final pendingDirectMcpPrompt = prompts.directMcp;
                  final pendingLibreChatPrompt = prompts.libreChat;
                  final pendingLibreChatAction = prompts.libreChatAction;
                  final Widget? attachedOverlay;
                  if (persistedPrompt != null) {
                    attachedOverlay = OpenWebUiPromptOverlay(
                      key: ValueKey(persistedPrompt.prompt.identity),
                      prompt: persistedPrompt.prompt,
                      onAnswer: (answers) => _resolvePersistedOpenWebUiPrompt(
                        activeConversationId!,
                        persistedPrompt,
                        OpenWebUiToolCallAction.answer,
                        answers: answers,
                      ),
                      onDecision: (approved) =>
                          _resolvePersistedOpenWebUiPrompt(
                            activeConversationId!,
                            persistedPrompt,
                            openWebUiDecisionAction(
                              persistedPrompt.prompt,
                              approved,
                            ),
                          ),
                    );
                  } else if (matchingLivePrompt != null) {
                    attachedOverlay = OpenWebUiPromptOverlay(
                      key: ValueKey(matchingLivePrompt.prompt.identity),
                      prompt: matchingLivePrompt.prompt,
                      onAnswer: (answers) {
                        composerRef
                            .read(openWebUiLivePromptProvider.notifier)
                            .answer(
                              matchingLivePrompt.prompt.identity,
                              answers,
                            );
                      },
                      onDecision: (approved) {
                        final notifier = composerRef.read(
                          openWebUiLivePromptProvider.notifier,
                        );
                        if (matchingLivePrompt.prompt.kind ==
                            OpenWebUiComposerPromptKind.confirmation) {
                          notifier.decide(
                            matchingLivePrompt.prompt.identity,
                            approved,
                          );
                        } else {
                          notifier.cancel();
                        }
                      },
                      reconnecting: matchingLivePrompt.reconnecting,
                      onElicit: (response) => composerRef
                          .read(openWebUiLivePromptProvider.notifier)
                          .respondElicitation(
                            matchingLivePrompt.prompt.identity,
                            response,
                          ),
                    );
                  } else if (pendingHermesPrompt != null) {
                    attachedOverlay = HermesComposerPromptOverlay(
                      key: ValueKey(pendingHermesPrompt.id),
                      message: pendingHermesPrompt,
                    );
                  } else if (pendingDirectMcpPrompt != null) {
                    final approval =
                        pendingDirectMcpPrompt
                                .metadata![kDirectMcpApprovalMetadataKey]
                            as Map;
                    attachedOverlay = DirectMcpComposerPromptOverlay(
                      key: ValueKey(approval['id']),
                      message: pendingDirectMcpPrompt,
                    );
                  } else if (pendingLibreChatAction != null) {
                    final messageId = pendingLibreChatPrompt!.id;
                    attachedOverlay = LibreChatComposerPromptOverlay(
                      key: ValueKey(
                        '$messageId\u0000${pendingLibreChatAction.actionId}',
                      ),
                      action: pendingLibreChatAction,
                      onResolve: ({decisions, answers}) =>
                          resolveLibreChatPendingAction(
                            composerRef,
                            messageId, pendingLibreChatAction.actionId,
                            decisions: decisions,
                            answers: answers,
                          ),
                    );
                  } else {
                    attachedOverlay = null;
                  }
                  final takesReplies = composerRef.watch(
                    activeConversationTakesRepliesProvider,
                  );
                  if (!takesReplies &&
                      isReadOnlySharedConversation(
                        activeConversation,
                        composerRef.watch(
                          currentUserProvider2.select((user) => user?.id),
                        ),
                      )) {
                    return ComposerNoticeArea(
                      child: _buildReadOnlyNotice(context),
                    );
                  }
                  final readOnlyHermesSource = watchHermesReadOnlySessionSource(
                    composerRef,
                    activeConversation,
                  );
                  if (readOnlyHermesSource != null) {
                    return ComposerNoticeArea(
                      child: HermesReadOnlySessionNotice(
                        source: readOnlyHermesSource,
                      ),
                    );
                  }
                  final hermesBot = chatHermesBotPresentation(
                    activeConversation,
                  );
                  final showModelName = composerRef.watch(
                    appSettingsProvider.select(
                      (settings) => settings.showModelNameInComposer,
                    ),
                  );
                  return ModernChatInput(
                    placeholder: showModelName
                        ? chatComposerPlaceholder(
                            AppLocalizations.of(context)!,
                            modelName: watchOpenChatModelName(
                              composerRef,
                              bot: hermesBot?.title,
                            ),
                          )
                        : null,
                    onSendMessage: _handleMessageSend,
                    onSendDraft: _handleDraftSend,
                    onCompareSend: _handleCompareSend,
                    enabled: debugCanSubmitChatMessageForTesting(
                      isLoadingConversation: isLoadingConversation,
                      isSavingTemporary: _isSavingTemporary,
                      isPreparingMessageSend: _messageSendAdmission.isHeld,
                    ),
                    bottomPadding: 0,
                    managesSystemKeyboardInset:
                        PlatformUiCapabilities.isAndroid,
                    composerTextInsertionTargetId:
                        chatComposerTextInsertionTargetId,
                    // The agent's plan sits above any prompt card, and
                    // its background work above both.
                    attachedOverlay: withHermesBackgroundWork(
                      withHermesPlan(
                        attachedOverlay,
                        plan: hermesPlan,
                        chatKey: activeConversationId,
                      ),
                      agents: hermesWork.agents,
                      processes: hermesWork.processes,
                    ),
                    onVoiceInput: null,
                    // A call stores what is said in it, and nothing of
                    // another person's chat is stored.
                    onVoiceCall: takesReplies ? null : _handleVoiceCall,
                    onFileAttachment: _handleFileAttachment,
                    onServerFileAttachment: _handleServerFileAttachment,
                    onImageAttachment: _handleImageAttachment,
                    onCameraCapture: () =>
                        _handleImageAttachment(fromCamera: true),
                    onWebAttachment: _promptAttachWebpage,
                    onPastedAttachments: _handlePastedAttachments,
                    nativePage: _nativePage,
                  );
                },
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// Replaces the composer while viewing another user's chat from a shared
  /// folder; the server rejects every write, so no input is offered.
  Widget _buildReadOnlyNotice(BuildContext context) {
    final theme = context.conduitTheme;
    final chat = ref.read(activeConversationProvider);
    final sharedLink = isSharedLinkChatId(chat?.id);
    final l10n = AppLocalizations.of(context)!;
    return Container(
      key: const ValueKey<String>('chat-read-only-notice'),
      margin: const EdgeInsets.symmetric(horizontal: Spacing.md),
      padding: const EdgeInsets.symmetric(
        horizontal: Spacing.md,
        vertical: Spacing.sm,
      ),
      decoration: BoxDecoration(
        color: theme.surfaceContainer,
        borderRadius: BorderRadius.circular(AppBorderRadius.card),
        border: Border.all(color: theme.cardBorder, width: BorderWidth.thin),
      ),
      child: Row(
        children: [
          Icon(
            context.usesCupertinoChrome
                ? CupertinoIcons.eye
                : Icons.visibility_outlined,
            size: IconSize.sm,
            color: theme.iconSecondary,
          ),
          const SizedBox(width: Spacing.sm),
          Expanded(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  sharedLink
                      ? openSharedLinkNoticeText(ref, l10n)
                      : readOnlyChatNotice(l10n, chat),
                  style: AppTypography.bodySmallStyle.copyWith(
                    color: theme.textSecondary,
                  ),
                ),
                if (sharedLink)
                  CloneSharedChatButton(
                    key: ValueKey(chat!.id),
                    chatId: chat.id,
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _resolvePersistedOpenWebUiPrompt(
    String ownerConversationId,
    OpenWebUiPendingToolPrompt pending,
    OpenWebUiToolCallAction action, {
    Map<String, dynamic>? answers,
  }) => resolvePersistedOpenWebUiPrompt(
    ref,
    ownerConversationId: ownerConversationId,
    pending: pending,
    action: action,
    answers: answers,
    isMounted: () => mounted,
  );

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final l10n = AppLocalizations.of(context)!;
    ref.watch(modelLogoCatalogRevisionProvider);
    ref.watch(knownFilesProvider);
    final selectedModel = ref.watch(
      selectedModelProvider.select((model) => model),
    );
    final voiceOverlay = ref.watch(
      chatVoiceModeControllerProvider.select(
        (voice) => (visible: _callShown(voice), collapsed: voice.isCollapsed),
      ),
    );
    final isLoadingConversation = ref.watch(isLoadingConversationProvider);
    final activeConversation = ref.watch(activeConversationProvider);
    final hermesBot = chatHermesBotPresentation(activeConversation);
    final formattedModelName = selectedModel != null
        ? displayNameForModel(selectedModel)
        : null;
    final modelLabel =
        hermesBot?.title ?? formattedModelName ?? l10n.chooseModel;
    final overlayStyle = theme.appBarTheme.systemOverlayStyle;

    // Whether the messages list can actually scroll (avoids showing button when not needed)
    // A pinned reply that runs on under the composer is scrollable content
    // even before the next full measurement says so.
    final canScroll =
        _hasScrollableTranscriptContent() ||
        (_pinnedTurnPlaced &&
            _timelineViewportController.liveDistanceFromLatest >
                _scrollButtonHideThreshold);

    // Focus composer on app startup once (minimal delay for layout to settle)
    if (!_didStartupFocus) {
      _didStartupFocus = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        ref.read(inputFocusTriggerProvider.notifier).increment();
      });
    }

    final chatBar = _buildAdaptiveChatAppBar(
      context: context,
      ref: ref,
      isLoadingConversation: isLoadingConversation,
      modelLabel: modelLabel,
      hermesBot: hermesBot,
    );

    Widget page = PopScope(
      canPop: false,
      onPopInvokedWithResult: (bool didPop, Object? result) {
        if (didPop) return;
        // The page over this one goes first, and nothing here with it.
        if (ref.read(chatOpeningProvider.notifier).leave()) return;

        // First, if any input has focus, clear focus and consume back press.
        handleChatBackNavigation(
          hasInputFocus: backClearsInputFocus(
            composerHasFocus: ref.read(composerHasFocusProvider),
          ),
          dismissInputFocus: _dismissComposerFocus,
          canNavigateBack: () => Navigator.of(context).canPop(),
          navigateBack: () => Navigator.of(context).pop(),
          openChatList: () =>
              returnFromUnlistedChat(context, ref) ||
              (ref.read(chatBackOpensListProvider) &&
                  openChatListForBack(context)),
          isAndroid: chatBackIsAndroid,
          exitApplication: SystemNavigator.pop,
        );
      },
      child: AdaptiveScaffold(
        resizeToAvoidBottomInset: chatResizeToAvoidBottomInset(
          isAndroid: PlatformUiCapabilities.isAndroid,
          isIOSAppOnMac: PlatformInfo.isIOSAppOnMac,
        ),
        // Replace Scaffold drawer with a tunable slide drawer for gentler snap behavior.
        drawerEnableOpenDragGesture: false,
        extendBodyBehindAppBar: true,
        appBar: chatBar.appBar,
        body: GestureDetector(
          behavior: HitTestBehavior.translucent,
          onTap: _dismissComposerFocus,
          child: Stack(
            children: [
              Positioned.fill(
                child: NativeContextMenuViewport(
                  bottomOverlay: voiceOverlay.visible ? _voiceOverlayKey : null,
                  padding: EdgeInsets.only(
                    top:
                        MediaQuery.viewPaddingOf(context).top +
                        conduitAdaptiveToolbarHeightOf(context),
                    bottom: math.max(0, _inputHeight - Spacing.xl),
                  ),
                  // Clear of a side safe area, as the bars are: a notch in
                  // landscape, or iPhone Duo's system bar strip.
                  child: Padding(
                    padding: EdgeInsets.only(
                      left: MediaQuery.viewPaddingOf(context).left,
                      right: MediaQuery.viewPaddingOf(context).right,
                    ),
                    // Under the native chat page the chat is not laid out
                    // twice: the transcript is built again when it goes.
                    child: (_nativePage?.covered ?? false)
                        ? const SizedBox.shrink()
                        : Consumer(
                            builder: (context, listRef, _) {
                              return RepaintBoundary(
                                child: _buildMessagesList(theme, listRef),
                              );
                            },
                          ),
                  ),
                ),
              ),
              Positioned(
                left: 0,
                right: 0,
                top: 0,
                child: _buildHeaderScrollEdge(context),
              ),
              Positioned(
                left: 0,
                right: 0,
                bottom: 0,
                child: _buildComposerScrollEdge(context),
              ),
              Positioned(
                bottom: _composerTopInset(context),
                left: 0,
                right: 0,
                child: ThemedSheets.hideNativeChromeWhileCovered(
                  child: Consumer(
                    builder: (context, scrollButtonRef, _) {
                      final hasMessages = scrollButtonRef.watch(
                        hasChatMessagesProvider,
                      );
                      final visible = showsWayToLatest(
                        requested: _showScrollToBottom,
                        hasScrollableContent: canScroll,
                        hasMessages: hasMessages,
                      );
                      return ChatScrollToLatestButton(
                        key: const ValueKey('scroll_to_bottom'),
                        visible: visible,
                        // Sending: gone in a blink, before the message
                        // rises past it.
                        quickExit: _wantsPinToTop && !_pinnedTurnPlaced,
                        dimension: _kScrollToLatestButtonSize,
                        child: AdaptiveTooltip(
                          message: l10n.scrollToBottom,
                          excludeFromSemantics: true,
                          child: _buildScrollToBottomButton(
                            context,
                            l10n.scrollToBottom,
                          ),
                        ),
                      );
                    },
                  ),
                ),
              ),
              Positioned(
                left: 0,
                right: 0,
                bottom: 0,
                child: _buildComposerSection(context),
              ),
              if (chatBar.railActions.isNotEmpty)
                Positioned.fill(
                  child: ThemedSheets.hideNativeChromeWhileCovered(
                    child: SystemBarStripRail(children: chatBar.railActions),
                  ),
                ),
              ChatVoiceModeOverlay(
                bottomOffset: _inputHeight,
                panelKey: _voiceOverlayKey,
              ),
            ],
          ),
        ),
      ),
    );
    page = _sendFlight.scope(
      context,
      page,
      currentMessageId: _currentMessageId,
    );
    if (overlayStyle != null) {
      page = AnnotatedRegion<SystemUiOverlayStyle>(
        value: overlayStyle,
        child: page,
      );
    }

    if (_nativePage case final nativePage?) {
      // The native page reads a chat by its id, which a shared one lacks.
      final chosen =
          ref.watch(nativeChatPageChosenProvider) &&
          !isSharedLinkChatId(activeConversation?.id);
      nativePage.update(
        chosen: chosen,
        facts: chosen
            ? _nativeChatFacts(
                context,
                activeConversation: activeConversation,
                selectedModel: selectedModel,
                modelLabel: modelLabel,
                hermesBot: hermesBot,
              )
            : null,
      );
      page = NativeChatPageCover(
        covered: nativePage.covered,
        color: context.conduitTheme.surfaceBackground,
        link: nativePage,
        needsFlutter: _nativePageNeedsFlutter,
        child: page,
      );
    }

    return ReadsFinishedAnswers(child: ChatReadingDirection(child: page));
  }

  /// What the native chat page shows, as this page's top bar works it out.
  NativeChatFacts _nativeChatFacts(
    BuildContext context, {
    required Conversation? activeConversation,
    required Model? selectedModel,
    required String modelLabel,
    required HermesBotChatPresentation? hermesBot,
  }) {
    final theme = context.conduitTheme;
    // Which answer reads and how, not each word it reaches.
    final speech = ref.watch(
      textToSpeechControllerProvider.select(
        (state) => (
          messageId: state.activeMessageId,
          status: state.status,
          initialized: state.initialized,
          available: state.available,
        ),
      ),
    );
    return NativeChatFacts(
      chatId: activeConversation?.id,
      title: nativeChatTitle(
        AppLocalizations.of(context)!,
        activeConversation,
      ),
      model: modelLabel,
      showsModel: shouldShowChatModelDropdown(
        selectedModel: selectedModel,
        isHermesOnly: ref.watch(hermesOnlyModeProvider),
        isHermesBot: hermesBot != null,
      ),
      readOnly:
          isReadOnlySharedConversation(
            activeConversation,
            ref.watch(currentUserProvider2.select((user) => user?.id)),
          ) ||
          watchHermesReadOnlySessionSource(ref, activeConversation) != null,
      temporary: openChatIsTemporary(ref.watch),
      hermes:
          (selectedModel != null && isHermesModel(selectedModel)) ||
          isNativeHermesConversation(activeConversation),
      answering: ref.watch(isChatStreamingProvider),
      responding: ref.watch(isChatRespondingProvider),
      temporaryAction: switch (_nativeBar?.actions.temporary) {
        ChatBarTemporaryAction.toggle =>
          PlatformNativeChatTemporaryAction.toggle,
        ChatBarTemporaryAction.save => PlatformNativeChatTemporaryAction.save,
        ChatBarTemporaryAction.none ||
        null => PlatformNativeChatTemporaryAction.none,
      },
      temporaryActionEnabled:
          _nativeBar?.actions.temporary == ChatBarTemporaryAction.save
          ? _temporarySavable
          : _nativeBar?.temporaryEnabled ?? false,
      computer: _nativeBar?.actions.computer ?? false,
      showsNewChat: _nativeBar?.actions.newChat ?? true,
      rightToLeft: Directionality.of(context) == TextDirection.rtl,
      languageTag: Localizations.maybeLocaleOf(context)?.toLanguageTag(),
      pageColor: theme.surfaceBackground.toARGB32(),
      pageTextColor: theme.textPrimary.toARGB32(),
      sendOnEnter: ref.watch(appSettingsProvider.select((s) => s.sendOnEnter)),
      regenerates: !ref.watch(activeChatUsesTerminalAgentProvider),
      deletes: _messagesDeletable(ref),
      inlineActions: ref.watch(
        appSettingsProvider.select((s) => s.inlineMessageActions),
      ),
      readAloudMessageId: speech.messageId,
      readAloud: nativeReadAloudOf(speech.status),
      readAloudUsable: !speech.initialized || speech.available,
      pasteOwner: _pasteOwner(),
    );
  }

  /// What this page does when the native chat page over it hands off: as
  /// its own top bar's buttons do.
  NativeChatPageHandOffs _nativeChatPageHandOffs(NativeChatPageLink link) =>
      NativeChatPageHandOffs(
        openSidebar: () {
          if (!mounted) return;
          final layout = SidebarDrawerControllerScope.maybeOf(context);
          if (layout != null && !layout.isOpen) layout.open();
        },
        dragSidebar: () {
          final drawer = NativeDrawer.instance;
          if (!mounted || drawer.isOpen) return false;
          drawer.dragStarted(Directionality.of(context));
          return true;
        },
        pickModel: () {
          if (mounted) unawaited(_openModelSelector(context));
        },
        newChat: () {
          if (mounted) _handleNewChat();
        },
        openSettings: () {
          if (mounted) openAppSettings(ref);
        },
        openComputer: () {
          if (mounted) unawaited(openComputerWorkspace(context, ref));
        },
        resolveChat: (chatId) =>
            mounted ? resolveNativeHandedChat(ref, chatId) : null,
        openChat: (chat) async {
          if (!mounted) return;
          await openSidebarConversation(context, ref, chat, page: false);
        },
        whereShown: () => whereFlutterShows(context, ref),
        applyDraft: (chatId, text) =>
            link.composer?.applyDraft(chatId, text) ?? false,
        openAttachments: () => link.composer?.openAttachments(),
        startDictation: () => link.composer?.startDictation(),
        stopDictation: () => link.composer?.stopDictation(),
        cancelDictation: () => unawaited(link.composer?.cancelDictation()),
        sendStarted: (send, chatId, {required queued}) =>
            link.composer?.sendStarted(send, chatId, queued: queued),
        sendSettled: (send, accepted) =>
            link.composer?.sendSettled(send, accepted),
        runAttachAction: (id) => link.composer?.runAttachAction(id),
        attachFiles: (paths, names, images, token) {
          if (!mounted) return;
          final owner = _nativePickOwner(token);
          // A picker reports once.
          _nativePicks.settle(token);
          unawaited(
            _attachNativePicks(paths, names, images: images, owner: owner),
          );
        },
        pasteImages: (paths, names, owner) {
          if (mounted) unawaited(_attachNativePaste(paths, names, owner));
        },
        removeAttachment: (key) {
          if (mounted) _removeTrayItem(key);
        },
        attachWebPage: (url, token) async {
          final owner = _nativePickOwner(token);
          if (!mounted || owner == null) {
            _nativePicks.settle(token);
            // Gone with its page: closed with nothing to say.
            return PlatformNativeChatWebPageRefusal(
              words: mounted
                  ? AppLocalizations.of(context)!.attachmentOwnerChanged
                  : '',
              retry: false,
            );
          }
          final refusal = await _attachWebPage(url, owner: owner);
          // Attached, or never again: the address is asked for no more.
          if (refusal == null || !refusal.retry) _nativePicks.settle(token);
          return refusal;
        },
        readAloud: (messageIds, version) {
          if (!mounted) return false;
          // What the answer's own footer reads, from the app's transcript,
          // by the id it reads by: its response's last row.
          final messages = ref.read(chatMessagesProvider);
          final text = readAloudTextOfMessages(
            [for (final message in messages) _words(message)],
            messageIds,
            version: version,
          );
          if (text.trim().isEmpty) return false;
          unawaited(
            ref
                .read(textToSpeechControllerProvider.notifier)
                .readShown(
                  messageId: messageIds.last,
                  owner: AnswerOwner.open(
                    ref.read,
                    writer: shownAnswerWriter(
                      messages,
                      messageIds.last,
                      version,
                    ),
                  ),
                  text: text,
                ),
          );
          return true;
        },
        stopReadAloud: () {
          if (mounted) {
            unawaited(ref.read(textToSpeechControllerProvider.notifier).stop());
          }
        },
        startVoiceCall: () {
          if (mounted) unawaited(_handleVoiceCall());
        },
        keepReadingPosition: _keepNativeReadingPosition,
      );

  /// The native page steps aside while the person reads at [anchor]: the
  /// transcript, built again as the page goes, opens there. With no
  /// [anchor] the person was at the latest message, and it opens there,
  /// wherever this page's own list was left.
  void _keepNativeReadingPosition(ChatScrollAnchor? place) {
    if (!mounted) return;
    // The native page names messages by the ids they have now.
    final anchor = place == null
        ? null
        : ChatScrollAnchor(
            messageId: _rowId(place.messageId),
            offsetWithinMessage: place.offsetWithinMessage,
            fractionWithinMessage: place.fractionWithinMessage,
          );
    // The native page had the scroll: a pin this page set before it came is
    // over, and would otherwise keep the list from following.
    _clearPinToTopAnchor(
      nextMode: anchor == null
          ? ChatTimelineScrollMode.followingLatest
          : ChatTimelineScrollMode.freeScrolling,
    );
    if (anchor == null) {
      _bottomAnchorController.resetForDetachedScroll();
      _timelineScrollMode = ChatTimelineScrollMode.followingLatest;
      _initialScrollAnchor = null;
      if (_lastConversationId case final id?) _savedPlaces.forget(id);
      return;
    }
    _leavesEnd();
    _timelineScrollMode = ChatTimelineScrollMode.freeScrolling;
    _initialScrollAnchor = anchor;
    _forgetOthersScrollAnchors();
    if (_lastConversationId case final id?) _savedPlaces.keep(id, anchor);
  }

  void _toggleResponsiveDrawer(BuildContext context) {
    final layout = SidebarDrawerControllerScope.maybeOf(context);
    if (layout == null) return;

    final isDrawerOpen = layout.isOpen;
    if (!isDrawerOpen) {
      _dismissComposerFocus();
    }
    layout.toggle();
  }

  bool _isOpeningModelSelector = false;

  /// Whether the pinned-model menu is up. The pill it hangs from keeps its
  /// label meanwhile, so this, not [_isOpeningModelSelector], rejects a
  /// second opening.
  bool _isModelMenuOpen = false;

  /// Opens the model picker. With [menuAnchor], the pill that was tapped, the
  /// account's pinned models come first as a native menu under it on iOS 26;
  /// its last item, or a tap with nothing pinned, opens the full list.
  Future<void> _openModelSelector(
    BuildContext context, {
    BuildContext? menuAnchor,
  }) async {
    // Model loading can take a moment on a cold cache. Show that on the
    // selector itself and reject overlapping taps instead of letting the
    // control look dead (#692).
    if (_isOpeningModelSelector ||
        _isModelMenuOpen ||
        ref.read(isLoadingConversationProvider)) {
      return;
    }
    setState(() => _isOpeningModelSelector = true);
    try {
      final loaded = await ref
          .read(nativeSheetHydrationServiceProvider)
          .loadModels();
      if (!mounted || !context.mounted) return;
      // A saved chat goes on only with its own backend: a LibreChat chat
      // takes only LibreChat's models, and no other chat takes them.
      final active = ref.read(activeConversationProvider);
      // The selected terminal's coding agents follow the account's models;
      // none are offered where an agent cannot answer.
      final others = chatPickerModels(active, loaded);
      // The iPhone's list can't take them later, as this app's own does, and
      // there is none to open yet without another model.
      final waits = Platform.isIOS || others.isEmpty;
      final agents = await readTerminalAgentModelsForPicker(
        ref,
        timeout: Duration(milliseconds: waits ? 3000 : 250),
      );
      if (!mounted || !context.mounted) return;
      final models = [...others, ...agents];
      if (models.isEmpty) {
        // The native picker opens on nothing: say why there is no list.
        AdaptiveSnackBar.show(
          context,
          message: AppLocalizations.of(context)!.noModelsAvailable,
          type: AdaptiveSnackBarType.warning,
        );
        return;
      }
      if (menuAnchor != null && menuAnchor.mounted) {
        final openFullList = await _showPinnedModelMenu(menuAnchor, models);
        if (!openFullList || !mounted || !context.mounted) return;
      }
      // Loaded: the pill shows its model again while the list is up, which a
      // short list's sheet leaves in view.
      setState(() => _isOpeningModelSelector = false);
      await _showModelDropdown(context, ref, models);
    } catch (error, stackTrace) {
      DebugLogger.error(
        'model-load-failed',
        scope: 'chat/model-selector',
        error: error,
        stackTrace: stackTrace,
      );
      if (!mounted || !context.mounted) return;
      AdaptiveSnackBar.show(
        context,
        message: AppLocalizations.of(context)!.failedToLoadModels,
        type: AdaptiveSnackBarType.error,
      );
    } finally {
      if (mounted) {
        setState(() => _isOpeningModelSelector = false);
      }
    }
  }

  /// The chat's top bar, and the actions it leaves to iPhone Duo's system
  /// bar strip while the page reaches it.
  ({AdaptiveAppBar appBar, List<Widget> railActions}) _buildAdaptiveChatAppBar({
    required BuildContext context,
    required WidgetRef ref,
    required bool isLoadingConversation,
    required String modelLabel,
    required HermesBotChatPresentation? hermesBot,
  }) {
    final activeConversation = ref.watch(activeConversationProvider);
    final sharedLink = isSharedLinkChatId(activeConversation?.id);
    final words = watchChatHeaderWords(ref, AppLocalizations.of(context)!);
    modelLabel = words.alone ?? words.ownModel ?? modelLabel;
    // The chat being opened is not the bot's below it.
    if (isLoadingConversation) hermesBot = null;
    final isTemporary = openChatIsTemporary(ref.watch);
    final hasMessages = ref.watch(hasChatMessagesProvider);
    final hasSettledConversation = chatConversationSettled(
      conversation: activeConversation,
      temporary: isTemporary,
    );
    // Through a first send the bar keeps the new chat's actions until the
    // conversation exists, then changes once to the chat's own.
    final holdsNewChatActions = _syncNewChatActionsHold(
      hasMessages: hasMessages,
      hasSettledConversation: hasSettledConversation,
    );
    // While held, the actions are a new chat's: no conversation, no messages.
    final actionsConversation = holdsNewChatActions ? null : activeConversation;
    final tintColor = context.conduitTheme.textPrimary;
    final controlExtent = conduitScaledControlExtent(context);
    final selectedModel = ref.watch(selectedModelProvider);
    final isHermes =
        (selectedModel != null && isHermesModel(selectedModel)) ||
        isNativeHermesConversation(activeConversation);
    final bar = chatBarActions(
      chat: activeConversation,
      hasMessages: hasMessages,
      held: holdsNewChatActions,
      temporary: isTemporary,
      temporaryChatEnforced: ref.watch(temporaryChatEnforcedProvider),
      temporaryChatAllowed: mayStartTemporaryChat(ref.watch, selectedModel),
      hermes: isHermes,
      libreChat:
          (selectedModel != null && isLibreChatModel(selectedModel)) ||
          isLibreChatConversation(actionsConversation),
      reservedDirect:
          selectedModel != null && hasReservedDirectIdentity(selectedModel),
      computerAvailable: !sharedLink && ref.watch(computerAvailableProvider),
    );
    // The switch stays inert until its chat exists, however long that takes,
    // even after the bar's hold.
    final temporaryToggleLocked = bar.temporaryLocked;
    // The native page's bar shows the same, from this build's facts.
    _nativeBar = (
      actions: bar,
      temporaryEnabled: !temporaryToggleLocked || holdsNewChatActions,
    );
    final showConnectionIssue =
        !isHermes &&
        ref.watch(liveConnectionDisconnectedProvider).value == true;
    final inRail = systemBarStripEdgeOf(context) != null;
    // On the cover display the sidebar button joins the page's buttons in
    // the strip; on the inner one it stays at the top of the page.
    final sidebarInRail =
        inRail &&
        MediaQuery.sizeOf(context).shortestSide < persistentSidebarBreakpoint;
    // The cover display held sideways leaves the strip room for one button
    // beside the sidebar's above the sections: the rest go into More.
    final shortStrip =
        sidebarInRail &&
        MediaQuery.sizeOf(context).height < persistentSidebarBreakpoint;
    ({String label, bool enabled})? overflowModel;
    List<_ChatToolbarActionDescriptor> buildActions({bool compact = false}) =>
        _buildAdaptiveToolbarActions(
          context: context,
          activeConversation: actionsConversation,
          bar: bar,
          isTemporary: isTemporary,
          temporaryToggleLocked: temporaryToggleLocked,
          newChatActionsHeld: holdsNewChatActions,
          compact: compact,
          overflowModel: overflowModel,
        );
    var actionDescriptors = buildActions(compact: shortStrip);
    // On iOS 26 the trailing actions share one glass capsule, as the
    // sidebar's do.
    bool groupsActions() =>
        conduitSupportsNativeGlass() &&
        actionDescriptors.isNotEmpty &&
        actionDescriptors.length <= 3;
    double trailingWidth() {
      if (inRail) return 0;
      final count = actionDescriptors.length;
      final actionsWidth = count == 0
          ? 0.0
          : groupsActions()
          ? conduitToolbarClusterWidth(context, count)
          : count * controlExtent + (count - 1) * Spacing.sm;
      final connectionWidth = showConnectionIssue
          ? controlExtent + (count > 0 ? Spacing.sm : 0)
          : 0.0;
      return actionsWidth + connectionWidth;
    }

    // The pill sits at the leading edge, right after the sidebar button, so
    // a chat's title has all the room up to the trailing actions rather
    // than twice the room from the centre line to the nearer control. On
    // iOS it keeps the bar's least gap from the controls on either side;
    // Material sizes it from the number of actions.
    double modelWidth() {
      if (PlatformInfo.isIOS) {
        final room =
            conduitAdaptiveToolbarWidthOf(context) -
            2 * Spacing.inputPadding -
            (sidebarInRail ? 0 : controlExtent) -
            trailingWidth() -
            2 * kConduitBarTitleGap;
        return room
            .clamp(0.0, kConduitAdaptiveToolbarMaxModelSelectorWidth)
            .toDouble();
      }
      return resolveConduitAdaptiveLeadingPillWidth(
        context,
        trailingActionCount:
            actionDescriptors.length + (showConnectionIssue ? 1 : 0),
        maxWidth: kConduitAdaptiveToolbarMaxModelSelectorWidth,
      );
    }

    var maxModelWidth = modelWidth();
    // Keep the model picker while preserving secondary actions in More.
    if (maxModelWidth < controlExtent) {
      actionDescriptors = buildActions(compact: true);
      maxModelWidth = modelWidth();
    }
    // Hide the picker only for a true single-agent Hermes-only install. Mixed
    // setups must retain a way to switch back to an OpenWebUI model.
    final showModelDropdown =
        !sharedLink &&
        shouldShowChatModelDropdown(
          selectedModel: selectedModel,
          isHermesOnly: ref.watch(hermesOnlyModeProvider),
          isHermesBot: hermesBot != null,
        );
    if (showModelDropdown && maxModelWidth < TouchTarget.minimum) {
      overflowModel = (
        label: modelLabel,
        enabled: !isLoadingConversation && !_isOpeningModelSelector,
      );
      actionDescriptors = buildActions(compact: true);
      maxModelWidth = 0;
    }
    final title = _buildChatToolbarTitle(
      context: context,
      isLoadingConversation: isLoadingConversation,
      modelLabel: modelLabel,
      maxModelWidth: maxModelWidth,
      showModelDropdown: showModelDropdown,
      hermesBot: hermesBot,
      hermesBotActive: hermesBot != null && ref.watch(isChatStreamingProvider),
      plain: inRail,
    );
    final actionWidgets = buildConduitAdaptiveToolbarActionWidgets([
      if (showConnectionIssue) const LiveConnectionButton(),
      for (final action in actionDescriptors) action.widget,
    ]);
    final cupertinoTrailing = groupsActions()
        ? Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (showConnectionIssue) ...[
                const LiveConnectionButton(),
                const SizedBox(width: Spacing.sm),
              ],
              ConduitToolbarActionCluster(
                key: const ValueKey('chat-toolbar-actions'),
                items: [
                  for (final action in actionDescriptors) action.clusterItem,
                ],
              ),
            ],
          )
        : Row(mainAxisSize: MainAxisSize.min, children: actionWidgets);
    final sidebarButton = ConduitAdaptiveAppBarIconButton(
      key: const ValueKey('chat-sidebar-toggle'),
      // iOS shows a sidebar with "sidebar.left"; three lines read as a
      // web menu. Material keeps its own menu glyph.
      icon: Platform.isIOS ? CupertinoIcons.sidebar_left : Icons.menu,
      iosSymbol: 'sidebar.left',
      semanticLabel: AppLocalizations.of(context)!.sidebarButtonLabel,
      onPressed: () => _toggleResponsiveDrawer(context),
      iconColor: tintColor,
    );
    final appBar = buildConduitCenteredAdaptiveAppBar(
      context: context,
      tintColor: tintColor,
      leading:
          unlistedChatBackButton(context, ref, iconColor: tintColor) ??
          (sidebarInRail ? const SizedBox.shrink() : sidebarButton),
      title: title,
      actions: inRail ? const [] : actionWidgets,
      cupertinoTrailing: inRail ? null : cupertinoTrailing,
      // The pill starts beside the sidebar button, leaving the title room.
      centerTitle: false,
      // The chat places its own buttons in the strip.
      stripPlacement: false,
    );
    return (
      appBar: appBar,
      railActions: [
        if (inRail) ...[
          if (sidebarInRail) sidebarButton,
          if (showConnectionIssue) const LiveConnectionButton(),
          // As the bar groups them in one capsule, down the strip.
          if (groupsActions())
            ConduitToolbarActionCluster(
              key: const ValueKey('chat-strip-actions'),
              axis: Axis.vertical,
              items: [
                for (final action in actionDescriptors) action.clusterItem,
              ],
            )
          else
            for (final action in actionDescriptors) action.widget,
        ],
      ],
    );
  }

  /// The chat's title over the model; none where it is the bar's one line.
  String? _barTitleAboveModel() {
    final words = watchChatHeaderWords(ref, AppLocalizations.of(context)!);
    if (words.alone != null) return null;
    return chatHeaderTitle(ref.watch(activeConversationProvider)?.title);
  }

  Widget _buildChatToolbarTitle({
    required BuildContext context,
    required bool isLoadingConversation,
    required String modelLabel,
    required double maxModelWidth,
    required bool showModelDropdown,
    required HermesBotChatPresentation? hermesBot,
    required bool hermesBotActive,
    bool plain = false,
  }) {
    if (plain && hermesBot == null) {
      return Builder(
        builder: (titleContext) => _StripChatTitle(
          title: _barTitleAboveModel(),
          modelLabel: modelLabel,
          maxWidth: maxModelWidth,
          showChevron: showModelDropdown,
          // As the pill: no picker where model selection is hidden.
          onPressed:
              !showModelDropdown ||
                  isLoadingConversation ||
                  _isOpeningModelSelector
              ? null
              : () => _openModelSelector(context, menuAnchor: titleContext),
        ),
      );
    }
    if (hermesBot != null) {
      return _HermesBotToolbarTitle(
        bot: hermesBot,
        maxWidth: maxModelWidth,
        active: hermesBotActive,
      );
    }
    final l10n = AppLocalizations.of(context)!;
    final isUnknown = watchChatHeaderWords(ref, l10n).isUnknown;
    return Builder(
      builder: (pillContext) => ConduitAdaptiveAppBarModelSelector(
        label: modelLabel,
        maxWidth: maxModelWidth,
        isLoading: isUnknown || _isOpeningModelSelector,
        showChevron: showModelDropdown,
        title: _barTitleAboveModel(),
        showsTitle: _headerShowsTitle,
        onPressed: () => _openModelSelector(context, menuAnchor: pillContext),
      ),
    );
  }

  /// Shows the account's pinned models as a native menu under [anchor], the
  /// model pill, with the chat's model checked and "All models…" last.
  /// Returns whether the full model list should open instead: when that item
  /// is chosen, or when there is no menu to show (no pinned model that is
  /// offered now, or no native menu on this platform).
  Future<bool> _showPinnedModelMenu(
    BuildContext anchor,
    List<Model> models,
  ) async {
    final pinned = availablePinnedModels(
      models: models,
      pinnedModelIds: ref.read(effectivePinnedModelIdsProvider),
    );
    if (pinned.isEmpty || !AdaptiveAnchoredMenu.canShow(anchor)) return true;

    const allModelsId = '\u0000all-models';
    final selectedId = ref.read(selectedModelProvider)?.id;
    // The chat and account the menu opens for: a pick is only for them.
    final pickTarget = captureChatModelPickTarget(ref);
    final allModelsLabel = AppLocalizations.of(context)!.modelMenuAllModels;
    String labelOf(Model model) {
      final name = displayNameForModel(model);
      return name.isEmpty ? model.id : name;
    }

    // The menu hangs from the pill, which keeps its label while it is up.
    setState(() {
      _isOpeningModelSelector = false;
      _isModelMenuOpen = true;
    });
    final String? choice;
    try {
      choice = await AdaptiveAnchoredMenu.show(
        anchorContext: anchor,
        items: [
          for (final model in pinned)
            AdaptiveAnchoredMenuItem(
              id: model.id,
              label: labelOf(model),
              checked: model.id == selectedId,
            ),
          AdaptiveAnchoredMenuItem(
            id: allModelsId,
            label: allModelsLabel,
            sfSymbol: 'square.stack.3d.up',
            startsSection: true,
          ),
        ],
      );
    } finally {
      _isModelMenuOpen = false;
    }
    if (!mounted) return false;
    if (choice == allModelsId) {
      setState(() => _isOpeningModelSelector = true);
      return true;
    }
    for (final model in pinned) {
      if (model.id != choice) continue;
      applyChatModelPick(ref, model, target: pickTarget);
      break;
    }
    return false;
  }

  /// Whether the bar keeps a new chat's actions through its first send, and
  /// starts or ends the hold's deadline to match. Called from build.
  bool _syncNewChatActionsHold({
    required bool hasMessages,
    required bool hasSettledConversation,
  }) {
    if (!hasMessages || hasSettledConversation) {
      _newChatActionsHoldTimer?.cancel();
      _newChatActionsHoldTimer = null;
      _newChatActionsHoldExpired = false;
      return false;
    }
    _newChatActionsHoldTimer ??= Timer(kChatHeaderNewChatActionsHold, () {
      if (!mounted) return;
      setState(() => _newChatActionsHoldExpired = true);
    });
    return chatHeaderHoldsNewChatActions(
      hasMessages: hasMessages,
      hasSettledConversation: hasSettledConversation,
      holdExpired: _newChatActionsHoldExpired,
    );
  }

  List<_ChatToolbarActionDescriptor> _buildAdaptiveToolbarActions({
    required BuildContext context,
    required Conversation? activeConversation,
    required ChatBarActions bar,
    required bool isTemporary,
    bool temporaryToggleLocked = false,
    bool newChatActionsHeld = false,
    bool compact = false,
    ({String label, bool enabled})? overflowModel,
  }) {
    final actions = <_ChatToolbarActionDescriptor>[];
    final defaultTint = context.conduitTheme.textPrimary;

    final temporaryAction = _buildTemporaryChatToolbarAction(
      context: context,
      action: bar.temporary,
      isTemporary: isTemporary,
      tintColor: defaultTint,
      locked: temporaryToggleLocked,
      held: newChatActionsHeld,
    );
    if (temporaryAction != null) {
      actions.add(temporaryAction);
    }

    final computerAction = bar.computer
        ? _buildComputerToolbarAction(context: context, tintColor: defaultTint)
        : null;
    if (computerAction != null) {
      actions.add(computerAction);
    }

    if (bar.newChat) {
      actions.add(
        _buildChatToolbarIconAction(
          id: 'new-chat',
          icon: Platform.isIOS ? CupertinoIcons.create : Icons.add_comment,
          accessibilityLabel: AppLocalizations.of(context)!.newChat,
          tintColor: defaultTint,
          onPressed: _handleNewChat,
        ),
      );
    }

    final overflowButton = _buildChatToolbarOverflowAction(
      context: context,
      activeConversation: activeConversation,
      tintColor: defaultTint,
      collapsedActions: compact ? List.of(actions) : const [],
      overflowModel: overflowModel,
    );
    if (compact) actions.clear();
    if (overflowButton != null) {
      actions.add(overflowButton);
    }

    return actions;
  }

  _ChatToolbarActionDescriptor _buildChatToolbarIconAction({
    required String id,
    required IconData icon,
    required String accessibilityLabel,
    required Color tintColor,
    required VoidCallback? onPressed,
    String? iosSymbol,
    Key? key,
  }) {
    final symbol = conduitToolbarSfSymbolForIcon(icon, iosSymbol: iosSymbol);
    assert(symbol != null);
    return _ChatToolbarActionDescriptor(
      id: id,
      icon: icon,
      widget: ConduitAdaptiveAppBarIconButton(
        key: key,
        icon: icon,
        iosSymbol: symbol,
        iconColor: tintColor,
        semanticLabel: accessibilityLabel,
        onPressed: onPressed,
      ),
      nativeAction: ConduitNativeToolbarAction(
        iosSymbol: symbol!,
        accessibilityLabel: accessibilityLabel,
        tintColor: tintColor,
        enabled: onPressed != null,
        onPressed: onPressed,
      ),
    );
  }

  /// Opens the live Desktop or Browser of the chat's terminal. Shown whenever
  /// the selected terminal offers one; discovering that never starts it.
  _ChatToolbarActionDescriptor _buildComputerToolbarAction({
    required BuildContext context,
    required Color tintColor,
  }) {
    return _buildChatToolbarIconAction(
      id: 'computer',
      key: const ValueKey('chat-computer-button'),
      icon: Platform.isIOS
          ? CupertinoIcons.desktopcomputer
          : Icons.desktop_windows_outlined,
      // The outline display, in the header glyphs' one outline family; the
      // filled desktopcomputer screen read heavier than its neighbours.
      iosSymbol: 'display',
      accessibilityLabel: AppLocalizations.of(context)!.computerTitle,
      tintColor: tintColor,
      onPressed: () {
        _dismissComposerFocus();
        unawaited(openComputerWorkspace(context, ref));
      },
    );
  }

  /// The temporary chat switch, turned on or off as the bar's does.
  void _setTemporaryChat(bool value) {
    if (!mounted) return;
    final current = ref.read(temporaryChatEnabledProvider);
    if (value == current) return;
    ConduitHaptics.selectionClick();
    ref.read(temporaryChatEnabledProvider.notifier).set(value);
    if (value) {
      // The empty state explains it on screen; say it aloud too.
      SemanticsService.sendAnnouncement(
        View.of(context),
        AppLocalizations.of(context)!.temporaryChatTooltip,
        Directionality.of(context),
      );
    }
  }

  _ChatToolbarActionDescriptor? _buildTemporaryChatToolbarAction({
    required BuildContext context,
    required ChatBarTemporaryAction action,
    required bool isTemporary,
    required Color tintColor,
    bool locked = false,
    bool held = false,
  }) {
    if (action == ChatBarTemporaryAction.none) return null;

    if (action == ChatBarTemporaryAction.save) {
      return _buildChatToolbarIconAction(
        id: 'save-chat',
        icon: Platform.isIOS ? CupertinoIcons.arrow_down_doc : Icons.save_alt,
        accessibilityLabel: AppLocalizations.of(context)!.saveChat,
        tintColor: tintColor,
        onPressed: _temporarySavable ? _saveTemporaryChat : null,
      );
    }

    final l10n = AppLocalizations.of(context)!;
    return _buildChatToolbarIconAction(
      id: 'temporary-chat',
      icon: isTemporary
          ? (Platform.isIOS ? CupertinoIcons.eye_slash : Icons.visibility_off)
          : (Platform.isIOS ? CupertinoIcons.eye : Icons.visibility_outlined),
      // A dashed circle reads as "not kept", and fills while it is on. It
      // matches the regular weight of the other bar glyphs, where the eye
      // was heavier and read as "show/hide".
      iosSymbol: temporaryChatToolbarSymbol(isTemporary: isTemporary),
      accessibilityLabel: UiUtils.temporaryChatLabel(l10n, on: isTemporary),
      tintColor: tintColor,
      // A tap turns it on or off at once. Until the first message's chat
      // exists the toggle no longer changes the chat, whose send has already
      // read it. Through the bar's hold it keeps looking enabled, so the bar
      // does not flicker before it changes to the chat's actions; past the
      // hold, while the chat is still on its way, it shows as disabled.
      onPressed: !locked
          ? () => _setTemporaryChat(!ref.read(temporaryChatEnabledProvider))
          : held
          ? () {}
          : null,
    );
  }

  _ChatToolbarActionDescriptor? _buildChatToolbarOverflowAction({
    required BuildContext context,
    required Conversation? activeConversation,
    required Color tintColor,
    List<_ChatToolbarActionDescriptor> collapsedActions = const [],
    ({String label, bool enabled})? overflowModel,
  }) {
    final items = <AdaptivePopupMenuEntry>[];
    final callbacks = <Future<void> Function()>[];
    final nativeItems = <ConduitNativeToolbarMenuItem>[];

    void addItem({
      required String label,
      required Object icon,
      String? iosSymbol,
      bool isDestructive = false,
      bool enabled = true,
      required Future<void> Function() onSelected,
    }) {
      final index = callbacks.length;
      callbacks.add(onSelected);
      items.add(
        AdaptivePopupMenuItem<int>(
          value: index,
          label: label,
          icon: icon,
          isDestructive: isDestructive,
          enabled: enabled,
        ),
      );
      nativeItems.add(
        ConduitNativeToolbarMenuItem(
          label: label,
          iosSymbol: iosSymbol,
          isDestructive: isDestructive,
          enabled: enabled,
          onSelected: () => unawaited(onSelected()),
        ),
      );
    }

    if (overflowModel case final model?) {
      addItem(
        label: '${AppLocalizations.of(context)!.chooseModel}: ${model.label}',
        icon: conduitAdaptivePopupMenuIcon(
          iosSymbol: 'square.stack.3d.up',
          materialIcon: Icons.smart_toy_outlined,
        ),
        iosSymbol: 'square.stack.3d.up',
        enabled: model.enabled,
        onSelected: () => _openModelSelector(context),
      );
    }
    for (final descriptor in collapsedActions) {
      final action = descriptor.nativeAction;
      addItem(
        label: action.accessibilityLabel,
        icon: conduitAdaptivePopupMenuIcon(
          iosSymbol: action.iosSymbol,
          materialIcon: descriptor.icon!,
        ),
        iosSymbol: action.iosSymbol,
        enabled: action.enabled,
        onSelected: () async => action.onPressed?.call(),
      );
    }

    final conversationActions =
        activeConversation != null &&
            !isUnstoredChat(activeConversation) &&
            // Pin/rename/move/delete all fail server-side on another user's
            // chat (shared folder).
            !isReadOnlySharedConversation(
              activeConversation,
              ref.read(currentUserProvider2)?.id,
            )
        ? buildConversationActions(
            context: context,
            ref: ref,
            conversation: activeConversation,
          )
        : const <ConduitContextMenuAction>[];
    void addConversationAction(ConduitContextMenuAction action) {
      addItem(
        label: action.label,
        icon: _chatToolbarConversationActionIcon(action),
        iosSymbol: action.sfSymbol,
        isDestructive: action.destructive,
        onSelected: () async {
          action.onBeforeClose?.call();
          await action.onSelected();
        },
      );
    }

    _addChatMoreItems(
      context,
      activeConversation: activeConversation,
      conversationActions: conversationActions,
      addItem: addItem,
      addConversationAction: addConversationAction,
    );

    if (items.isEmpty) {
      return null;
    }

    return _ChatToolbarActionDescriptor(
      id: 'more',
      widget: ConduitAdaptiveToolbarOverflowButton<int>(
        tintColor: tintColor,
        materialIcon: Icons.more_vert,
        items: items,
        onSelected: (index) {
          if (index < 0 || index >= callbacks.length) {
            return;
          }
          unawaited(callbacks[index]());
        },
      ),
      nativeAction: ConduitNativeToolbarAction(
        iosSymbol: 'ellipsis',
        accessibilityLabel: AppLocalizations.of(context)!.more,
        tintColor: tintColor,
        menuItems: nativeItems,
      ),
    );
  }

  Object _chatToolbarConversationActionIcon(ConduitContextMenuAction action) {
    final sfSymbol = action.sfSymbol;
    if (sfSymbol != null) {
      return conduitAdaptivePopupMenuIcon(
        iosSymbol: sfSymbol,
        materialIcon: action.materialIcon,
      );
    }
    return Platform.isIOS ? action.cupertinoIcon : action.materialIcon;
  }

  // Removed legacy save-before-leave hook; server manages chat state via background pipeline.

  Future<void> _showModelDropdown(
    BuildContext context,
    WidgetRef ref,
    List<Model> models,
  ) async {
    // Ensure keyboard is closed before presenting modal
    final hadFocus = ref.read(composerHasFocusProvider);
    _dismissComposerFocus();

    Future<void> restoreFocusIfNeeded() async {
      if (!mounted) return;
      if (hadFocus) {
        // Re-enable autofocus and bump trigger to restore composer focus + IME
        try {
          ref.read(composerAutofocusEnabledProvider.notifier).set(true);
        } catch (_) {}
        final cur = ref.read(inputFocusTriggerProvider);
        ref.read(inputFocusTriggerProvider.notifier).set(cur + 1);
      }
    }

    if (Platform.isIOS) {
      // The native picker stays up while another chat can open under it.
      final pickTarget = captureChatModelPickTarget(ref);
      try {
        final selectedId = await ref
            .read(nativeSheetHydrationServiceProvider)
            .presentModelSelector(
              context,
              title: AppLocalizations.of(context)!.chooseModel,
              selectedModelId: ref.read(selectedModelProvider)?.id,
              models: models,
              allowsPinning: true,
              includeModelControls: true,
              rethrowErrors: true,
            );
        if (!mounted) return;
        if (selectedId != null) {
          Model? selected;
          for (final model in models) {
            if (model.id == selectedId) {
              selected = model;
              break;
            }
          }
          if (selected != null) {
            applyChatModelPick(ref, selected, target: pickTarget);
          }
        }
        await restoreFocusIfNeeded();
        return;
      } catch (_) {
        if (!mounted) {
          return;
        }
      }
    }

    if (!context.mounted) return;

    await ThemedSheets.showCustom<void>(
      context: context,
      routeSettings: const ClosesForChat(),
      isScrollControlled: true,
      builder: (context) => ModelSelectorSheet(
        models: models,
        joinedByAgents: true,
      ),
    );
    await restoreFocusIfNeeded();
  }
}

/// The composer's placeholder for a chat: "Ask" and the name of the model
/// (or Hermes bot) it talks to, on one line and cut short past
/// [kChatComposerPlaceholderMaxNameLength] characters. Null when there is
/// no name, so the composer keeps its own "Ask Conduit".
@visibleForTesting
String? chatComposerPlaceholder(
  AppLocalizations l10n, {
  required String? modelName,
}) {
  final shown = composerPlaceholderName(modelName);
  return shown == null ? null : l10n.messageHintTextForModel(shown);
}

/// The chat title the header shows once the transcript scrolls under it,
/// or `null` while the chat has no real title yet.
@visibleForTesting
String? chatHeaderTitle(String? title) {
  if (title == null || isPlaceholderChatTitle(title)) return null;
  return shownChatNameOf(title).trim();
}

/// The title the native chat page shows, which says "Untitled" itself where it
/// is given none: only without a chat.
@visibleForTesting
String? nativeChatTitle(AppLocalizations l10n, Conversation? chat) =>
    chat == null ? null : chatTitleText(l10n, chat.title).trim();

/// Whether the header should name the chat: once the first message has
/// slipped under the bar, or older messages wait above. Hysteresis keeps a
/// resting scroll from flickering the title in and out.
///
/// A transcript that fits on one screen never brings the title in: nothing
/// can be under the bar, and a first turn that is still settling into place
/// (its pinned end space reports a scroll offset) must not flash the title.
///
/// Once shown, only a scroll back to the top takes it away. While a sent
/// turn settles under the bar the transcript can read as fitting for a
/// while (the viewport grows as the keyboard leaves, and its scroll extent
/// catches up later), and the title must not blink out and back meanwhile.
/// The page clears [currentlyShowing] whenever it changes chats.
@visibleForTesting
bool chatHeaderShowsTitle({
  required double scrolledFromTop,
  required bool currentlyShowing,
  bool contentOverflowsViewport = true,
}) {
  if (currentlyShowing) return scrolledFromTop > 8.0;
  if (!contentOverflowsViewport) return false;
  return scrolledFromTop > 20.0;
}

@immutable
class _ChatListStableLayoutSignature {
  const _ChatListStableLayoutSignature(this.value);

  final String value;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is _ChatListStableLayoutSignature && other.value == value;

  @override
  int get hashCode => value.hashCode;
}

@immutable
class _ChatListStableLayoutCacheKey {
  const _ChatListStableLayoutCacheKey({
    required this.signature,
    required this.models,
    required this.apiService,
    required this.directModelRegistryRevision,
    required this.modelLogoCatalogRevision,
    required this.hermesBot,
  });

  final _ChatListStableLayoutSignature signature;
  final List<Model>? models;
  final ApiService? apiService;
  final int directModelRegistryRevision;
  final int modelLogoCatalogRevision;
  final HermesBotChatPresentation? hermesBot;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is _ChatListStableLayoutCacheKey &&
          signature == other.signature &&
          identical(models, other.models) &&
          identical(apiService, other.apiService) &&
          directModelRegistryRevision == other.directModelRegistryRevision &&
          modelLogoCatalogRevision == other.modelLogoCatalogRevision &&
          hermesBot == other.hermesBot;

  @override
  int get hashCode => Object.hash(
    signature,
    identityHashCode(models),
    identityHashCode(apiService),
    directModelRegistryRevision,
    modelLogoCatalogRevision,
    hermesBot,
  );
}

final class _ChatListStableLayoutCache {
  _ChatListStableLayoutMetadata? _metadata;
  _ChatListStableLayoutCacheKey? _key;
  List<ChatMessage>? _messages;
  List<Model>? _models;
  ApiService? _apiService;
  int? _directModelRegistryRevision;
  int? _modelLogoCatalogRevision;
  HermesBotChatPresentation? _hermesBot;
  bool? _followsUnloadedRows;
  int _signatureBuildCount = 0;

  void invalidate() {
    _metadata = null;
    _key = null;
    _messages = null;
    _models = null;
    _apiService = null;
    _directModelRegistryRevision = null;
    _modelLogoCatalogRevision = null;
    _hermesBot = null;
    _followsUnloadedRows = null;
  }

  _ChatListStableLayoutMetadata resolve({
    required List<ChatMessage> messages,
    required List<Model>? models,
    required ApiService? apiService,
    required DirectModelRegistry directModelRegistry,
    HermesBotChatPresentation? hermesBot,
    bool followsUnloadedRows = false,
  }) {
    final cached = _metadata;
    final registryRevision = directModelRegistry.revision;
    final logoCatalogRevision = ModelLogos.revision.value;
    // Scroll callbacks and other chrome-only rebuilds reuse the immutable
    // Riverpod message list. Return before constructing the O(messages ×
    // versions) structural signature in that overwhelmingly common path.
    if (cached != null &&
        identical(_messages, messages) &&
        identical(_models, models) &&
        identical(_apiService, apiService) &&
        _directModelRegistryRevision == registryRevision &&
        _modelLogoCatalogRevision == logoCatalogRevision &&
        _hermesBot == hermesBot &&
        _followsUnloadedRows == followsUnloadedRows) {
      return cached;
    }

    _signatureBuildCount += 1;
    final nextKey = _ChatListStableLayoutCacheKey(
      signature: _buildChatListStableLayoutSignature(
        messages,
        followsUnloadedRows: followsUnloadedRows,
      ),
      models: models,
      apiService: apiService,
      directModelRegistryRevision: registryRevision,
      modelLogoCatalogRevision: logoCatalogRevision,
      hermesBot: hermesBot,
    );
    _messages = messages;
    _models = models;
    _apiService = apiService;
    _directModelRegistryRevision = registryRevision;
    _modelLogoCatalogRevision = logoCatalogRevision;
    _hermesBot = hermesBot;
    _followsUnloadedRows = followsUnloadedRows;
    if (cached != null && _key == nextKey) return cached;

    final next = _buildChatListStableLayoutMetadata(
      messages: messages,
      models: models,
      apiService: apiService,
      directModelRegistry: directModelRegistry,
      hermesBot: hermesBot,
      followsUnloadedRows: followsUnloadedRows,
    );
    _metadata = next;
    _key = nextKey;
    return next;
  }

  int get debugSignatureBuildCount => _signatureBuildCount;
}

@immutable
class _ChatListStableLayoutMetadata {
  const _ChatListStableLayoutMetadata({
    required this.rows,
    required this.indexByMessageId,
  });

  final List<ChatRowLayoutMetadata> rows;
  final Map<String, int> indexByMessageId;
}

_ChatListStableLayoutSignature _buildChatListStableLayoutSignature(
  List<ChatMessage> messages, {
  bool followsUnloadedRows = false,
}) {
  // Older rows not loaded yet change how the first answer is grouped.
  final buffer = StringBuffer(followsUnloadedRows ? '<\u0000' : '');
  for (final (index, message) in messages.indexed) {
    buffer
      ..write(message.id)
      ..write('\u0000')
      ..write(message.role)
      ..write(answerGoesAgain(messages, index) ? '' : '!')
      ..write('\u0000')
      ..write(message.model ?? '')
      ..write('\u0000')
      ..write(messageModelName(message) ?? '')
      ..write('\u0000')
      ..write(message.attachmentIds?.length ?? 0)
      ..write('\u0000')
      ..write(message.files?.length ?? 0)
      ..write('\u0000')
      ..write(message.embeds?.length ?? 0)
      ..write('\u0000')
      ..write(message.output?.length ?? 0)
      ..write('\u0000')
      ..write(message.statusHistory.length)
      ..write('\u0000')
      ..write(message.followUps.length)
      ..write('\u0000')
      ..write(message.sources.length)
      ..write('\u0000')
      ..write(message.codeExecutions.length)
      ..write('\u0000')
      ..write(message.error == null ? 0 : 1)
      ..write('\u0000')
      ..write(message.metadata?['archivedVariant'] == true ? 1 : 0)
      ..write('\u0000')
      // Decision cards are skipped by the grouped-response pass, so the flag
      // is layout input just like `archivedVariant`.
      ..write(message.metadata?['restoredDesktopDecision'] == true ? 1 : 0)
      ..write(message.serverWritten == null ? 0 : 1)
      ..write('\u0000')
      ..write(message.versions.length)
      ..write('\u0000')
      ..write(message.timeUnknown ? '' : message.timestamp.toIso8601String())
      ..write('\u0000')
      ..write(message.answerEndedAt?.toIso8601String() ?? '');
    for (final version in message.versions) {
      buffer
        ..write('\u0000')
        ..write(version.model ?? '')
        ..write('\u0000')
        ..write(version.modelName ?? '');
    }
    buffer.writeln();
  }
  return _ChatListStableLayoutSignature(buffer.toString());
}

_ChatListStableLayoutMetadata _buildChatListStableLayoutMetadata({
  required List<ChatMessage> messages,
  required List<Model>? models,
  required ApiService? apiService,
  DirectModelRegistry? directModelRegistry,
  HermesBotChatPresentation? hermesBot,
  bool followsUnloadedRows = false,
}) {
  final modelLookup = chatModelLookup(
    models,
    directModelRegistry: directModelRegistry,
  );
  final rows = <ChatRowLayoutMetadata>[];
  final indexByMessageId = <String, int>{};
  final presentations = [
    for (final message in messages)
      transcriptRowModelPresentation(
        message,
        models: models,
        modelLookup: modelLookup,
        botTitle: hermesBot?.title,
      ),
  ];
  final layouts = transcriptRowLayouts(
    messages,
    displayModelNames: [
      for (final presentation in presentations) presentation.displayName,
    ],
    followsUnloadedRows: followsUnloadedRows,
  );

  final timeLines = transcriptTimeLines(
    messages,
    now: DateTime.now(),
    followsUnloadedRows: followsUnloadedRows,
  );

  for (var index = 0; index < messages.length; index++) {
    final message = messages[index];
    indexByMessageId[message.id] = index;

    final modelPresentation = presentations[index];
    final versionModelNames = <String?>[];
    final versionModelIconUrls = <String?>[];
    for (final version in message.versions) {
      final versionPresentation = chatModelPresentation(
        rawModel: version.model,
        fallbackModelName: version.modelName,
        models: models,
        modelLookup: modelLookup,
      );
      versionModelNames.add(
        hermesBot?.title ?? versionPresentation.displayName,
      );
      versionModelIconUrls.add(
        hermesBot?.avatar ??
            resolveModelIconUrlForModel(
              apiService,
              versionPresentation.matchedModel,
            ),
      );
    }

    final layout = layouts[index];

    rows.add(
      ChatRowLayoutMetadata(
        messageId: message.id,
        displayModelName: modelPresentation.displayName,
        modelIconUrl:
            hermesBot?.avatar ??
            resolveModelIconUrlForModel(
              apiService,
              modelPresentation.matchedModel,
            ),
        versionModelNames: List<String?>.unmodifiable(versionModelNames),
        versionModelIconUrls: List<String?>.unmodifiable(versionModelIconUrls),
        isArchivedVariant: layout.isArchivedVariant,
        showModelHeader: layout.showModelHeader,
        showActionBar: layout.showActionBar,
        groupMessageIds: List<String>.unmodifiable([
          for (final member in layout.groupIndices) messages[member].id,
        ]),
        regenerateFrom: messages[layout.writtenAgainFrom ?? index].id,
        goesAgain: answerGoesAgain(messages, index),
        replacesArchivedAssistant: layout.replacesArchivedAssistant,
        showFollowUps: layout.showFollowUps,
        timeLine: timeLines[message.id],
      ),
    );
  }

  return _ChatListStableLayoutMetadata(
    rows: List<ChatRowLayoutMetadata>.unmodifiable(rows),
    indexByMessageId: Map<String, int>.unmodifiable(indexByMessageId),
  );
}

@visibleForTesting
bool debugShouldSettlePinImmediatelyForTesting({
  required bool transcriptWasEmpty,
}) => transcriptWasEmpty;

@visibleForTesting
bool debugShouldPrepositionPinnedTurnForTesting({
  required bool hasClients,
  required bool targetRowMounted,
  required bool prepositionAttempted,
}) => hasClients && !targetRowMounted && !prepositionAttempted;

@visibleForTesting
bool debugShouldHideTranscriptForInitialPinForTesting({
  required bool settleImmediately,
  required bool positionSettled,
}) => settleImmediately && !positionSettled;

/// How far the empty chat's greeting sits above the geometric centre of
/// [availableHeight] (between the header and the composer): 4 %, the usual
/// optical-centre correction, so it does not read as sagging.
@visibleForTesting
double debugChatEmptyStateOpticalLiftForTesting({
  required double availableHeight,
}) => availableHeight <= 0 ? 0 : availableHeight * 0.04;

@visibleForTesting
bool debugCanSubmitChatMessageForTesting({
  required bool isLoadingConversation,
  required bool isSavingTemporary,
  required bool isPreparingMessageSend,
}) {
  return !isLoadingConversation &&
      !isSavingTemporary &&
      !isPreparingMessageSend;
}

@visibleForTesting
bool debugCanUsePersistedOpenWebUiPromptForTesting({
  required bool isLoadingConversation,
  required String? ownerConversationId,
  required String? activeConversationId,
}) => canUsePersistedOpenWebUiPrompt(
  isLoadingConversation: isLoadingConversation,
  ownerConversationId: ownerConversationId,
  activeConversationId: activeConversationId,
);

/// Owns the short admission window before a durable send has captured its
/// composer attachments. Releases are identity-fenced so completion of an
/// older send cannot unlock a newer send's admission window.
@visibleForTesting
final class ChatMessageSendAdmissionGuard {
  Object? _owner;

  bool get isHeld => _owner != null;

  Object? tryAcquire() {
    if (_owner != null) return null;
    final owner = Object();
    _owner = owner;
    return owner;
  }

  bool release(Object owner) {
    if (!identical(_owner, owner)) return false;
    _owner = null;
    return true;
  }
}

@visibleForTesting
bool debugShouldFollowStreamingForTesting({
  required bool hasRunningTurn,
  required bool isAnchoredToBottom,
  required bool isUserInteracting,
  required bool isExplicitNavigationInFlight,
  required bool wantsPinToTop,
  required bool followLatestRequested,
  required bool pinnedEndSpaceExhausted,
}) {
  if (!hasRunningTurn ||
      isUserInteracting ||
      isExplicitNavigationInFlight ||
      !followLatestRequested) {
    return false;
  }
  // A live pin is the scroll owner for its full lifetime. Even after the
  // measured end space reaches zero, following the physical footer would
  // advance the viewport on every streamed layout and recreate upward creep.
  if (wantsPinToTop) return false;
  return isAnchoredToBottom;
}

@visibleForTesting
bool debugShouldReleasePinnedTurnForManualNavigationForTesting({
  required bool pinActive,
  required bool userDragStarted,
  required bool latestRequested,
}) {
  if (!pinActive) return false;
  return userDragStarted || latestRequested;
}

@visibleForTesting
bool debugShouldPreservePinnedFirstTurnForConversationBindingForTesting({
  required bool pinActive,
  required String? previousConversationId,
  required String? nextConversationId,
}) {
  return pinActive &&
      previousConversationId == null &&
      nextConversationId != null;
}

@visibleForTesting
bool debugShouldSettlePinnedTurnForLifecycleForTesting({
  required bool pinActive,
  required ChatTurnPhase? assistantPhase,
}) {
  return pinActive && assistantPhase != ChatTurnPhase.running;
}

@visibleForTesting
bool debugShouldContinuePinReleaseForTesting({
  required bool pinActive,
  required bool isUserInteracting,
  required int releaseGeneration,
  required int currentGeneration,
}) {
  return !pinActive &&
      !isUserInteracting &&
      releaseGeneration == currentGeneration;
}

@visibleForTesting
double debugResolveLatestPresentationDistanceForTesting({
  required bool pinnedTurnActive,
  required bool userDetached,
  required double? pinnedDistance,
  required double physicalLatestDistance,
}) {
  if (pinnedDistance != null) return pinnedDistance;
  // A lazily unmounted pinned row is still the semantic latest target. Never
  // reinterpret the physical footer as latest and silently clear a real user
  // detachment while that target is temporarily unmeasurable.
  if (pinnedTurnActive && userDetached) return double.infinity;
  return physicalLatestDistance;
}

@visibleForTesting
bool debugShouldExposePinnedLatestOnDragForTesting({
  required bool pinnedTurnActive,
  required bool hasScrollableContent,
}) => pinnedTurnActive && hasScrollableContent;

@visibleForTesting
bool debugCompletionOwnsExplicitLatestNavigationForTesting({
  required int? completedGeneration,
  required int currentGeneration,
}) {
  return completedGeneration != null &&
      completedGeneration == currentGeneration;
}

@visibleForTesting
double resolveChatAnchoredEndSpaceExtent({
  required double availableExtent,
  required double contentExtentFromAnchor,
}) {
  if (!availableExtent.isFinite || !contentExtentFromAnchor.isFinite) {
    return 0;
  }
  return math.max(0, availableExtent - contentExtentFromAnchor);
}

@visibleForTesting
String debugBuildChatListStableLayoutSignatureForTesting(
  List<ChatMessage> messages,
) {
  return _buildChatListStableLayoutSignature(messages).value;
}

@visibleForTesting
Object debugCreateChatListStableLayoutCacheForTesting() =>
    _ChatListStableLayoutCache();

@visibleForTesting
int debugChatListStableLayoutSignatureBuildCountForTesting(Object cache) =>
    (cache as _ChatListStableLayoutCache).debugSignatureBuildCount;

/// One row of the cached layout metadata, as the layout tests read it.
typedef ChatListLayoutRowSummary = ({
  bool isArchivedVariant,
  bool showFollowUps,
  String? displayModelName,
  String? modelIconUrl,
  bool showModelHeader,
  bool showActionBar,
  List<String> groupMessageIds,
});

ChatListLayoutRowSummary _chatListLayoutRowSummary(
  ChatRowLayoutMetadata row,
) => (
  isArchivedVariant: row.isArchivedVariant,
  showFollowUps: row.showFollowUps,
  displayModelName: row.displayModelName,
  modelIconUrl: row.modelIconUrl,
  showModelHeader: row.showModelHeader,
  showActionBar: row.showActionBar,
  groupMessageIds: row.groupMessageIds,
);

@visibleForTesting
List<ChatListLayoutRowSummary> debugResolveChatListStableLayoutCacheForTesting(
  Object cache,
  List<ChatMessage> messages, {
  required List<Model>? models,
  required DirectModelRegistry directModelRegistry,
}) {
  final metadata = (cache as _ChatListStableLayoutCache).resolve(
    messages: messages,
    models: models,
    apiService: null,
    directModelRegistry: directModelRegistry,
  );
  return metadata.rows.map(_chatListLayoutRowSummary).toList(growable: false);
}

@visibleForTesting
List<ChatListLayoutRowSummary> debugBuildChatListLayoutSummaryForTesting(
  List<ChatMessage> messages, {
  List<Model>? models,
  DirectModelRegistry? directModelRegistry,
  HermesBotChatPresentation? hermesBot,
}) {
  final metadata = _buildChatListStableLayoutMetadata(
    messages: messages,
    models: models,
    apiService: null,
    directModelRegistry: directModelRegistry,
    hermesBot: hermesBot,
  );
  return metadata.rows.map(_chatListLayoutRowSummary).toList(growable: false);
}

@visibleForTesting
({bool anchorActive, bool autoFollowing, String? userMessageId})
debugPinStateAfterManualNavigationForTesting() {
  const active = _PinToTopState.active(
    userMessageId: 'user-message',
    streamingMessageId: 'assistant-message',
  );
  final manual = active.cancelAutomaticFollow();
  return (
    anchorActive: manual.isActive,
    autoFollowing: manual.isAutoFollowing,
    userMessageId: manual.userMessageId,
  );
}

@visibleForTesting
bool debugVisibleMessageIdsGainedForTesting({
  required Iterable<String> previous,
  required Iterable<String> current,
}) => _visibleMessageIdsGained(previous: previous, current: current);

bool _visibleMessageIdsGained({
  required Iterable<String> previous,
  required Iterable<String> current,
}) {
  final previousSet = previous is Set<String> ? previous : previous.toSet();
  return current.any((id) => !previousSet.contains(id));
}

final _markdownPrewarmEligibilityCache = MarkdownPrewarmEligibilityCache();

class MarkdownPrewarmEligibilityCache {
  // Weak identity keys avoid rescanning immutable messages without retaining
  // trimmed copies that can double a loaded transcript's text heap.
  final _eligible = Expando<bool>();

  bool isEligible(ChatMessage message) => _eligible[message] ??=
      message.role == 'assistant' &&
      !message.isStreaming &&
      message.content.trim().isNotEmpty &&
      !message.content.contains('data:image/');
}

@visibleForTesting
class MarkdownPrewarmThrottle {
  MarkdownPrewarmThrottle({this.delay = const Duration(milliseconds: 220)});

  final Duration delay;
  Timer? _timer;
  List<String> _pendingContents = const <String>[];

  void schedule(List<String> contents, ValueChanged<List<String>> onReady) {
    _pendingContents = contents;
    if (_timer?.isActive ?? false) return;
    _timer = Timer(delay, () {
      _timer = null;
      final pendingContents = _pendingContents;
      _pendingContents = const <String>[];
      if (pendingContents.isNotEmpty) onReady(pendingContents);
    });
  }

  void cancel() {
    _timer?.cancel();
    _timer = null;
    _pendingContents = const <String>[];
  }
}

@visibleForTesting
List<int> debugSelectMarkdownPrewarmCandidateIndicesForTesting(
  List<ChatMessage> messages, {
  required Iterable<String> visibleMessageIds,
  int maxCount = 6,
}) {
  final metadata = _buildChatListStableLayoutMetadata(
    messages: messages,
    models: null,
    apiService: null,
  );
  return _selectMarkdownPrewarmCandidatesFromVisibleIds(
    messages: messages,
    layoutMetadata: metadata,
    visibleMessageIds: visibleMessageIds,
    maxCount: maxCount,
  );
}

List<int> _selectMarkdownPrewarmCandidatesFromVisibleIds({
  required List<ChatMessage> messages,
  required _ChatListStableLayoutMetadata layoutMetadata,
  required Iterable<String> visibleMessageIds,
  int maxCount = 6,
}) {
  if (messages.isEmpty || maxCount <= 0) {
    return const <int>[];
  }

  final indices = <int>[];
  final seen = <int>{};

  void addIndex(int index) {
    if (index < 0 ||
        index >= messages.length ||
        seen.contains(index) ||
        layoutMetadata.rows[index].isArchivedVariant) {
      return;
    }
    if (!_markdownPrewarmEligibilityCache.isEligible(messages[index])) {
      return;
    }
    seen.add(index);
    indices.add(index);
  }

  final visibleIndices =
      visibleMessageIds
          .map((id) => layoutMetadata.indexByMessageId[id])
          .whereType<int>()
          .toSet()
          .toList()
        ..sort();
  if (visibleIndices.isEmpty) {
    return const <int>[];
  }

  // Visible completed rows are the highest priority. Walk newest-to-oldest so
  // the live reading edge prewarms before nearby history.
  for (final index in visibleIndices.reversed) {
    addIndex(index);
    if (indices.length >= maxCount) {
      return List<int>.unmodifiable(indices);
    }
  }

  var before = visibleIndices.first - 1;
  var after = visibleIndices.last + 1;
  // Sparse eligible rows must not turn each scroll update into a history scan.
  for (
    var distance = 0;
    distance < maxCount &&
        indices.length < maxCount &&
        (before >= 0 || after < messages.length);
    distance += 1
  ) {
    if (after < messages.length) addIndex(after++);
    if (indices.length >= maxCount) break;
    if (before >= 0) addIndex(before--);
  }

  return List<int>.unmodifiable(indices);
}

String _cheapMarkdownPrewarmContentSignature(String content) {
  if (content.isEmpty) {
    return '0:0:0:0:0';
  }
  final lastIndex = content.length - 1;
  final quarterIndex = content.length >> 2;
  final midIndex = content.length >> 1;
  final threeQuarterIndex = (content.length * 3) >> 2;
  return [
    content.length,
    content.codeUnitAt(0),
    content.codeUnitAt(quarterIndex),
    content.codeUnitAt(midIndex),
    content.codeUnitAt(threeQuarterIndex.clamp(0, lastIndex).toInt()),
    content.codeUnitAt(lastIndex),
  ].join(':');
}

/// The chat's title over its model, in plain text: the bar's title where
/// iPhone Duo's system bar strip holds the page's buttons, as a native
/// navigation title with a subtitle reads there. Opens the model menu.
class _StripChatTitle extends StatelessWidget {
  const _StripChatTitle({
    required this.title,
    required this.modelLabel,
    required this.maxWidth,
    required this.showChevron,
    required this.onPressed,
  });

  final String? title;
  final String modelLabel;
  final double maxWidth;
  final bool showChevron;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) {
    final theme = context.conduitTheme;
    final base = conduitAdaptiveToolbarLeadingTitleTextStyle(context);
    final titleStyle = base.copyWith(fontWeight: FontWeight.w600);
    final subtitleStyle = base.copyWith(
      fontSize: AppTypography.labelMedium,
      color: theme.textSecondary,
    );
    final heading = title?.trim();
    final hasTitle = heading != null && heading.isNotEmpty;
    final modelStyle = hasTitle ? subtitleStyle : titleStyle;
    return Semantics(
      button: onPressed != null,
      label: hasTitle ? '$heading, $modelLabel' : modelLabel,
      excludeSemantics: true,
      onTap: onPressed,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onPressed,
        child: ConstrainedBox(
          constraints: BoxConstraints(maxWidth: math.max(0, maxWidth)),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (hasTitle)
                Text(
                  heading,
                  style: titleStyle,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Flexible(
                    child: Text(
                      modelLabel,
                      style: modelStyle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  if (showChevron) ...[
                    const SizedBox(width: Spacing.xs),
                    Icon(
                      CupertinoIcons.chevron_down,
                      size: (modelStyle.fontSize ?? 15) * 0.8,
                      color: modelStyle.color,
                    ),
                  ],
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// What the composer may show over its field, one kind each.
typedef _ComposerPrompts = ({
  OpenWebUiPendingToolPrompt? persisted,
  OpenWebUiLivePromptState? live,
  ChatMessage? hermes,
  ChatMessage? directMcp,
  ChatMessage? libreChat,
  LibreChatPendingAction? libreChatAction,
});

/// What a picker or a page read was asked for ([_ChatPageState]).
typedef _AttachOwner = ({ChatSendOwner send, int generation});
