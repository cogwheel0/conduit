import 'dart:async';
import 'dart:io' show Platform;

import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/services.dart' show Clipboard, ClipboardData;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import 'package:conduit_core/features/chat/utils/shown_question_text.dart';
import 'package:conduit_core/features/chat/attachments/attached_for_now.dart';
import 'package:conduit_core/features/chat/providers/attached_files_provider.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show
        ComposerTextInsertionNotifier,
        EarlierMessagesYes,
        HermesHistoryQuestion,
        chatComposerTextInsertionTargetId,
        composerTextInsertionProvider,
        earlierMessagesNotSent,
        prepareChatTurnBackend;
import 'package:conduit_core/features/chat/services/chat_backend_readiness.dart'
    show ChatBackendNotReadyException;
import 'package:conduit_core/features/chat/services/chat_draft_queue.dart';
import 'package:conduit_core/features/hermes/models/hermes_queued_turn.dart';
import 'package:conduit_core/features/hermes/providers/hermes_chat_queue_providers.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show activeServerProvider, mayStartTemporaryChat, selectedModelProvider;
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/services/file_refusal.dart';
import 'package:conduit/core/services/haptic_service.dart';
import 'package:conduit/core/services/media_upload_controller.dart';
import 'package:conduit/features/chat/widgets/chat_backend_not_ready_notice.dart'
    show chatBackendNotReadyMessage;
import 'package:conduit/features/chat/widgets/earlier_messages_question.dart';
import 'package:conduit/features/chat/widgets/use_https_button.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/shared/services/navigation_service.dart';
import 'package:conduit/shared/theme/theme_extensions.dart';
import 'package:conduit/shared/utils/file_refusal_text.dart';
import 'package:conduit/shared/widgets/conduit_components.dart';
import 'package:conduit/shared/widgets/themed_sheets.dart';

part 'hermes_queue_section.dart';

