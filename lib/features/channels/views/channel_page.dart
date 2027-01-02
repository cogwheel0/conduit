import 'dart:async';
import 'dart:developer' as developer;
import 'dart:io' show Platform;
import 'dart:math' as math;

import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:conduit/l10n/app_localizations.dart';

import 'package:conduit_core/models/channel.dart';
import 'package:conduit_core/models/channel_message.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/connectivity_service.dart';

import '../utils/channel_parting.dart';
import '../utils/channel_presentation.dart';
import '../../../core/services/native_sheet_bridge.dart';
import '../../../shared/services/navigation_service.dart';
import '../../../core/utils/model_icon_utils.dart';

import 'package:conduit_core/utils/recency_sections.dart';

import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/utils/adaptive_glass.dart';
import '../../../shared/widgets/adaptive_route_shell.dart';
import '../../../shared/widgets/adaptive_toolbar_components.dart';
import '../../../shared/utils/conversation_context_menu.dart';
import '../../../shared/widgets/chrome_gradient_fade.dart';
import '../../../shared/widgets/conduit_components.dart';
import '../../../shared/widgets/measure_size.dart';
import '../../../shared/widgets/model_avatar.dart';
import '../../../shared/widgets/sidebar_layout_contract.dart';
import '../../../shared/widgets/themed_dialogs.dart';
import '../../../shared/widgets/themed_sheets.dart';
import '../../../shared/widgets/timeline_day_headers.dart';
import '../../../shared/widgets/user_avatar.dart';
import '../../chat/services/file_attachment_service.dart';
import '../../navigation/utils/chat_list_back.dart';
import '../../navigation/widgets/sidebar_page_leading_button.dart';

import 'package:conduit_core/features/channels/providers/channel_app_replies.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/channels/providers/channel_changes.dart';
import 'package:conduit_core/features/channels/providers/channel_members_providers.dart';
import 'package:conduit_core/features/channels/providers/channel_answer_gone.dart';
import 'package:conduit_core/features/channels/providers/channel_drafts.dart';
import 'package:conduit_core/features/channels/providers/channel_providers.dart';
import 'package:conduit_core/features/channels/providers/channel_sends.dart';
import 'package:conduit_core/features/channels/utils/channel_actions.dart';
import 'package:conduit_core/features/channels/utils/channel_reactions.dart';
import 'package:conduit_core/features/channels/utils/channel_refusal.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_context.dart'
    show ComposerDraftContext, channelDraftContext;
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show composerAutofocusEnabledProvider;
import 'package:conduit_core/features/chat/providers/open_edits.dart';
import 'package:conduit_core/utils/debug_logger.dart';

import '../providers/channel_socket_handler.dart';
import '../utils/channel_attachments.dart';
import '../utils/channel_request_owner.dart';
import '../utils/mention_utils.dart';
import '../utils/refused_channel_edit.dart';
import '../widgets/channel_app_content.dart';
import '../widgets/channel_composer.dart';
import '../widgets/channel_sender_line.dart';
import '../widgets/channel_form_dialog.dart';
import '../widgets/channel_members_sheet.dart';
import '../widgets/channel_message_content.dart';
import '../widgets/channel_message_reactions.dart';
import '../widgets/channel_read_state.dart';
import '../../../shared/widgets/still_list.dart';
import '../../../shared/widgets/unsent_message.dart';
import '../widgets/channel_send_state.dart';
import '../widgets/channel_typing_line.dart';
import '../widgets/thread_panel.dart';
import 'shown_channel_report.dart';

part 'channel_page_message_bubble.dart';
part 'channel_page_thread_target.dart';

/// Full-screen view for a single channel with messaging,
/// reactions, and channel management actions.
class ChannelPage extends ConsumerStatefulWidget {
  /// Creates a channel page for the given [channelId].
  const ChannelPage({
    super.key,
    required this.channelId,
    this.openThreadId,
    this.openThreadTap,
  });

  /// The identifier of the channel to display.
  final String channelId;

  /// The message whose thread to open on arrival: a tapped notification's.
  /// A page already up opens it when it or [openThreadTap] changes.
  final String? openThreadId;

  /// Which tap asked for [openThreadId], so tapping the same thread again
  /// opens it again.
  final String? openThreadTap;

  @override
  ConsumerState<ChannelPage> createState() => _ChannelPageState();
}

class _ChannelPageState extends ConsumerState<ChannelPage>
    with ShownChannelReport {
  static const _reactionEmojis = ['👍', '❤️', '😂', '🎉', '🤔', '👀'];

  final _scrollController = StillListScrollController();
  double _composerHeight = 0;
  bool _isSending = false;
  bool _isLoadingMore = false;

  /// The editors open in the channel, by message. What is typed in them is kept
  /// ([openEditsProvider]), for one that closes with the page.
  final _edits = <String, _OpenEditor>{};
  Timer? _typingTimer;
  ChannelMessage? _replyToMessage;
  ChannelMessage? _threadParent;
  late final ChannelSocketHandler _socketHandler;
  late final ChannelSends _sends;
  int _channelLoadGeneration = 0;
  AsyncValue<void> _details = const AsyncLoading();
  int _threadTargetGeneration = 0;

  /// The thread to open on arrival, until it is read.
  String? _threadTarget;
  ApiService? _channelOwnerApi;
  Object? _channelOwnerAuthSessionEpoch;
  bool _channelReloadScheduled = false;
  int _operationGeneration = 0;
  List<ChannelMessage>? _daysFor;
  DateTime? _daysAt;
  List<TimelineDayPlace?> _days = const [];

  bool _ownsChannelRequest(
    ApiService api,
    Object authSessionEpoch,
    String channelId,
  ) =>
      mounted &&
      widget.channelId == channelId &&
      isChannelRequestOwnerCurrent(
        ref: ref,
        api: api,
        authSessionEpoch: authSessionEpoch,
      );

  bool _ownsChannelOperation(
    ApiService api,
    Object authSessionEpoch,
    String channelId,
    int operationGeneration,
  ) =>
      operationGeneration == _operationGeneration &&
      _ownsChannelRequest(api, authSessionEpoch, channelId);

  /// Says that the server did not take a change of [operation]'s channel, while
  /// that is the one on screen.
  void _sayRefused(
    String what,
    Object error,
    StackTrace stackTrace,
    (ApiService, Object, String, int) operation, {
    RefusedChannelEdit? edit,
  }) {
    // The error itself can hold the server's address.
    DebugLogger.error(
      what,
      scope: 'channels/page',
      stackTrace: stackTrace,
      data: {'errorType': error.runtimeType.toString()},
    );
    final (api, session, channelId, generation) = operation;
    if (!mounted ||
        !_ownsChannelOperation(api, session, channelId, generation) ||
        !_isChannelShown(channelId)) {
      return;
    }
    if (edit != null) return edit.say(context, error);
    final l10n = AppLocalizations.of(context)!;
    AdaptiveSnackBar.show(
      context,
      message: channelFailureText(ref, l10n, error, l10n.errorMessage),
      type: AdaptiveSnackBarType.error,
    );
  }

  /// How often the message to answer was chosen, or taken back.
  int _replyChoices = 0;

  final _composerKey = GlobalKey();

  void _writeReplyTo(ChannelMessage message) {
    if (!mounted || _replyToMessage?.id != message.id) return;
    ref.read(composerAutofocusEnabledProvider.notifier).set(true);
    WidgetsBinding.instance
      ..addPostFrameCallback((_) {
        final composer = _composerKey.currentContext;
        if (composer != null) writeInMessageBox(composer);
      })
      ..ensureVisualUpdate();
  }

  void _clearReplyTo() => _chooseReply(null);

  void _chooseReply(ChannelMessage? message) {
    _replyChoices += 1;
    setState(() => _replyToMessage = message);
    unawaited(ref.read(channelDraftsProvider).answer(widget.channelId, message));
  }

  /// The words kept for the channel answer the message they did.
  Future<void> _bringReply() async {
    final (channelId, choices, operation) = (
      widget.channelId,
      _replyChoices,
      _operationGeneration,
    );
    bool isOurs() =>
        mounted &&
        widget.channelId == channelId &&
        _replyChoices == choices &&
        _operationGeneration == operation;
    final kept = await ref.read(channelDraftsProvider).answered(channelId);
    if (kept == null || !isOurs()) return;
    setState(() => _replyToMessage = kept);
  }

  /// Whether the message to answer is gone, which its line above the box says.
  NotifierProvider<ChannelAnswerGone, bool> _goneOf(ChannelMessage reply) =>
      channelAnswerGoneProvider((
        channelId: widget.channelId,
        messageId: reply.id,
      ));

  /// What a message sent now answers, [reply] being chosen: nothing that is gone.
  ({ChannelMessage? message, Future<bool>? isThere}) _answers(
    ChannelMessage? reply,
  ) {
    if (reply == null || ref.read(_goneOf(reply))) {
      return (message: null, isThere: null);
    }
    return (message: reply, isThere: ref.read(_goneOf(reply).notifier).asked);
  }

  void _showThreadParent(ChannelMessage message) =>
      setState(() => _threadParent = message);

  void _clearTransientChannelState(
    String channelId, {
    bool notify = false,
    bool invalidateThread = true,
  }) {
    _operationGeneration += 1;
    // What was open or asked for in the channel or owner left shows nothing.
    _forgetThreadTargets();
    final threadParent = _threadParent;
    if (invalidateThread && threadParent != null) {
      ref.invalidate(threadMessagesProvider(channelId, threadParent.id));
    }

    void reset() {
      _threadParent = null;
      _replyToMessage = null;
      _closeEditors();
      _isSending = false;
      _isLoadingMore = false;
    }

    if (notify) {
      setState(reset);
    } else {
      reset();
    }
  }

  @override
  void didUpdateWidget(covariant ChannelPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.channelId != oldWidget.channelId) {
      final previousChannelId = oldWidget.channelId;
      final previousThreadParentId = _threadParent?.id;
      final nextChannelId = widget.channelId;
      _clearTransientChannelState(previousChannelId, invalidateThread: false);
      unawaited(_bringReply());
      unawaited(_bringEdits());
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        if (previousThreadParentId != null) {
          ref.invalidate(
            threadMessagesProvider(previousChannelId, previousThreadParentId),
          );
        }
        if (widget.channelId != nextChannelId) return;
        ref.read(activeChannelProvider.notifier).clear();
        unawaited(_loadChannel());
      });
      // Defer subscribe — unsubscribe clears ChannelTypingUsers
      // state which is not allowed during the build phase.
      Future(() {
        if (!mounted) return;
        ref
            .read(channelSocketHandlerProvider.notifier)
            .subscribe(widget.channelId);
      });
    }
    _openNewThreadTarget(oldWidget);
  }

  @override
  void initState() {
    super.initState();
    _socketHandler = ref.read(channelSocketHandlerProvider.notifier);
    _sends = ref.read(channelSendsProvider.notifier);
    _sends.sentAlone.add(_saySentAlone);
    _channelOwnerApi = ref.read(apiServiceProvider);
    _channelOwnerAuthSessionEpoch = ref.read(openWebUiAuthSessionEpochProvider);
    _scrollController.addListener(_onScroll);
    _loadChannel();
    unawaited(_bringReply());
    unawaited(_bringEdits());
    if (widget.openThreadId case final parentId?) {
      unawaited(_openThreadOnArrival(parentId));
    }
    // Deferred, as in didUpdateWidget.
    Future(() {
      if (!mounted) return;
      _socketHandler.subscribe(widget.channelId);
    });
  }

  void _scheduleChannelReloadForOwnerChange() {
    if (_channelReloadScheduled) return;
    _channelReloadScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _channelReloadScheduled = false;
      if (!mounted) return;
      _clearTransientChannelState(widget.channelId, notify: true);
      unawaited(_bringReply());
      unawaited(_bringEdits());
      ref.read(activeChannelProvider.notifier).clear();
      unawaited(_loadChannel());
    });
  }

  @override
  void dispose() {
    _channelLoadGeneration += 1;
    _typingTimer?.cancel();
    _closeEditors();
    _sends.sentAlone.remove(_saySentAlone);
    _scrollController
      ..removeListener(_onScroll)
      ..dispose();
    try {
      _socketHandler.unsubscribe();
    } catch (_) {
      // Provider may already be disposed during hot reload or
      // container teardown — the keepAlive notifier's own
      // ref.onDispose will clean up in that case.
    }
    super.dispose();
  }

  /// Fetches the channel details and sets it as active.
  Future<void> _loadChannel() async {
    final channelId = widget.channelId;
    final generation = ++_channelLoadGeneration;
    final failed = _details.hasError;
    _details = const AsyncLoading();
    if (failed) setState(() {});
    ref.invalidate(channelMessagesProvider(channelId));
    final api = ref.read(apiServiceProvider);
    if (api == null) return;
    final authSessionEpoch = ref.read(openWebUiAuthSessionEpochProvider);
    try {
      final json = await api.getChannel(channelId);
      if (generation != _channelLoadGeneration ||
          !_ownsChannelRequest(api, authSessionEpoch, channelId)) {
        return;
      }
      final channel = Channel.fromJson(json);
      _details = const AsyncData(null);
      ref.read(refusedChannelsProvider.notifier).readEnded(channelId);
      ref.read(channelsListProvider.notifier).opened(channel);
      ref.read(channelSocketHandlerProvider.notifier).emitLastReadAt(channelId);
      // Reset-on-visit: clear the local unread badge to match the server-side
      // read we just emitted.
      ref.read(channelsListProvider.notifier).markRead(channelId);
    } catch (e, s) {
      developer.log(
        'Failed to load channel details',
        name: 'ChannelPage',
        error: e,
        stackTrace: s,
      );
      if (generation == _channelLoadGeneration &&
          _ownsChannelRequest(api, authSessionEpoch, channelId)) {
        setState(() => _details = AsyncError(e, s));
        ref.read(refusedChannelsProvider.notifier).readEnded(channelId, e);
      }
    }
  }

  /// Triggers pagination when the user scrolls near the top
  /// of the reversed list (which corresponds to older messages).
  void _onScroll() {
    if (_isLoadingMore) return;
    final position = _scrollController.position;
    if (position.pixels >= position.maxScrollExtent - 200) {
      _loadMoreMessages();
    }
  }

  Future<void> _loadMoreMessages() async {
    final operationGeneration = _operationGeneration;
    final notifier = ref.read(
      channelMessagesProvider(widget.channelId).notifier,
    );
    if (!notifier.hasMore()) return;
    if (!mounted || operationGeneration != _operationGeneration) return;
    setState(() => _isLoadingMore = true);
    try {
      await notifier.loadMore();
    } catch (e) {
      // Those shown stay, and scrolling up asks again.
      DebugLogger.error('older-failed', scope: 'channels/page', error: e);
    } finally {
      if (mounted && operationGeneration == _operationGeneration) {
        setState(() => _isLoadingMore = false);
      }
    }
  }

  // ---------------------------------------------------------------------------
  // Sending messages
  // ---------------------------------------------------------------------------

  /// Whether it is on its way: the composer keeps the words otherwise.
  Future<bool> _sendMessage(String text) async {
    final content = text.trim();
    if (content.isEmpty || ref.read(apiServiceProvider) == null) return false;
    final answers = _answers(_replyToMessage);
    _send(
      content: content,
      replyTo: answers.message,
      replyToIsThere: answers.isThere,
    );
    if (_replyToMessage != null) _clearReplyTo();
    return true;
  }

  /// Shows the message at once, at the end, and follows it there.
  void _send({
    required String content,
    ChannelMessage? replyTo,
    Future<bool>? replyToIsThere,
    String? parentId,
    List<Map<String, dynamic>> files = const [],
  }) {
    final sending = ref
        .read(channelSendsProvider.notifier)
        .send(
          widget.channelId,
          content: content,
          replyTo: replyTo,
          replyToIsThere: replyToIsThere,
          parentId: parentId,
          files: files,
        );
    _follow(sending.sent);
    if (parentId == null && _scrollController.hasClients) {
      _scrollController.jumpTo(0);
    }
  }

  void _sendAgain(ChannelSend send) =>
      _follow(ref.read(channelSendsProvider.notifier).again(send.id));

  void _follow(Future<void> sent) {
    final channelId = widget.channelId;
    unawaited(
      followChannelSend(
        ref,
        sent,
        shown: () => mounted && widget.channelId == channelId,
        say: _sayWhyUnsent,
      ),
    );
  }

  /// The message that [send] was to answer was deleted before it got there.
  void _saySentAlone(ChannelSend send, String replyToId) {
    if (!mounted || send.channelId != widget.channelId) return;
    AdaptiveSnackBar.show(
      context,
      message: AppLocalizations.of(context)!.replySentAlone,
      type: AdaptiveSnackBarType.info,
    );
  }

  void _sayWhyUnsent(Object error) {
    final l10n = AppLocalizations.of(context)!;
    final why = channelFailureText(ref, l10n, error, l10n.channelSendError);
    // No more than the message says itself.
    if (why == l10n.channelSendError) return;
    AdaptiveSnackBar.show(
      context,
      message: why,
      type: AdaptiveSnackBarType.error,
    );
  }

  // ---------------------------------------------------------------------------
  // Attachment popup (plus button)
  // ---------------------------------------------------------------------------

  /// Builds the overflow (+) button as an [AdaptivePopupMenuButton]
  /// with file, photo, and camera actions.
  ///
  /// They are named as the chat's attach panel names them -- Files and
  /// Photos for the pickers they open, as iOS names those apps -- and drawn
  /// with outline symbols, as menu items are.
  Widget _buildAttachmentButton(double size, {String? parentMessageId}) {
    final l10n = AppLocalizations.of(context);

    // The trigger is only an icon, so VoiceOver needs its name here.
    final menu = AdaptivePopupMenuButton.widget<String>(
      items: [
        AdaptivePopupMenuItem<String>(
          value: 'file',
          label: l10n?.files ?? 'Files',
          icon: conduitAdaptivePopupMenuIcon(
            iosSymbol: 'folder',
            materialIcon: Icons.attach_file,
          ),
        ),
        AdaptivePopupMenuItem<String>(
          value: 'photo',
          label: l10n?.composerAttachPhotos ?? 'Photos',
          icon: conduitAdaptivePopupMenuIcon(
            iosSymbol: 'photo.on.rectangle',
            materialIcon: Icons.image,
          ),
        ),
        AdaptivePopupMenuItem<String>(
          value: 'camera',
          label: l10n?.camera ?? 'Camera',
          icon: conduitAdaptivePopupMenuIcon(
            iosSymbol: 'camera',
            materialIcon: Icons.camera_alt,
          ),
        ),
      ],
      onSelected: (index, entry) => _handleAttachmentAction(
        entry.value as String,
        parentMessageId: parentMessageId,
      ),
      child: SizedBox.square(
        dimension: size,
        child: Icon(
          Platform.isIOS ? CupertinoIcons.add : Icons.add,
          size: IconSize.large,
          color: context.conduitTheme.textPrimary.withValues(
            alpha: Alpha.strong,
          ),
        ),
      ),
    );
    return Semantics(
      button: true,
      label: l10n?.attach ?? 'Attach',
      child: menu,
    );
  }

  Future<void> _handleAttachmentAction(
    String action, {
    String? parentMessageId,
  }) async {
    final api = ref.read(apiServiceProvider);
    if (api == null) return;
    final authSessionEpoch = ref.read(openWebUiAuthSessionEpochProvider);
    final channelId = widget.channelId;
    final operationGeneration = _operationGeneration;
    final fileService = ref.read(fileAttachmentServiceProvider);
    if (fileService == null) {
      return;
    }

    final attachments = switch (action) {
      'file' => List<LocalAttachment>.from(await fileService.pickFiles()),
      'photo' => List<LocalAttachment>.from(await fileService.pickImages()),
      'camera' => [?await fileService.takePhoto() as LocalAttachment?],
      _ => const <LocalAttachment>[],
    };
    // The app's own copies of what was picked go with their message: posted,
    // refused or failed, nothing here shows them again.
    try {
      if (!_ownsChannelOperation(
        api,
        authSessionEpoch,
        channelId,
        operationGeneration,
      )) {
        return;
      }
      await _sendAttachmentMessage(
        attachments,
        api: api,
        authSessionEpoch: authSessionEpoch,
        channelId: channelId,
        operationGeneration: operationGeneration,
        parentMessageId: parentMessageId,
      );
    } finally {
      await discardPicks(attachments);
    }
  }

  Future<void> _sendAttachmentMessage(
    List<LocalAttachment> attachments, {
    required ApiService api,
    required Object authSessionEpoch,
    required String channelId,
    required int operationGeneration,
    String? parentMessageId,
  }) async {
    if (attachments.isEmpty || _isSending) return;
    // Posting may have been taken away while the picker was open.
    if (channelAcceptsPostsHere(ref.read, channelId) == false) {
      final l10n = AppLocalizations.of(context);
      if (l10n != null) {
        AdaptiveSnackBar.show(
          context,
          message: l10n.channelSendError,
          type: AdaptiveSnackBarType.error,
        );
      }
      return;
    }
    final replyTo = parentMessageId == null ? _replyToMessage : null;

    if (!_ownsChannelOperation(
      api,
      authSessionEpoch,
      channelId,
      operationGeneration,
    )) {
      return;
    }
    setState(() => _isSending = true);
    try {
      final attachmentSizes = <LocalAttachment, int>{};
      for (final attachment in attachments) {
        final fileSize = await attachment.file.length();
        if (!_ownsChannelOperation(
          api,
          authSessionEpoch,
          channelId,
          operationGeneration,
        )) {
          return;
        }
        attachmentSizes[attachment] = fileSize;
        if (!validateChannelAttachmentSize(fileSize, 20)) {
          if (!mounted ||
              !_ownsChannelOperation(
                api,
                authSessionEpoch,
                channelId,
                operationGeneration,
              )) {
            return;
          }
          AdaptiveSnackBar.show(
            context,
            message: AppLocalizations.of(context)!.channelSendError,
            type: AdaptiveSnackBarType.error,
          );
          return;
        }
      }

      final files = <Map<String, dynamic>>[];
      for (final attachment in attachments) {
        if (!_ownsChannelOperation(
          api,
          authSessionEpoch,
          channelId,
          operationGeneration,
        )) {
          return;
        }
        final fileSize = attachmentSizes[attachment]!;
        final contentType = contentTypeForChannelAttachment(attachment);
        final fileId = await api.uploadFile(
          attachment.file.path,
          attachment.displayName,
          contentType: contentType,
          metadata: {'channel_id': channelId},
        );
        if (!_ownsChannelOperation(
          api,
          authSessionEpoch,
          channelId,
          operationGeneration,
        )) {
          return;
        }
        files.add({
          'type': attachment.isImage ? 'image' : 'file',
          'id': fileId,
          'url': fileId,
          'name': attachment.displayName,
          'size': fileSize,
          'status': 'uploaded',
          'content_type': ?contentType,
        });
      }

      if (files.isEmpty) return;

      final answers = _answers(replyTo);
      _send(
        content: '',
        replyTo: answers.message,
        replyToIsThere: answers.isThere,
        parentId: parentMessageId,
        files: files,
      );
      if (parentMessageId == null) _clearReplyTo();
    } catch (e, s) {
      developer.log(
        'Failed to send channel attachment',
        name: 'ChannelPage',
        error: e,
        stackTrace: s,
      );
      if (!mounted ||
          !_ownsChannelOperation(
            api,
            authSessionEpoch,
            channelId,
            operationGeneration,
          )) {
        return;
      }
      final l10n = AppLocalizations.of(context)!;
      AdaptiveSnackBar.show(
        context,
        message: channelFileFailureText(ref, l10n, e),
        type: AdaptiveSnackBarType.error,
      );
    } finally {
      if (mounted && operationGeneration == _operationGeneration) {
        setState(() => _isSending = false);
      }
    }
  }

  // ---------------------------------------------------------------------------
  // Reactions
  // ---------------------------------------------------------------------------

  /// Asks for a [change], which shows at once ([ChannelChanges]), and says it
  /// where the server refuses it. Whether it was taken.
  Future<bool> _change(
    String what,
    Future<void> Function(ChannelChanges changes) change,
  ) async {
    final api = ref.read(apiServiceProvider);
    if (api == null) return false;
    final operation = (
      api,
      ref.read(openWebUiAuthSessionEpochProvider),
      widget.channelId,
      _operationGeneration,
    );
    try {
      await change(ref.read(channelChangesProvider.notifier));
      return true;
    } catch (e, s) {
      _sayRefused(what, e, s, operation);
      return false;
    }
  }

  Future<void> _toggleReaction(ChannelMessage message, String emoji) async {
    final currentUserId = ref.read(currentUserProvider).value?.id;
    if (currentUserId == null) return;
    final mine = reactionsByEmoji(
      message.reactions,
      userId: currentUserId,
    ).any((r) => r.emoji == reactionEmoji(emoji) && r.mine.isNotEmpty);
    await _change(
      'reaction-failed',
      (changes) => changes.react(widget.channelId, message, emoji, on: !mine),
    );
  }

  Future<void> _deleteMessage(ChannelMessage message) async {
    if (!await _confirmsDelete(message)) return;
    final (box, typed) = (_box, ref.read(openEditsProvider.notifier));
    final gone = await _change(
      'delete-message-failed',
      (changes) => changes.delete(widget.channelId, message.id),
    );
    if (!gone) return;
    typed.forget(box, message.id);
    // Its thread went with it.
    if (mounted && _threadParent?.id == message.id) {
      setState(() => _threadParent = null);
    }
  }

  // ---------------------------------------------------------------------------
  // Message editing
  // ---------------------------------------------------------------------------

  ComposerDraftContext get _box =>
      channelDraftContext(ref.read, channelId: widget.channelId);

  void _startEditingMessage(ChannelMessage message) {
    if (!mounted || _edits.containsKey(message.id)) return;
    setState(() {
      // One that nothing was typed in makes way.
      final typed = ref.read(openEditsProvider.notifier).of(_box);
      _edits.removeWhere((id, edit) {
        final untouched = !typed.containsKey(id);
        if (untouched) edit.closeSoon();
        return untouched;
      });
      _openEditor(message.id, message.content);
    });
  }

  void _openEditor(String id, String words, {bool focused = false}) {
    final box = _box;
    final typed = ref.read(openEditsProvider.notifier);
    _edits[id] = _OpenEditor(
      words,
      onTyped: (words) => typed.type(box, id, words),
    );
    if (focused) _focusEditor(id);
  }

  void _focusEditor(String id) {
    final edit = _edits[id];
    WidgetsBinding.instance
      ..addPostFrameCallback((_) {
        if (identical(_edits[id], edit)) edit?.focus.requestFocus();
      })
      ..ensureVisualUpdate();
  }

  void _closeEditors() {
    for (final edit in _edits.values) {
      edit.closeSoon();
    }
    _edits.clear();
  }

  void _closeEditor(String id) =>
      setState(() => _edits.remove(id)?.closeSoon());

  /// What was typed here before is in its editors again.
  Future<void> _bringEdits() async {
    final (channelId, operation, box) = (
      widget.channelId,
      _operationGeneration,
      _box,
    );
    final typed = ref.read(openEditsProvider.notifier);
    await typed.bring(box);
    if (!mounted ||
        widget.channelId != channelId ||
        _operationGeneration != operation) {
      return;
    }
    setState(() {
      for (final MapEntry(key: id, value: edit) in typed.of(box).entries) {
        if (!edit.saving && !_edits.containsKey(id)) {
          _openEditor(id, edit.words);
        }
      }
    });
  }

  void _cancelEditing(String id) {
    ref.read(openEditsProvider.notifier).forget(_box, id);
    _closeEditor(id);
  }

  Future<void> _submitEdit(ChannelMessage message) async {
    final id = message.id;
    final newContent = _edits[id]?.controller.text.trim() ?? '';
    if (newContent.isEmpty || newContent == message.content) {
      _cancelEditing(id);
      return;
    }

    final (generation, box) = (_operationGeneration, _box);
    final typed = ref.read(openEditsProvider.notifier)
      ..saving(box, id, newContent);
    _closeEditor(id);
    final taken = await _change(
      'edit-message-failed',
      (changes) => changes.edit(widget.channelId, id, newContent),
    );
    if (taken) {
      typed.taken(box, id);
      return;
    }
    // The words typed stay, unless another edit of it has begun since.
    typed.refused(box, id);
    if (!mounted ||
        generation != _operationGeneration ||
        _edits.containsKey(id)) {
      return;
    }
    setState(() => _openEditor(id, newContent, focused: _edits.isEmpty));
  }

  // ---------------------------------------------------------------------------
  // Pin / unpin
  // ---------------------------------------------------------------------------

  Future<void> _togglePin(ChannelMessage message) => _change(
    'pin-message-failed',
    (changes) =>
        changes.pin(widget.channelId, message, pinned: !message.isPinned),
  );

  // ---------------------------------------------------------------------------
  // Message actions
  // ---------------------------------------------------------------------------

  List<ConduitContextMenuAction> _buildMessageActions(ChannelMessage message) {
    final l10n = AppLocalizations.of(context)!;
    final me = ref.read(currentUserProvider).value;
    final channel = ref.read(activeChannelProvider);
    final may = channelMessageActions(
      message,
      channel: channel?.id == widget.channelId ? channel : null,
      userId: me?.id,
      admin: me?.role == 'admin',
    );

    return [
      ConduitContextMenuAction(
        cupertinoIcon: CupertinoIcons.smiley,
        sfSymbol: 'face.smiling',
        materialIcon: Icons.emoji_emotions_outlined,
        label: l10n.channelMessageReact,
        onSelected: () async => _showEmojiPicker(message),
      ),
      // As the composer decides: only while posting is allowed.
      if (channelAcceptsPostsHere(ref.read, widget.channelId) ??
          _details.hasError)
        ConduitContextMenuAction(
          cupertinoIcon: CupertinoIcons.reply,
          sfSymbol: 'arrowshape.turn.up.left',
          materialIcon: Icons.reply_outlined,
          label: l10n.channelMessageReply,
          takeKeyboard: () => _writeReplyTo(message),
          onSelected: () async {
            if (mounted) _chooseReply(message);
          },
        ),
      if (message.parentId == null)
        ConduitContextMenuAction(
          cupertinoIcon: CupertinoIcons.bubble_left_bubble_right,
          sfSymbol: 'bubble.left.and.bubble.right',
          materialIcon: Icons.forum_outlined,
          label: message.replyCount > 0
              ? l10n.threadWithCount(message.replyCount)
              : l10n.thread,
          onSelected: () async => _openThread(message),
        ),
      ConduitContextMenuAction(
        cupertinoIcon: message.isPinned
            ? CupertinoIcons.pin_slash
            : CupertinoIcons.pin,
        sfSymbol: message.isPinned ? 'pin.slash' : 'pin',
        materialIcon: Icons.push_pin_outlined,
        label: message.isPinned ? l10n.unpin : l10n.pin,
        onSelected: () async => _togglePin(message),
      ),
      if (may.edit)
        ConduitContextMenuAction(
          cupertinoIcon: CupertinoIcons.pencil,
          sfSymbol: 'pencil',
          materialIcon: Icons.edit_outlined,
          label: l10n.channelMessageEdit,
          takeKeyboard: () => _focusEditor(message.id),
          inPlace: true,
          onSelected: () async => _startEditingMessage(message),
        ),
      if (may.delete)
        ConduitContextMenuAction(
          cupertinoIcon: CupertinoIcons.delete,
          sfSymbol: 'trash',
          materialIcon: Icons.delete_outline,
          label: l10n.channelMessageDelete,
          destructive: true,
          onSelected: () async => _deleteMessage(message),
        ),
    ];
  }

  void _showEmojiPicker(ChannelMessage message) async {
    final api = ref.read(apiServiceProvider);
    if (api == null) return;
    final authSessionEpoch = ref.read(openWebUiAuthSessionEpochProvider);
    final channelId = widget.channelId;
    final operationGeneration = _operationGeneration;

    bool ownsPicker() =>
        operationGeneration == _operationGeneration &&
        _ownsChannelRequest(api, authSessionEpoch, channelId);

    if (Platform.isIOS) {
      try {
        final emoji = await NativeSheetBridge.instance.presentOptionsSelector(
          title: AppLocalizations.of(context)!.channelMessageReact,
          options: [
            for (final emoji in _reactionEmojis)
              NativeSheetOptionConfig(
                id: emoji,
                label: emoji,
                sfSymbol: 'face.smiling',
              ),
          ],
          rethrowErrors: true,
        );
        if (emoji != null && ownsPicker()) {
          unawaited(_toggleReaction(message, emoji));
        }
        return;
      } catch (_) {
        if (!mounted) {
          return;
        }
      }
    }

    if (!mounted || !ownsPicker()) {
      return;
    }

    ThemedSheets.showSurface<void>(
      context: context,
      routeSettings: const ClosesForChat(),
      showHandle: false,
      padding: const EdgeInsets.symmetric(
        vertical: Spacing.md,
        horizontal: Spacing.lg,
      ),
      builder: (ctx) => Wrap(
        spacing: Spacing.md,
        runSpacing: Spacing.md,
        alignment: WrapAlignment.center,
        children: _reactionEmojis.map((emoji) {
          return GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () {
              Navigator.pop(ctx);
              if (ownsPicker()) {
                unawaited(_toggleReaction(message, emoji));
              }
            },
            child: Padding(
              padding: const EdgeInsets.all(Spacing.sm),
              child: Text(emoji, style: const TextStyle(fontSize: 28)),
            ),
          );
        }).toList(),
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // Channel menu actions
  // ---------------------------------------------------------------------------

  Future<void> _editChannel(Channel channel) async {
    final channelId = widget.channelId;
    final api = ref.read(apiServiceProvider);
    if (api == null) return;
    final authSessionEpoch = ref.read(openWebUiAuthSessionEpochProvider);
    final operationGeneration = _operationGeneration;
    final result = await showEditChannelFormDialog(
      context,
      channel: channel,
      includePrivacyToggle: false,
    );
    if (result == null ||
        !_ownsChannelOperation(
          api,
          authSessionEpoch,
          channelId,
          operationGeneration,
        )) {
      return;
    }

    try {
      await ref
          .read(channelsListProvider.notifier)
          .edit(
            channel,
            name: result.name,
            description: result.description,
            isPrivate: result.isPrivate,
          );
    } catch (e, s) {
      _sayRefused(
        'edit-channel-failed',
        e,
        s,
        (api, authSessionEpoch, channelId, operationGeneration),
        edit: mounted
            ? RefusedChannelEdit(context, channel, includePrivacyToggle: false)
            : null,
      );
    }
  }

  /// Sets the channel to notify for every message or for mentions only, as
  /// Open WebUI's ChannelMenu does.
  Future<void> _setChannelMuted(bool muted, {required bool current}) async {
    if (muted == current) return;
    final channelId = widget.channelId;
    final api = ref.read(apiServiceProvider);
    if (api == null) return;
    final authSessionEpoch = ref.read(openWebUiAuthSessionEpochProvider);
    final operationGeneration = _operationGeneration;
    final l10n = AppLocalizations.of(context);
    try {
      await ref
          .read(channelsListProvider.notifier)
          .updateMuted(channelId, muted);
    } catch (e, s) {
      DebugLogger.error(
        'mute-channel-failed',
        scope: 'channels/page',
        error: e,
        stackTrace: s,
      );
      if (!mounted ||
          l10n == null ||
          !_ownsChannelOperation(
            api,
            authSessionEpoch,
            channelId,
            operationGeneration,
          ) ||
          !_isChannelShown(channelId)) {
        return;
      }
      AdaptiveSnackBar.show(
        context,
        message: l10n.namedActionFailed(
          muted
              ? l10n.channelNotifyMentionsOnly
              : l10n.channelNotifyAllMessages,
        ),
        type: AdaptiveSnackBarType.error,
      );
    }
  }

  /// Whether the channel notifies for mentions only. The channel list holds
  /// the latest setting; a channel it does not list falls back to its details.
  bool _watchChannelMuted(Channel? channel) {
    final channelId = widget.channelId;
    final listed = ref.watch(
      channelsListProvider.select((channels) {
        for (final item in channels.value ?? const <Channel>[]) {
          if (item.id == channelId) return item.isChannelMuted;
        }
        return null;
      }),
    );
    return listed ?? channel?.isChannelMuted ?? false;
  }

  /// Whether channel [channelId] is the page on screen. Another page shown
  /// since, or one pushed over it, keeps this one mounted out of sight, and a
  /// request it sent that finishes then must leave that page where it is.
  bool _isChannelShown(String channelId) => NavigationService.isShowingNamed(
    context,
    RouteNames.channel,
    pathParameters: {'id': channelId},
  );

  /// Closes channel [channelId], which is gone for this account: back no
  /// longer returns to it, and the chat replaces it if it is on screen.
  void _closeChannel(String channelId) {
    final shown = _isChannelShown(channelId);
    NavigationService.forgetNamed(
      RouteNames.channel,
      pathParameters: {'id': channelId},
    );
    if (shown) NavigationService.router.go(Routes.chat);
  }

  Channel _knownChannel(String channelId) =>
      [
        ?ref.read(activeChannelProvider),
        ...?ref.read(channelsListProvider).value,
      ].where((channel) => channel.id == channelId).firstOrNull ??
      Channel(id: channelId, name: '');

  Future<void> _leaveChannel() async {
    final channelId = widget.channelId;
    final api = ref.read(apiServiceProvider);
    if (api == null) return;
    final authSessionEpoch = ref.read(openWebUiAuthSessionEpochProvider);
    final operationGeneration = _operationGeneration;
    final l10n = AppLocalizations.of(context);
    final confirmed = await ThemedDialogs.confirm(
      context,
      title: l10n?.channelLeave ?? 'Leave Channel',
      message: l10n?.channelLeaveConfirm ?? 'Leave this channel?',
    );
    if (!confirmed ||
        !_ownsChannelOperation(
          api,
          authSessionEpoch,
          channelId,
          operationGeneration,
        )) {
      return;
    }

    if (!mounted) return;
    await partWithChannel(
      context,
      _knownChannel(channelId),
      close: () => _closeChannel(channelId),
    );
  }

  Future<void> _deleteChannel() async {
    final channelId = widget.channelId;
    final api = ref.read(apiServiceProvider);
    if (api == null) return;
    final authSessionEpoch = ref.read(openWebUiAuthSessionEpochProvider);
    final operationGeneration = _operationGeneration;
    final l10n = AppLocalizations.of(context);
    final confirmed = await ThemedDialogs.confirm(
      context,
      title: l10n?.channelDelete ?? 'Delete Channel',
      message:
          l10n?.channelDeleteConfirm ??
          'Delete this channel? This cannot be undone.',
      isDestructive: true,
    );
    if (!confirmed ||
        !_ownsChannelOperation(
          api,
          authSessionEpoch,
          channelId,
          operationGeneration,
        )) {
      return;
    }

    if (!mounted) return;
    await partWithChannel(
      context,
      _knownChannel(channelId),
      delete: true,
      close: () => _closeChannel(channelId),
    );
  }

  // ---------------------------------------------------------------------------
  // Build
  // ---------------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    // Keep the socket handler's owner watches active while this channel is on
    // screen so a replaced socket/auth session rebinds without navigation.
    ref.watch(channelSocketHandlerProvider);
    final api = ref.watch(apiServiceProvider);
    final authSessionEpoch = ref.watch(openWebUiAuthSessionEpochProvider);
    if (!identical(_channelOwnerApi, api) ||
        !identical(_channelOwnerAuthSessionEpoch, authSessionEpoch)) {
      _channelOwnerApi = api;
      _channelOwnerAuthSessionEpoch = authSessionEpoch;
      _scheduleChannelReloadForOwnerChange();
    }
    final theme = context.conduitTheme;
    return ChatListBackScope(
      fallback: Routes.channels,
      child: _buildScaffold(context, theme),
    );
  }

  // Equal side insets keep the icon and name centered in the title pill.
  static const double _channelTitleInset = 12;

  Widget _buildChannelTitlePill(
    BuildContext context,
    Channel? channel, {
    required double maxWidth,
  }) {
    final label = channel == null
        ? ''
        : channelDisplayName(
            channel,
            fallback: AppLocalizations.of(context)!.channelUnknownMember,
          );
    final textStyle = conduitAdaptiveToolbarLeadingTitleTextStyle(context);
    final controlExtent = conduitScaledControlExtent(context);
    final iconExtent = conduitScaledIconExtent(context, IconSize.appBar);
    final leadingIcon = channel == null ? Icons.tag : channelIcon(channel);
    final targetWidth = resolveConduitAdaptiveTextPillWidth(
      context: context,
      label: label,
      textStyle: textStyle,
      maxWidth: maxWidth,
      minWidth: 96,
      horizontalPadding: _channelTitleInset * 2,
      leadingWidth: iconExtent + Spacing.xs,
    );

    return buildConduitAdaptiveToolbarPillSurface(
      width: targetWidth,
      height: controlExtent,
      child: ConstrainedBox(
        constraints: BoxConstraints(minHeight: controlExtent),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: _channelTitleInset),
          child: Center(
            widthFactor: 1,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                ConduitSystemAdaptiveIcon(
                  leadingIcon,
                  size: iconExtent,
                  color: textStyle.color!,
                ),
                const SizedBox(width: Spacing.xs),
                Flexible(
                  child: Text(
                    label,
                    style: textStyle,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// What the user may do is known once the channel is, by its row or its
  /// details: until then the menu offers the notifications alone.
  List<AdaptivePopupMenuEntry> _buildChannelToolbarMenuItems(
    AppLocalizations? l10n,
    Channel? channel, {
    required bool muted,
  }) {
    final me = ref.watch(currentUserProvider2);
    final may = channel == null
        ? null
        : channelActions(channel, userId: me?.id, admin: me?.role == 'admin');
    return [
      // Open WebUI's ChannelMenu: notify for every message or mentions only.
      AdaptivePopupMenuItem<String>(
        value: 'notify-all',
        label: l10n?.channelNotifyAllMessages ?? 'All messages',
        checked: !muted,
        icon: conduitAdaptivePopupMenuIcon(
          iosSymbol: 'bell',
          materialIcon: Icons.notifications_none_rounded,
        ),
      ),
      AdaptivePopupMenuItem<String>(
        value: 'notify-mentions',
        label: l10n?.channelNotifyMentionsOnly ?? 'Mentions only',
        checked: muted,
        icon: conduitAdaptivePopupMenuIcon(
          iosSymbol: 'bell.slash',
          materialIcon: Icons.notifications_off_outlined,
        ),
      ),
      if (may?.edit ?? false)
        AdaptivePopupMenuItem<String>(
          value: 'edit',
          label: l10n?.channelEdit ?? 'Edit Channel',
          icon: conduitAdaptivePopupMenuIcon(
            iosSymbol: 'pencil',
            materialIcon: Icons.edit_outlined,
          ),
        ),
      if (may?.leave ?? false)
        AdaptivePopupMenuItem<String>(
          value: 'leave',
          label: l10n?.channelLeave ?? 'Leave Channel',
          isDestructive: true,
          icon: conduitAdaptivePopupMenuIcon(
            iosSymbol: 'rectangle.portrait.and.arrow.right',
            materialIcon: Icons.logout_outlined,
          ),
        ),
      if (may?.delete ?? false)
        AdaptivePopupMenuItem<String>(
          value: 'delete',
          label: l10n?.channelDelete ?? 'Delete Channel',
          isDestructive: true,
          icon: conduitAdaptivePopupMenuIcon(
            iosSymbol: 'trash',
            materialIcon: Icons.delete_outline,
          ),
        ),
    ];
  }

  List<Widget> _buildChannelToolbarActionWidgets(
    ConduitThemeExtension theme,
    Channel? channel,
    List<AdaptivePopupMenuEntry> menuItems,
    ValueChanged<String> onMenuSelected,
  ) {
    if (ref.watch(channelRefusedProvider(widget.channelId))) return const [];
    return buildConduitAdaptiveToolbarActionWidgets([
      if (channel?.userCount case final memberCount?)
        ConduitAdaptiveAppBarIconButton(
          key: const ValueKey<String>('channel-page-members-button'),
          icon: Platform.isIOS ? CupertinoIcons.person_2 : Icons.people_outline,
          iosSymbol: 'person.2',
          iconColor: theme.textPrimary,
          semanticLabel:
              AppLocalizations.of(context)?.channelMembersTitle(memberCount) ??
              'Members ($memberCount)',
          onPressed: _showMemberList,
        ),
      _ChannelToolbarPopupButton(
        tintColor: theme.textPrimary,
        items: menuItems,
        onSelected: onMenuSelected,
      ),
    ]);
  }

  void _toggleDrawer() {
    SidebarDrawerControllerScope.maybeOf(context)?.toggle();
  }

  AdaptiveAppBar _buildAdaptiveChannelAppBar(
    BuildContext context,
    ConduitThemeExtension theme,
    Channel? channel,
    AppLocalizations? l10n,
  ) {
    final memberCount = channel?.userCount;
    final maxTitleWidth = resolveConduitAdaptiveLeadingPillWidth(
      context,
      trailingActionCount: memberCount != null ? 2 : 1,
      maxWidth: kConduitAdaptiveToolbarMaxPillWidth,
    );
    final tintColor = theme.textPrimary;
    final muted = _watchChannelMuted(channel);
    final menuItems = _buildChannelToolbarMenuItems(
      l10n,
      channel,
      muted: muted,
    );
    void onMenuSelected(String action) =>
        _handleChannelToolbarSelection(action, channel, muted: muted);
    final actions = _buildChannelToolbarActionWidgets(
      theme,
      channel,
      menuItems,
      onMenuSelected,
    );
    final nativeMenuAction = buildConduitNativeToolbarMenuAction<String>(
      iosSymbol: 'ellipsis',
      accessibilityLabel:
          l10n?.more ?? MaterialLocalizations.of(context).moreButtonTooltip,
      tintColor: tintColor,
      items: menuItems,
      onSelected: onMenuSelected,
    );
    final useNativeActionGroup =
        Platform.isIOS &&
        conduitSupportsNativeGlass() &&
        actions.isNotEmpty &&
        nativeMenuAction != null;
    final nativeActions = <ConduitNativeToolbarAction>[
      if (memberCount != null)
        ConduitNativeToolbarAction(
          iosSymbol: 'person.2',
          accessibilityLabel:
              l10n?.channelMembersTitle(memberCount) ??
              'Members ($memberCount)',
          tintColor: tintColor,
          onPressed: _showMemberList,
        ),
      ?nativeMenuAction,
    ];
    return buildConduitCenteredAdaptiveAppBar(
      context: context,
      tintColor: tintColor,
      leading: SidebarPageLeadingButton(
        fallback: Routes.channels,
        onMenu: _toggleDrawer,
        iconColor: tintColor,
      ),
      title: _buildChannelTitlePill(context, channel, maxWidth: maxTitleWidth),
      actions: actions,
      cupertinoTrailing: useNativeActionGroup
          ? ConduitNativeToolbarActionGroup(actions: nativeActions)
          : Row(mainAxisSize: MainAxisSize.min, children: actions),
      centerTitle: false,
    );
  }

  Widget _buildScaffold(BuildContext context, ConduitThemeExtension theme) {
    final l10n = AppLocalizations.of(context)!;
    final channel = watchKnownChannel(ref, widget.channelId);
    final refused = ref.watch(channelRefusedProvider(widget.channelId));
    final messages = channelMessagesProvider(widget.channelId);
    final messagesAsync = ref.watch(messages);
    final own = !refused && ref.read(messages.notifier).holdsOwnMessages;
    final changes = ref.watch(channelChangesProvider);
    final sends = {
      for (final send in ref.watch(channelSendsProvider))
        if (send.channelId == widget.channelId && send.parentId == null)
          send.id: send,
    };
    final me = ref.watch(currentUserProvider2);
    ref.listen(isOnlineProvider, (_, online) {
      if (online) _readAgain(read: messagesAsync.isRead && own);
    });
    Widget list(List<ChannelMessage> messages, {Widget? above}) =>
        NativeContextMenuViewport(
          padding: EdgeInsets.only(
            top:
                MediaQuery.viewPaddingOf(context).top +
                conduitAdaptiveToolbarHeightOf(context),
            bottom: math.max(0, _composerHeight - Spacing.xl),
          ),
          child: _buildMessageList(
            withChannelSends(
              shownChannelMessages(messages, changes, me),
              sends.values,
            ),
            sends,
            theme,
            l10n,
            above: above,
          ),
        );
    // Private app replies last while the channel is on screen, as on the web,
    // including while its messages reload.
    ref.watch(channelAppRepliesProvider(widget.channelId, null));

    return AdaptiveRouteShell(
      backgroundColor: theme.surfaceBackground,
      extendBodyBehindAppBar: true,
      appBar: _buildAdaptiveChannelAppBar(context, theme, channel, l10n),
      body: Stack(
        children: [
          Row(
            children: [
              Expanded(
                child: Stack(
                  children: [
                    Positioned.fill(
                      child: ChannelReadState(
                        read: messagesAsync,
                        own: own,
                        empty:
                            sends.isEmpty &&
                            (messagesAsync.value?.isEmpty ?? true),
                        refused: refused,
                        onRetry: () => _readAgain(read: false),
                        loading: const Center(
                          child: AdaptiveProgressIndicator(),
                        ),
                        failed: (reason) => refused || sends.isEmpty
                            ? Center(child: reason)
                            : list(const [], above: reason),
                        data: list,
                      ),
                    ),
                    Positioned(
                      left: 0,
                      right: 0,
                      bottom: 0,
                      child: ConduitChromeGradientFade.bottom(
                        contentHeight: math.max(
                          0,
                          math.max(
                            _composerHeight - Spacing.xl,
                            MediaQuery.viewPaddingOf(context).bottom +
                                Spacing.xxl,
                          ),
                        ),
                        fadeHeight: Spacing.md,
                      ),
                    ),
                    Positioned(
                      left: 0,
                      right: 0,
                      bottom: 0,
                      child: _buildComposerOverlay(theme, l10n),
                    ),
                  ],
                ),
              ),
              if (_threadParent != null)
                SizedBox(
                  width: 320,
                  child: Padding(
                    padding: EdgeInsets.only(
                      top:
                          MediaQuery.of(context).padding.top +
                          conduitAdaptiveToolbarHeightOf(context),
                    ),
                    child: ThreadPanel(
                      channelId: widget.channelId,
                      parentMessage: _threadParent!,
                      onClose: () => setState(() => _threadParent = null),
                      onReactionTap: _toggleReaction,
                      overflowButtonBuilder: (size) => _buildAttachmentButton(
                        size,
                        parentMessageId: _threadParent!.id,
                      ),
                    ),
                  ),
                ),
            ],
          ),
          Positioned(
            left: 0,
            right: 0,
            top: 0,
            child: ConduitChromeGradientFade.top(
              contentHeight:
                  MediaQuery.viewPaddingOf(context).top +
                  conduitAdaptiveToolbarHeightOf(context),
            ),
          ),
        ],
      ),
    );
  }

  /// [above] scrolls with the first of the [messages], over it.
  Widget _buildMessageList(
    List<ChannelMessage> messages,
    Map<String, ChannelSend> sends,
    ConduitThemeExtension theme,
    AppLocalizations? l10n, {
    Widget? above,
  }) {
    if (messages.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(Spacing.lg),
          child: Text(
            l10n?.channelNoMessages ??
                'No messages yet. Start the conversation!',
            textAlign: TextAlign.center,
            style: AppTypography.bodyMediumStyle.copyWith(
              color: theme.textSecondary,
            ),
          ),
        ),
      );
    }

    final currentUserId = ref.watch(currentUserProvider).value?.id;
    final api = ref.read(apiServiceProvider);
    final appRepliesProvider = channelAppRepliesProvider(
      widget.channelId,
      null,
    );
    final appReplies = ref.watch(appRepliesProvider);
    List<AppChannelReplyEvent> repliesTo(ChannelMessage m) => [
      for (final reply in appReplies.values)
        if (reply.messageId == m.id) reply,
    ];

    // Rows are keyed by message, so what a row holds, such as a pending app
    // button, moves with its message when a newer one arrives.
    final indexById = {
      for (final (index, message) in messages.indexed) message.id: index,
    };
    _scrollController.indexOf = (id) => indexById[id];
    final barBottom =
        MediaQuery.viewPaddingOf(context).top +
        conduitAdaptiveToolbarHeightOf(context);
    return TimelineDayHeaders(
      stickTop: barBottom,
      builder: (context, now) {
        final days = _timelineDays(messages, now);
        return ListView.builder(
          controller: _scrollController,
          reverse: true,
          padding: EdgeInsets.only(
            top: barBottom + Spacing.md,
            bottom: Spacing.sm + _composerHeight,
          ),
          itemCount:
              messages.length + (_isLoadingMore || above != null ? 1 : 0),
          findChildIndexCallback: (key) =>
              key is ValueKey<String> ? indexById[key.value] : null,
          itemBuilder: (context, index) {
            if (above != null && index == messages.length) {
              return Center(child: above);
            }
            if (_isLoadingMore && index == messages.length) {
              return const Padding(
                padding: EdgeInsets.all(Spacing.md),
                child: Center(
                  child: SizedBox(
                    width: 24,
                    height: 24,
                    child: AdaptiveProgressIndicator(strokeWidth: 2),
                  ),
                ),
              );
            }
            final message = messages[index];
            final avatarUrl = _resolveAvatarUrl(api, message);

            // In a reversed list, index + 1 is the message above.
            final before = messages.elementAtOrNull(index + 1);
            final showProfile = channelPostHasHeading(
              message,
              above: before,
              startsDay: days[index]?.startsDay ?? false,
              appAnswered: before != null && repliesTo(before).isNotEmpty,
            );

            final send = sends[message.id];
            final bubble = _MessageBubble(
              channelId: widget.channelId,
              onAppReply: ref.read(appRepliesProvider.notifier).add,
              message: message,
              avatarUrl: avatarUrl,
              showProfile: showProfile,
              currentUserId: currentUserId,
              edit: _edits[message.id],
              onSubmitEdit: () => _submitEdit(message),
              onCancelEdit: () => _cancelEditing(message.id),
              send: send,
              onRetry: () => _sendAgain(send!),
              contextMenuActions: send == null
                  ? _buildMessageActions(message)
                  : unsentMessageActions(
                      l10n!,
                      failed: send.failed,
                      text: stripMentions(send.message.content),
                      onRetry: () => _sendAgain(send),
                      onDrop: () =>
                          ref.read(channelSendsProvider.notifier).drop(send.id),
                    ),
              onReactionTap: (emoji) => _toggleReaction(message, emoji),
              onThreadTap: message.parentId == null && send == null
                  ? () => _openThread(message)
                  : null,
            );
            final replies = repliesTo(message);
            return KeyedSubtree(
              key: ValueKey<String>(message.id),
              child: StillListRow(
                id: message.id,
                child: TimelineDayRow(
                  place: days[index],
                  now: now,
                  child: replies.isEmpty
                      ? bubble
                      : Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            bubble,
                            for (final reply in replies)
                              ChannelPrivateAppReply(
                                key: ValueKey<String>(
                                  'channel-app-reply-${reply.key}',
                                ),
                                event: reply,
                                onDismiss: () => ref
                                    .read(appRepliesProvider.notifier)
                                    .dismiss(reply.key),
                              ),
                          ],
                        ),
                ),
              ),
            );
          },
        );
      },
    );
  }

  /// Each message's day, by the core's rule, newest first as [messages] is.
  List<TimelineDayPlace?> _timelineDays(
    List<ChannelMessage> messages,
    DateTime now,
  ) {
    final today = DateTime(now.year, now.month, now.day);
    if (!identical(messages, _daysFor) || today != _daysAt) {
      _daysFor = messages;
      _daysAt = today;
      _days = timelineDays([
        for (final message in messages.reversed) message.createdDateTime,
      ], now: now).reversed.toList(growable: false);
    }
    return _days;
  }

  Widget _buildComposerOverlay(
    ConduitThemeExtension theme,
    AppLocalizations l10n,
  ) {
    return RepaintBoundary(
      child: MeasureSize(
        onChange: (size) {
          if (!mounted) return;
          setState(() => _composerHeight = size.height);
        },
        child: SafeArea(
          top: false,
          left: false,
          right: false,
          minimum: const EdgeInsets.only(bottom: Spacing.sm),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const ChannelTypingLine(),
              ChannelComposer(
                key: _composerKey,
                channelId: widget.channelId,
                onSendMessage: _sendMessage,
                placeholder: l10n.channelInputPlaceholder,
                overflowButtonBuilder: _buildAttachmentButton,
                lookupFailed: _details.hasError,
                replyTo: _replyToMessage,
                replyIsGone: switch (_replyToMessage) {
                  final reply? => ref.watch(_goneOf(reply)),
                  null => false,
                },
                onClearReply: _clearReplyTo,
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// Resolves the avatar URL for a channel message.
  ///
  /// For model responses, builds the model profile image
  /// URL. For user messages, resolves the user's profile
  /// image URL.
  String? _resolveAvatarUrl(ApiService? api, ChannelMessage message) {
    if (isModelMessage(message)) {
      final modelId = message.meta!['model_id'] as String?;
      return buildModelAvatarUrl(api, modelId);
    }
    return channelSenderPictureUrl(api, message);
  }

  /// Opens the interactive member list on every platform. The owner is captured
  /// here, before anything is awaited, and travels with the sheet for as long as
  /// it is open.
  void _showMemberList() {
    final owner = ChannelMembersOwner.capture(ref.read, widget.channelId);
    if (owner == null) return;
    unawaited(
      ChannelMembersSheet.show(
        context,
        owner: owner,
        onMembersChanged: () => unawaited(_refreshChannelDetails(owner)),
      ),
    );
  }

  /// Reads the channel again after a member change so the count in the toolbar
  /// matches the server. The result is dropped unless the owner that changed
  /// the members is still the one on screen.
  Future<void> _refreshChannelDetails(ChannelMembersOwner owner) async {
    bool stillOwned() =>
        mounted &&
        widget.channelId == owner.channelId &&
        owner.isCurrent(ref.read);
    if (!stillOwned()) return;
    try {
      final json = await owner.api.getChannel(
        owner.channelId,
        authSnapshot: owner.authSnapshot,
      );
      if (!stillOwned()) return;
      ref.read(channelsListProvider.notifier).opened(Channel.fromJson(json));
    } catch (e, s) {
      developer.log(
        'Failed to refresh channel after a member change',
        name: 'ChannelPage',
        error: e,
        stackTrace: s,
      );
    }
  }

  void _handleChannelToolbarSelection(
    String action,
    Channel? channel, {
    required bool muted,
  }) {
    switch (action) {
      case 'notify-all':
        unawaited(_setChannelMuted(false, current: muted));
        return;
      case 'notify-mentions':
        unawaited(_setChannelMuted(true, current: muted));
        return;
      case 'edit':
        if (channel != null) {
          _editChannel(channel);
        }
        return;
      case 'leave':
        _leaveChannel();
        return;
      case 'delete':
        _deleteChannel();
        return;
    }
  }
}

class _ChannelToolbarPopupButton extends StatelessWidget {
  const _ChannelToolbarPopupButton({
    required this.tintColor,
    required this.items,
    required this.onSelected,
  });

  final Color tintColor;
  final List<AdaptivePopupMenuEntry> items;
  final ValueChanged<String> onSelected;

  @override
  Widget build(BuildContext context) {
    return ConduitAdaptiveToolbarOverflowButton<String>(
      tintColor: tintColor,
      materialIcon: Icons.more_vert,
      items: items,
      onSelected: onSelected,
    );
  }
}