/// The one-line summary of the messages queued behind the running response:
/// the core's queue, or for a Hermes Desktop chat the gateway's. A chat has
/// one or the other.
///
/// It stays visible whether or not a new draft can be queued: drafts that
/// exist can always be seen, edited, removed or sent from the sheet it opens.
class ChatDraftQueueRow extends ConsumerWidget {
  const ChatDraftQueueRow({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final queue = ref.watch(activeChatDraftQueueProvider);
    final hermesId = ref.watch(hermesOpenChatQueueIdProvider);
    final hermes = hermesId == null
        ? null
        : ref.watch(hermesChatQueueProvider(hermesId));
    final Widget? row = queue != null && queue.drafts.isNotEmpty
        ? _draftQueueRow(
            context,
            ref,
            queue,
            ref.watch(queuedDraftAttachmentsProvider),
          )
        : hermes != null && hermes.isNotEmpty
        ? _hermesQueueRow(context, hermesId!, hermes)
        : null;
    // The row grows out of the composer's top edge as it fades in, and folds
    // back into it, so the transcript above eases instead of jumping.
    return AnimatedSwitcher(
      duration: context.motionDuration(AnimationDuration.fast),
      switchInCurve: Curves.easeOutCubic,
      switchOutCurve: Curves.easeInCubic,
      transitionBuilder: (child, animation) => FadeTransition(
        opacity: animation,
        child: SizeTransition(
          sizeFactor: animation,
          alignment: Alignment.bottomCenter,
          child: child,
        ),
      ),
      child: row != null
          ? KeyedSubtree(
              key: const ValueKey<String>('chat-draft-queue-row-shown'),
              child: row,
            )
          : const SizedBox.shrink(
              key: ValueKey<String>('chat-draft-queue-row-hidden'),
            ),
    );
  }

  Widget _draftQueueRow(
    BuildContext context,
    WidgetRef ref,
    ChatDraftQueue queue,
    List<QueuedDraftAttachment> held,
  ) {
    final l10n = AppLocalizations.of(context)!;
    final sending = queue.phase != ChatDraftQueuePhase.idle;
    final failed = queue.admissionFailed && !sending;
    final preview = chatDraftPreview(queue, queue.drafts.first, held);
    return _queueRow(
      context,
      title: l10n.queuedDraftsCount(queue.drafts.length),
      detail: sending
          ? l10n.queuedDraftsSending
          : failed
          ? _refusalWords(ref, queue, held, l10n) ?? l10n.queuedDraftsSendFailed
          : queue.held
          ? l10n.queuedDraftsHeldAfterFailure
          : preview.replaceAll(RegExp(r'\s+'), ' '),
      failed: failed,
      onTap: () => showChatDraftQueueSheet(context),
    );
  }
}

/// Why [queue]'s last batch was refused, in the send's own words, or in the
/// app's language where the app has words for the reason. Null once a file's
/// model, which they ask for, is chosen again.
String? _refusalWords(
  WidgetRef ref,
  ChatDraftQueue queue,
  List<QueuedDraftAttachment> held,
  AppLocalizations l10n,
) => queue.refusalReason == ChatDraftRefusalReason.contextNotTaken
    ? l10n.chatContextNotTaken
    : switch (queue.fileRefusal) {
        FileRefusal(reason: FileRefusalReason.attachedForAnotherModel)
            when !held.any(
              (file) =>
                  file.queueId == queue.id &&
                  isForAnotherModelNow(ref.watch, file.upload),
            ) =>
          null,
        final refusal? => _fileRefusalWords(l10n, refusal),
        null => switch (queue.backendRefusal) {
          final reason? => chatBackendNotReadyMessage(l10n, reason),
          // The account may not have the chat the messages wait in.
          null
              when earlierMessagesNotSent(ref) != null &&
                  !mayStartTemporaryChat(
                    ref.watch,
                    ref.watch(selectedModelProvider),
                  ) =>
            l10n.temporaryChatCannotGoOn,
          null => switch (earlierMessagesNotSent(ref)) {
            final earlier? => earlierMessagesGoTo(l10n, earlier),
            null => queue.refusal,
          },
        },
      };

/// As [fileRefusalText], for a file of a queued message, to which nothing can
/// be attached again.
String _fileRefusalWords(AppLocalizations l10n, FileRefusal refusal) =>
    refusal.reason == FileRefusalReason.attachedForAnotherModel
    ? l10n.queuedFileForAnotherModel(refusal.name ?? l10n.attachmentLabel)
    : fileRefusalText(l10n, refusal);

/// The "N queued messages" row above the composer, opening its sheet.
Widget _queueRow(
  BuildContext context, {
  required String title,
  required String detail,
  required VoidCallback onTap,
  bool failed = false,
}) {
  final theme = context.conduitTheme;
  return Padding(
    padding: const EdgeInsets.only(bottom: Spacing.xs),
    child: Semantics(
      button: true,
      label: '$title. $detail',
      excludeSemantics: true,
      child: GestureDetector(
        key: const Key('chat-draft-queue-row'),
        behavior: HitTestBehavior.opaque,
        onTap: () {
          ConduitHaptics.selectionClick();
          onTap();
        },
        child: Container(
          padding: const EdgeInsets.symmetric(
            horizontal: Spacing.md,
            vertical: Spacing.sm,
          ),
          decoration: BoxDecoration(
            color: theme.surfaceContainer,
            borderRadius: BorderRadius.circular(AppBorderRadius.card),
            border: Border.all(
              color: failed ? theme.error : theme.cardBorder,
              width: BorderWidth.thin,
            ),
          ),
          child: Row(
            children: [
              Icon(
                Platform.isIOS ? CupertinoIcons.list_bullet : Icons.queue,
                size: IconSize.sm,
                color: failed ? theme.error : theme.iconSecondary,
              ),
              const SizedBox(width: Spacing.sm),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      title,
                      style: theme.bodySmall?.copyWith(
                        color: theme.textPrimary,
                        fontWeight: FontWeight.w600,
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    Text(
                      detail,
                      style: theme.bodySmall?.copyWith(
                        color: failed ? theme.error : theme.textSecondary,
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ],
                ),
              ),
              const SizedBox(width: Spacing.sm),
              Icon(
                Platform.isIOS
                    ? CupertinoIcons.chevron_forward
                    : Icons.chevron_right,
                size: IconSize.small,
                color: theme.textSecondary,
              ),
            ],
          ),
        ),
      ),
    ),
  );
}

Future<void> showChatDraftQueueSheet(BuildContext context) {
  return ThemedSheets.showCustom<void>(
    context: context,
    routeSettings: const ClosesForChat(),
    isScrollControlled: true,
    builder: (_) => const ChatDraftQueueSheet(),
  );
}

/// Lists the queued drafts of the visible conversation and acts on each by id.
class ChatDraftQueueSheet extends ConsumerStatefulWidget {
  const ChatDraftQueueSheet({super.key});

  @override
  ConsumerState<ChatDraftQueueSheet> createState() =>
      _ChatDraftQueueSheetState();
}

/// A draft just removed from the open sheet, which the user can still put
/// back from where it was.
class _RemovedDraft {
  _RemovedDraft({
    required this.queue,
    required this.draft,
    required this.index,
    required this.seenOrder,
    required this.files,
    required this.expiry,
  });

  /// The queue as it was when the draft left it.
  final ChatDraftQueue queue;
  final QueuedChatDraft draft;
  final int index;

  /// The ids the sheet showed when the draft left, the draft and drafts still
  /// waiting to be put back included. The draft goes back between the same
  /// neighbours, whatever else was removed or put back meanwhile.
  final List<String> seenOrder;
  final List<QueuedDraftAttachment> files;
  final Timer expiry;
}

class _ChatDraftQueueSheetState extends ConsumerState<ChatDraftQueueSheet>
    with HoldsOpen {
  /// How long a removed draft can be put back from the sheet.
  static const _undoWindow = Duration(seconds: 5);

  final TextEditingController _editController = TextEditingController();
  final List<_RemovedDraft> _removed = [];
  String? _editingId;
  bool _closing = false;

  /// What the last Send met, said here: a notice under the sheet could not be
  /// seen.
  ({String words, bool error})? _notice;

  /// Whether a yes met the server's http address: said with the way to https,
  /// as long as that address is in use.
  bool _needsHttps = false;

  /// Whether words for a message that is still in the queue are being edited.
  @override
  bool get holdsOpen => switch (_editingId) {
    final id? =>
      _editController.text.trim().isNotEmpty &&
          ref.read(activeChatDraftQueueProvider)?.draftById(id) != null,
    null => false,
  };

  @override
  void dispose() {
    for (final removed in _removed) {
      removed.expiry.cancel();
    }
    _editController.dispose();
    super.dispose();
  }

  ChatDraftQueueController get _queue =>
      ref.read(chatDraftQueueProvider.notifier);

  void _close() {
    if (_closing || !mounted) return;
    _closing = true;
    Navigator.of(context).maybePop();
  }

  bool _say(String words, {bool error = true}) {
    if (!mounted) return false;
    setState(() {
      _notice = (words: words, error: error);
      _needsHttps = false;
    });
    return true;
  }

  bool _offerHttps() {
    if (!mounted) return false;
    setState(() {
      _notice = null;
      _needsHttps = true;
    });
    return true;
  }

  void _clearNotice() {
    if (_notice == null && !_needsHttps) return;
    setState(() {
      _notice = null;
      _needsHttps = false;
    });
  }

  void _startEdit(QueuedChatDraft draft) {
    _editController.text = shownQuestionText(draft.text);
    setState(() => _editingId = draft.id);
  }

  /// Saves the edit. The queue refuses an empty text (Save is off then) and a
  /// draft that started sending meanwhile; either way nothing is lost, and the
  /// card shows what the queue holds.
  void _saveEdit(String draftId) {
    if (_queue.editDraft(draftId, _editController.text)) {
      ConduitHaptics.success();
      setState(() => _editingId = null);
      return;
    }
    final queue = ref.read(activeChatDraftQueueProvider);
    final stillEditable =
        queue?.draftById(draftId) != null && !queue!.isFrozen(draftId);
    if (!stillEditable) setState(() => _editingId = null);
  }

  /// Removes a draft and offers to put it back. A draft is only offered back
  /// when all its files had finished uploading: an upload is never resumed.
  ///
  /// While other drafts keep the sheet open, the offer takes the removed
  /// draft's place in the list, where a notice under the sheet could not be
  /// reached. Removing the last one closes the sheet, so the offer is a
  /// notice on the screen below.
  void _removeDraft(ChatDraftQueue queue, QueuedChatDraft draft) {
    final index = queue.drafts.indexOf(draft);
    final seenOrder = [for (final entry in _shownOrder(queue)) _idOf(entry)];
    final held = ref.read(queuedDraftAttachmentsProvider);
    final files = chatDraftFiles(queue, draft, held);
    final restorable = files.every(
      (file) =>
          file != null &&
          file.upload.status == FileUploadStatus.completed &&
          file.upload.fileId != null,
    );
    if (!_queue.removeDraft(draft.id)) return;
    if (!restorable) return;
    final kept = [for (final file in files) file!];

    if (queue.drafts.length > 1) {
      late final _RemovedDraft removed;
      removed = _RemovedDraft(
        queue: queue,
        draft: draft,
        index: index,
        seenOrder: seenOrder,
        files: kept,
        expiry: Timer(_undoWindow, () {
          if (mounted) setState(() => _removed.remove(removed));
        }),
      );
      setState(() => _removed.add(removed));
      return;
    }

    final l10n = AppLocalizations.of(context)!;
    final controller = _queue;
    final report = Navigator.of(context, rootNavigator: true).context;
    AdaptiveSnackBar.show(
      report,
      message: l10n.queuedDraftRemoved,
      action: l10n.queuedDraftUndo,
      onActionPressed: () => controller.restoreDraft(
        queue,
        draft,
        index,
        attachments: kept,
        seenOrder: seenOrder,
      ),
    );
  }

  void _undoRemoval(_RemovedDraft removed) {
    removed.expiry.cancel();
    setState(() => _removed.remove(removed));
    _queue.restoreDraft(
      removed.queue,
      removed.draft,
      removed.index,
      attachments: removed.files,
      seenOrder: removed.seenOrder,
    );
  }

  static String _idOf(Object entry) => switch (entry) {
    QueuedChatDraft(:final id) => id,
    _RemovedDraft(:final draft) => draft.id,
    _ => throw ArgumentError.value(entry, 'entry'),
  };

  /// The queue's drafts with each removed draft that can still be put back in
  /// the place it would go back to: the queued drafts in their order, and a
  /// [_RemovedDraft] between the neighbours it was removed from.
  List<Object> _shownOrder(ChatDraftQueue queue) {
    final shown = <Object>[...queue.drafts];
    for (final removed in _removed) {
      if (queue.draftById(removed.draft.id) != null) continue;
      final at = chatDraftRestoreIndex(
        [for (final entry in shown) _idOf(entry)],
        seenOrder: removed.seenOrder,
        draftId: removed.draft.id,
        fallback: removed.index,
      );
      shown.insert(at, removed);
    }
    return shown;
  }

  /// The drafts, with each draft the user can still put back shown where it
  /// was.
  List<Widget> _draftList(
    BuildContext context, {
    required AppLocalizations l10n,
    required ChatDraftQueue queue,
    required List<QueuedDraftAttachment> attachments,
    required bool busy,
  }) {
    return [
      for (final entry in _shownOrder(queue))
        if (entry is _RemovedDraft)
          _removedRow(context, l10n, entry)
        else if (entry is QueuedChatDraft)
          _draftCard(
            context,
            l10n: l10n,
            queue: queue,
            draft: entry,
            attachments: attachments,
            busy: busy,
          ),
    ];
  }

  Widget _removedRow(
    BuildContext context,
    AppLocalizations l10n,
    _RemovedDraft removed,
  ) {
    final theme = context.conduitTheme;
    return Container(
      key: Key('chat-draft-removed-${removed.draft.id}'),
      margin: const EdgeInsets.only(bottom: Spacing.sm),
      padding: const EdgeInsets.only(left: Spacing.sm),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(AppBorderRadius.card),
        border: Border.all(color: theme.cardBorder, width: BorderWidth.thin),
      ),
      child: Row(
        children: [
          Expanded(
            child: Text(
              l10n.queuedDraftRemoved,
              style: theme.bodySmall?.copyWith(color: theme.textSecondary),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          ConduitTextButton(
            key: Key('chat-draft-undo-${removed.draft.id}'),
            text: l10n.queuedDraftUndo,
            isPrimary: true,
            onPressed: () => _undoRemoval(removed),
          ),
        ],
      ),
    );
  }

  /// Sends what waits for the user's Send. What refuses it but the question
  /// asked first is the queue's to say, as it is sent. With [draftId], the one
  /// message of a Send Now goes.
  ///
  /// Asked about this queue, it goes on with no other: another chat can open
  /// meanwhile. A yes whose waits then fail sends nothing: that is said, and the
  /// messages wait as they did.
  Future<void> _sendWaiting({String? draftId}) async {
    final queue = _queue;
    final container = ProviderScope.containerOf(context, listen: false);
    final l10n = AppLocalizations.of(context)!;
    String? openQueue() => container.read(activeChatDraftQueueProvider)?.id;
    final queueId = openQueue();
    _clearNotice();
    EarlierMessagesYes? agreed;
    final question = HermesHistoryQuestion();
    try {
      final mayGo = await runAskingForEarlierMessages(
        context,
        container,
        (yes) async {
          if (openQueue() != queueId) return;
          agreed = yes;
          await prepareChatTurnBackend(
            container,
            agreed: yes,
            question: question,
          );
        },
        tell: _say,
        offerHttps: _offerHttps,
      );
      if (!mayGo) return;
    } catch (error) {
      if (agreed != null) {
        _say(
          error is ChatBackendNotReadyException
              ? chatBackendNotReadyMessage(l10n, error.reason)
              // The line beside it says already that they weren't sent.
              : container.read(activeChatDraftQueueProvider)?.admissionFailed ??
                    false
              ? l10n.errorMessage
              : l10n.queuedDraftsSendFailed,
        );
        return;
      }
    }
    queue.retryAdmission(
      agreed: agreed,
      question: question,
      draftId: draftId,
      queueId: queueId,
    );
  }

  Future<void> _sendNow(QueuedChatDraft draft) async {
    final l10n = AppLocalizations.of(context)!;
    _clearNotice();
    final outcome = await _queue.sendNow(draft.id);
    if (!mounted) return;
    switch (outcome) {
      case ChatDraftSendNowOutcome.admitted:
        _close();
      case ChatDraftSendNowOutcome.blockedByUpload:
        _say(l10n.queuedDraftUploading, error: false);
      case ChatDraftSendNowOutcome.stopFailed:
        _say(l10n.queuedDraftStopFailed);
      case ChatDraftSendNowOutcome.admissionFailed:
        // Otherwise the sheet says itself that it was not sent, and why.
        if (earlierMessagesNotSent(ref) != null) {
          return _sendWaiting(draftId: draft.id);
        }
      case ChatDraftSendNowOutcome.unavailable:
      case ChatDraftSendNowOutcome.changed:
        break;
    }
  }

  /// Uploads a failed file again as its own upload. A failure leaves the file
  /// failed and visible, so the error is not surfaced a second time here.
  void _retryUpload(QueuedDraftAttachment held) {
    unawaited(
      ref
          .read(mediaUploadControllerProvider)
          .retryQueuedAttachment(queueId: held.queueId, id: held.id)
          .catchError((Object _) {}),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final theme = context.conduitTheme;
    final queue = ref.watch(activeChatDraftQueueProvider);
    final attachments = ref.watch(queuedDraftAttachmentsProvider);
    if (queue == null || queue.drafts.isEmpty) {
      // Everything was sent or removed, or another chat is on screen.
      WidgetsBinding.instance.addPostFrameCallback((_) => _close());
      return const SizedBox.shrink();
    }
    final busy = queue.phase != ChatDraftQueuePhase.idle;
    final refusal = queue.admissionFailed && !busy
        ? _refusalWords(ref, queue, attachments, l10n)
        : null;

    return AnimatedPadding(
      duration: const Duration(milliseconds: 180),
      curve: Curves.easeOutCubic,
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      child: ConduitModalSheetSurface(
        child: Column(
          key: const Key('chat-draft-queue-sheet'),
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(
                  child: SheetTitle(
                    l10n.queuedDraftsTitle,
                    style: theme.headingSmall,
                  ),
                ),
                SheetCloseButton(
                  tooltip: l10n.close,
                  onPressed: () => Navigator.of(context).pop(),
                ),
              ],
            ),
            const SizedBox(height: Spacing.xs),
            Flexible(
              child: SingleChildScrollView(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    ..._draftList(
                      context,
                      l10n: l10n,
                      queue: queue,
                      attachments: attachments,
                      busy: busy,
                    ),
                  ],
                ),
              ),
            ),
            if (_notice case (:final words, :final error)
                when words != refusal) ...[
              const SizedBox(height: Spacing.sm),
              Semantics(
                liveRegion: true,
                child: Text(
                  words,
                  key: const Key('chat-draft-queue-notice'),
                  style: theme.bodySmall?.copyWith(
                    color: error ? theme.error : theme.textSecondary,
                  ),
                ),
              ),
            ],
            if (_needsHttps &&
                httpsCanHelp(
                  ref.watch(activeServerProvider).asData?.value,
                )) ...[
              const SizedBox(height: Spacing.sm),
              Semantics(
                liveRegion: true,
                child: Text(
                  l10n.queuedNeedsHttps,
                  key: const Key('chat-draft-queue-needs-https'),
                  style: theme.bodySmall?.copyWith(color: theme.error),
                ),
              ),
              const SizedBox(height: Spacing.xs),
              UseHttpsButton(tell: _say),
            ],
            if ((queue.admissionFailed || queue.held) && !busy) ...[
              const SizedBox(height: Spacing.sm),
              Text(
                queue.admissionFailed
                    ? l10n.queuedDraftsSendFailed
                    : l10n.queuedDraftsHeldAfterFailure,
                key: const Key('chat-draft-queue-failed'),
                // Held is not an error: the error is on the answer above.
                style: theme.bodySmall?.copyWith(
                  color: queue.admissionFailed
                      ? theme.error
                      : theme.textSecondary,
                ),
              ),
              // The send's own words for what it refused.
              if (refusal case final words?)
                Text(
                  words,
                  key: const Key('chat-draft-queue-refusal'),
                  style: theme.bodySmall?.copyWith(color: theme.textSecondary),
                ),
              const SizedBox(height: Spacing.xs),
              ConduitButton(
                key: const Key('chat-draft-queue-retry'),
                text: queue.admissionFailed ? l10n.retry : l10n.send,
                isCompact: true,
                onPressed: () => unawaited(_sendWaiting()),
              ),
            ],
            // "Sent when the response finishes" is not so while they wait
            // for Send or Try Again.
            if (!(queue.admissionFailed || queue.held) || busy) ...[
              const SizedBox(height: Spacing.sm),
              Text(
                ref.watch(queueIsKeptProvider)
                    ? l10n.queuedDraftsKeptNote
                    : l10n.queuedDraftsSessionNote,
                style: theme.bodySmall?.copyWith(color: theme.textSecondary),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _draftCard(
    BuildContext context, {
    required AppLocalizations l10n,
    required ChatDraftQueue queue,
    required QueuedChatDraft draft,
    required List<QueuedDraftAttachment> attachments,
    required bool busy,
  }) {
    final theme = context.conduitTheme;
    final frozen = queue.isFrozen(draft.id);
    final editing = _editingId == draft.id && !frozen;
    final readiness = chatDraftReadiness(queue, draft, attachments);

    return Container(
      key: Key('chat-draft-${draft.id}'),
      margin: const EdgeInsets.only(bottom: Spacing.sm),
      padding: const EdgeInsets.all(Spacing.sm),
      decoration: BoxDecoration(
        color: theme.surfaceContainer,
        borderRadius: BorderRadius.circular(AppBorderRadius.card),
        border: Border.all(color: theme.cardBorder, width: BorderWidth.thin),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (editing)
            AdaptiveTextField(
              key: Key('chat-draft-edit-${draft.id}'),
              controller: _editController,
              autofocus: true,
              minLines: 1,
              maxLines: 6,
            )
          else if (draft.text.isNotEmpty)
            Text(
              shownQuestionText(draft.text),
              style: theme.bodyMedium,
              maxLines: 4,
              overflow: TextOverflow.ellipsis,
            ),
          for (final (index, file) in chatDraftFiles(
            queue,
            draft,
            attachments,
          ).indexed)
            _attachmentRow(
              context,
              draft: draft,
              attachmentId: draft.attachmentIds[index],
              held: file,
              locked: frozen,
            ),
          if (readiness == ChatDraftReadiness.uploading)
            Padding(
              padding: const EdgeInsets.only(top: Spacing.xs),
              child: Text(
                l10n.queuedDraftUploading,
                style: theme.bodySmall?.copyWith(color: theme.textSecondary),
              ),
            ),
          if (readiness == ChatDraftReadiness.failed)
            Padding(
              padding: const EdgeInsets.only(top: Spacing.xs),
              child: Text(
                l10n.queuedDraftFileFailed,
                style: theme.bodySmall?.copyWith(color: theme.error),
              ),
            ),
          const SizedBox(height: Spacing.xs),
          ConduitButtonRow(
            spacing: Spacing.xs,
            children: editing
                ? [
                    ConduitButton(
                      text: l10n.cancel,
                      isSecondary: true,
                      isCompact: true,
                      onPressed: () => setState(() => _editingId = null),
                    ),
                    ValueListenableBuilder<TextEditingValue>(
                      valueListenable: _editController,
                      builder: (context, value, _) => ConduitButton(
                        key: Key('chat-draft-save-${draft.id}'),
                        text: l10n.save,
                        isCompact: true,
                        onPressed: value.text.trim().isEmpty
                            ? null
                            : () => _saveEdit(draft.id),
                      ),
                    ),
                  ]
                : [
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        ConduitIconButton(
                          key: Key('chat-draft-edit-action-${draft.id}'),
                          tooltip: l10n.edit,
                          isCompact: true,
                          icon: Platform.isIOS
                              ? CupertinoIcons.pencil
                              : Icons.edit_outlined,
                          onPressed: frozen ? null : () => _startEdit(draft),
                        ),
                        ConduitIconButton(
                          key: Key('chat-draft-delete-${draft.id}'),
                          tooltip: l10n.delete,
                          isCompact: true,
                          icon: Platform.isIOS
                              ? CupertinoIcons.trash
                              : Icons.delete_outline,
                          onPressed: frozen
                              ? null
                              : () => _removeDraft(queue, draft),
                        ),
                      ],
                    ),
                    // Only while there is an answer to stop, or a refused
                    // Stop to ask again (the core's rule): held or refused,
                    // the sheet's Send or Try Again is the way.
                    if (chatDraftSendNowOffered(
                      queue,
                      answering: ref.watch(chatMainAnswerActiveProvider),
                    )) ...[
                      ConduitButton(
                        key: Key('chat-draft-send-now-${draft.id}'),
                        text: l10n.queuedDraftSendNow,
                        isCompact: true,
                        onPressed: readiness != ChatDraftReadiness.ready
                            ? null
                            : () => _sendNow(draft),
                      ),
                    ],
                  ],
          ),
        ],
      ),
    );
  }

  Widget _attachmentRow(
    BuildContext context, {
    required QueuedChatDraft draft,
    required String attachmentId,
    required QueuedDraftAttachment? held,
    required bool locked,
  }) {
    final theme = context.conduitTheme;
    final file = held?.upload;
    final failed = file == null || file.status == FileUploadStatus.failed;
    final uploading =
        file != null &&
        (file.status == FileUploadStatus.pending ||
            file.status == FileUploadStatus.uploading);
    final forOther = switch (file?.refusal) {
      final refusal?
          when refusal.reason == FileRefusalReason.attachedForAnotherModel &&
              isForAnotherModelNow(ref.watch, file!) =>
        _fileRefusalWords(AppLocalizations.of(context)!, refusal),
      _ => null,
    };
    return Padding(
      padding: const EdgeInsets.only(top: Spacing.xs),
      child: Row(
        children: [
          Icon(
            failed
                ? (Platform.isIOS
                      ? CupertinoIcons.exclamationmark_circle
                      : Icons.error_outline)
                : uploading
                ? (Platform.isIOS ? CupertinoIcons.clock : Icons.schedule)
                : (Platform.isIOS ? CupertinoIcons.doc : Icons.attach_file),
            size: IconSize.sm,
            color: failed ? theme.error : theme.iconSecondary,
          ),
          const SizedBox(width: Spacing.xs),
          Expanded(
            child: Text(
              forOther ??
                  file?.fileName ??
                  AppLocalizations.of(context)!.fileRemoved,
              style: theme.bodySmall?.copyWith(
                color: failed ? theme.error : theme.textSecondary,
              ),
              maxLines: forOther == null ? 1 : null,
              overflow: forOther == null ? TextOverflow.ellipsis : null,
            ),
          ),
          if (held != null &&
              file!.status == FileUploadStatus.failed &&
              held.retriesUpload)
            ConduitIconButton(
              key: Key('chat-draft-retry-file-${draft.id}-$attachmentId'),
              tooltip: AppLocalizations.of(context)!.retry,
              isCompact: true,
              icon: Platform.isIOS ? CupertinoIcons.refresh : Icons.refresh,
              onPressed: locked ? null : () => _retryUpload(held),
            ),
          ConduitIconButton(
            key: Key('chat-draft-remove-file-${draft.id}-$attachmentId'),
            tooltip: MaterialLocalizations.of(context).deleteButtonTooltip,
            isCompact: true,
            icon: Platform.isIOS ? CupertinoIcons.xmark : Icons.close,
            onPressed: locked
                ? null
                : () => _queue.removeDraftAttachment(draft.id, attachmentId),
          ),
        ],
      ),
    );
  }
}
