/// Drafts queued behind a running response, on every backend but a Hermes
/// Desktop Gateway (which keeps a queue of its own).
///
/// Like Open WebUI's own queue, every draft waiting when the response finishes
/// is combined into one next message (text joined by a blank line, attachments
/// in order) and sent once. The queue itself ends with the app; what waited is in
/// its chat's message box then, where it is kept ([queueIsKeptProvider]).
///
/// A queue belongs to one conversation and the account or connection it is
/// kept by (an Open WebUI server's sign-in, a LibreChat account, a Hermes
/// connection, this device). It follows the chat's id when that changes in
/// place, drains only while that conversation is the one on screen under the
/// same account, and hands its batch to the send every ordinary message uses.
/// The batch leaves the queue once that send commits it: an Open WebUI
/// message once it and its outbox operation are stored, any other once it
/// and its answer are in the chat. After a failed answer the queue holds
/// until the user sends it. Failed or offline completion retries stay with
/// the outbox; this queue never feeds them.
library;

import 'dart:async';

import 'package:meta/meta.dart';
import 'package:riverpod/misc.dart' show Override;
import 'package:riverpod/riverpod.dart';
import 'package:uuid/uuid.dart';

import 'package:conduit_core/auth/messages_on_their_way.dart';
import 'package:conduit_core/services/api_service.dart' show ApiService;
import 'package:conduit_core/features/chat/utils/shown_question_text.dart';
import 'package:conduit_core/services/file_refusal.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart'
    show currentUserProvider2;
import 'package:conduit_core/features/chat/attachments/other_model_files.dart';
import 'package:conduit_core/features/chat/services/chat_backend_readiness.dart'
    show ChatBackendNotReady, ChatBackendNotReadyException;
import 'package:conduit_core/features/chat/services/chat_model_service.dart';
import 'package:conduit_core/features/chat/services/chat_send_route.dart'
    show chatSendTakesContext;
import 'package:conduit_core/features/chat/composer/composer_availability.dart'
    show isHermesDesktopComposer, mentionsGoAsMarkup;
import 'package:conduit_core/features/chat/composer/composer_draft_context.dart'
    show composerDraftContextProvider, windowsKeepDraftsProvider;
import 'package:conduit_core/features/chat/composer/draft_items.dart'
    show draftItemsProvider;
import 'package:conduit_core/features/chat/composer/draft_model.dart'
    show storedModel;
import 'package:conduit_core/features/chat/composer/sent_messages.dart';
import 'package:conduit_core/features/chat/composer/stored_composer_item.dart'
    show StoredComposerContext;
import 'package:conduit_core/features/chat/models/chat_context_attachment.dart';
import 'package:conduit_core/features/chat/providers/attached_files_provider.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/providers/context_attachments_provider.dart';
import 'package:conduit_core/features/chat/services/chat_turn_gate.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart'
    show hermesActiveConnectionIdProvider;
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart'
    show isNativeHermesConversation;
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart'
    show activeLibreChatAccountProvider;
import 'package:conduit_core/features/librechat/providers/librechat_sync_providers.dart'
    show libreChatActiveGenerationsProvider;
import 'package:conduit_core/features/tools/providers/tools_providers.dart';
import 'package:conduit_core/database/daos/sent_words.dart' show SentWords;
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/models/chat_comparison.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/full_sign_outs.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart'
    show PrimaryAccountKind, primaryAccountKindProvider;
import 'package:conduit_core/sync/id_remapper.dart' show RemapEvent;
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:conduit_core/utils/debug_logger.dart';

part 'chat_draft_queue_kept.dart';
part 'chat_draft_queue_leaving.dart';
part 'chat_draft_queue_model.dart';
part 'chat_draft_queue_send.dart';

/// Whether the visible Open WebUI conversation is still producing its main
/// answer. A queue drains only once this is false.
///
/// This is the single owner of what "finished" means for the queue, so a
/// change to it reaches queued drafts too. An answer is finished when its own
/// `done` signal has been handled. Title, tag and follow-up work arrives as
/// separate events after that and never holds a draft back.
///
/// A model comparison has one main answer per model, and all of them end the
/// transcript. [isChatStreamingProvider] stays true while any one of them
/// streams, so the queue waits for the last slot whichever finishes first.
///
/// A question the server holds until another reply ends
/// ([ChatMessageComparisonFields.isHeldByServer]) has its answer still to
/// come: a message sent under it would branch off the held question.
///
/// A LibreChat reply runs until its run ends, which can be after its text has
/// stopped: until then the chat takes no other turn.
final chatMainAnswerActiveProvider = Provider<bool>(_chatMainAnswerActive);

bool _chatMainAnswerActive(Ref ref) {
  if (ref.watch(isChatStreamingProvider) ||
      ref.watch(
        chatMessagesProvider.select(
          (messages) => messages.lastOrNull?.isHeldByServer ?? false,
        ),
      )) {
    return true;
  }
  final active = ref.watch(activeConversationProvider);
  return active != null &&
      isLibreChatConversation(active) &&
      ref.watch(
        libreChatActiveGenerationsProvider.select(
          (ids) => ids.contains(active.id),
        ),
      );
}

/// Whether a message for the open chat is queued now, and the queue waits: an
/// answer is active, or one waits that the message would not go out behind
/// ([isNextMessageHeldProvider]), with nothing to stop.
bool _queueWaits(dynamic read) =>
    read(chatMainAnswerActiveProvider) as bool ||
    read(isNextMessageHeldProvider) as bool;

/// Who keeps a queue's chat.
enum ChatDraftQueueChat {
  /// An Open WebUI server: a stored chat, one being made, a temporary one,
  /// and a Direct model's chat stored there.
  openWebUi,
  libreChat,

  /// A Hermes connection (its API server: a Desktop Gateway keeps its own
  /// queue).
  hermes,

  /// This device: a Direct connection's or an Apple model's chat.
  device,
}

ChatDraftQueueChat _chatOf(Conversation chat) {
  if (isNativeHermesConversation(chat)) return ChatDraftQueueChat.hermes;
  if (isLibreChatConversation(chat)) return ChatDraftQueueChat.libreChat;
  return chatMutationOwnerScopeForConversation(chat) ==
          openWebUiChatMutationOwnerScope(chat.id)
      ? ChatDraftQueueChat.openWebUi
      : ChatDraftQueueChat.device;
}

/// The account or connection a [kind] chat is kept by now: an Open WebUI
/// server's database, client and sign-in; the LibreChat account in use; the
/// Hermes connection. This device is the same for every account.
Object? chatDraftQueueAccount(dynamic read, ChatDraftQueueChat kind) =>
    switch (kind) {
      ChatDraftQueueChat.openWebUi => (
        read(appDatabaseProvider),
        read(apiServiceProvider),
        read(openWebUiAuthSessionEpochProvider),
      ),
      ChatDraftQueueChat.libreChat =>
        read(primaryAccountKindProvider) == PrimaryAccountKind.libreChat
            ? read(activeLibreChatAccountProvider)?.id
            : null,
      ChatDraftQueueChat.hermes => read(hermesActiveConnectionIdProvider),
      ChatDraftQueueChat.device => null,
    };

/// Whether the conversation on screen takes queued turns: any chat, on every
/// backend, but one whose answers come from a Hermes Desktop Gateway, which
/// takes a busy turn's messages itself (`turns.steer`).
bool _queueableRoute(dynamic read) {
  final active = read(activeConversationProvider) as Conversation?;
  final model = read(selectedModelProvider);
  return active != null &&
      model != null &&
      !isHermesDesktopComposer(read, model as Model);
}

/// Whether the visible queue's batch could go now. An Open WebUI chat still
/// being made has a `local:` id, and its send would make another chat: it
/// waits for the remap to give it its server id. A temporary chat's `local:`
/// id is its own.
bool _canDrainRoute(dynamic read) {
  final active = read(activeConversationProvider) as Conversation?;
  if (active == null || !_queueableRoute(read)) return false;
  return _chatOf(active) != ChatDraftQueueChat.openWebUi ||
      !isTemporaryChat(active.id) ||
      isUnstoredChat(active);
}

/// Whether [chat], a [kind] chat, is stored nowhere, as its send decides: an
/// Open WebUI chat whose `local:` id is its own (not one still being made),
/// or a Direct or Apple chat with a `local:` id and no store.
bool _temporary(dynamic read, Conversation chat, ChatDraftQueueChat kind) =>
    isTemporaryChat(chat.id) &&
    switch (kind) {
      ChatDraftQueueChat.openWebUi ||
      ChatDraftQueueChat.device => chatStorageKindOf(chat) == null,
      ChatDraftQueueChat.libreChat || ChatDraftQueueChat.hermes => false,
    };

bool _othersChat(dynamic read, Conversation chat) =>
    isChatOfAnotherThan((read(currentUserProvider2) as User?)?.id, chat);

/// Whether a draft may be queued now: a response is running on a conversation
/// that takes queued turns. Existing drafts stay visible and manageable
/// whatever this says.
final chatDraftQueueOfferProvider = Provider<bool>(_chatDraftQueueOffer);

bool _chatDraftQueueOffer(Ref ref) {
  if (!_queueWaits(ref.watch) && !ref.watch(queueAwaitsCopyProvider)) {
    return false;
  }
  return _queueableRoute(ref.watch);
}

ChatDraftQueue? _queueForActive(dynamic read, List<ChatDraftQueue> queues) {
  final active = read(activeConversationProvider) as Conversation?;
  if (active == null) return null;
  final kind = _chatOf(active);
  final account = chatDraftQueueAccount(read, kind);
  return queues
      .where(
        (queue) =>
            queue.chatId == active.id &&
            queue.kind == kind &&
            queue.account == account,
      )
      .firstOrNull;
}

/// The queue of the conversation on screen under the account that is signed
/// in, or null. A queue of another conversation or account never shows here.
final activeChatDraftQueueProvider = Provider<ChatDraftQueue?>(
  _activeChatDraftQueue,
);

ChatDraftQueue? _activeChatDraftQueue(Ref ref) =>
    _queueForActive(ref.watch, ref.watch(chatDraftQueueProvider));

final chatDraftQueueProvider =
    NotifierProvider<ChatDraftQueueController, List<ChatDraftQueue>>(
      ChatDraftQueueController.new,
    );

/// The queue's share of a chat scope (see `chatSessionScopeOverrides`): the
/// queue itself and everything derived from the scope's chat, made again in
/// the scope so they follow its conversation and answer, not the root's.
List<Override> chatSessionScopedDraftQueueOverrides() => <Override>[
  chatMainAnswerActiveProvider.overrideWith(_chatMainAnswerActive),
  chatDraftQueueOfferProvider.overrideWith(_chatDraftQueueOffer),
  activeChatDraftQueueProvider.overrideWith(_activeChatDraftQueue),
  chatsAwaitingCopyProvider.overrideWith(ChatsAwaitingCopy.new),
  queueAwaitsCopyProvider.overrideWith(_queueAwaitsCopy),
  chatDraftQueueProvider.overrideWith(ChatDraftQueueController.new),
  queueOutlivesAccountProvider.overrideWithValue(false),
  queueIsKeptProvider.overrideWithValue(false),
  chatDraftQueueAdmissionWaitProvider.overrideWith(_turnGateAdmissionWait),
  chatTurnHoldsProvider.overrideWith(ChatTurnHolds.new),
];

/// What the user was asked before a batch goes, and answered.
typedef _BatchAnswers = ({
  EarlierMessagesYes? agreed,
  HermesHistoryQuestion? question,
});

class ChatDraftQueueController extends Notifier<List<ChatDraftQueue>>
    with _QueuesLeft, _QueuesKept {
  bool _drainScheduled = false;

  /// What was answered before [retryAdmission], by the queue whose next batch
  /// it is for.
  final Map<String, _BatchAnswers> _answered = {};

  /// The one draft the next batch is, by its queue: [retryAdmission] of a
  /// refused Send Now.
  final Map<String, String> _alone = {};

  /// The queues whose batch is being admitted ([_admit]). One admission runs
  /// per queue, claimed before its first wait: a drain asked for meanwhile
  /// (reading the queue can itself ask for one) never sends the same drafts
  /// again once the host's wait lets both through.
  final Set<String> _admitting = <String>{};

  bool _lifetimeNoticeShown = false;

  /// True the first time it is asked in a session in a chat of which nothing is
  /// kept: what is queued there does not survive a restart, which is said once.
  bool takeLifetimeNotice() {
    if (ref.container.read(queueIsKeptProvider)) return false;
    final first = !_lifetimeNoticeShown;
    _lifetimeNoticeShown = true;
    return first;
  }

  @override
  List<ChatDraftQueue> build() {
    void reevaluate(dynamic previous, dynamic next) {
      _dropLeftShared();
      _wakeAnswerWaits();
      _scheduleDrain();
    }

    ref.onDispose(_wakeAnswerWaits);
    _keepWhatWaits();
    ref.listen<bool>(chatMainAnswerActiveProvider, (previous, next) {
      _wakeAnswerWaits();
      if (previous == true && !next) _answerEnded();
      if (previous != true && next) _answerStarted();
      _scheduleDrain();
    });
    ref.listen<Conversation?>(activeConversationProvider, (previous, next) {
      _wakeAnswerWaits();
      _leftTemporaryChat(previous, next);
      _scheduleDrain();
    });
    ref.listen(activeConversationInPlaceRemapProvider, (_, remap) {
      if (remap != null) _moveQueue(remap.fromId, remap.toId);
    });
    ref.listen(isNextMessageHeldProvider, reevaluate);
    ref.listen(chatsAwaitingCopyProvider, reevaluate);
    void inCharge(dynamic previous, dynamic next) {
      _leaveLibreChat();
      reevaluate(previous, next);
    }

    ref.listen(primaryAccountKindProvider, inCharge);
    ref.listen(activeLibreChatAccountProvider, inCharge);
    ref.listen(hermesActiveConnectionIdProvider, reevaluate);
    ref.listen(isLoadingConversationProvider, reevaluate);
    ref.listen(queuedDraftAttachmentsProvider, reevaluate);
    ref.listen(selectedModelProvider, reevaluate);
    ref.listen(appDatabaseProvider, reevaluate);
    ref.listen(apiServiceProvider, reevaluate);
    ref.listen(openWebUiAuthSessionEpochProvider, reevaluate);
    final remaps = ref
        .read(syncEngineProvider.notifier)
        .remapEvents
        .listen(_followRemap);
    ref.onDispose(remaps.cancel);
    return const <ChatDraftQueue>[];
  }

  @override
  ChatDraftQueue? get _active => _queueForActive(ref.read, state);

  bool get _waits => _queueWaits(ref.read) || _awaitsCopy;

  int _indexOf(String queueId) =>
      state.indexWhere((queue) => queue.id == queueId);

  @override
  void _replace(String queueId, ChatDraftQueue Function(ChatDraftQueue) edit) {
    final index = _indexOf(queueId);
    if (index < 0 || !ref.mounted) return;
    final next = edit(state[index]);
    state = [
      for (var i = 0; i < state.length; i++)
        if (i != index)
          state[i]
        else if (next.drafts.isNotEmpty ||
            next.phase != ChatDraftQueuePhase.idle)
          next,
    ];
  }

  /// Queues what the composer holds behind the running response and clears it.
  /// Returns null when nothing can be queued now. The composer's files leave
  /// the tray but keep uploading, and a file that has not finished delays the
  /// whole queue rather than being dropped. Files alone make a draft, as they
  /// make a message. Context its chat's model cannot use is refused here, as
  /// at Send ([ChatContextNotTakenException]), and stays in the composer.
  /// [model] is the model the message goes to when that is not the selection.
  /// [text] has the names picked in it as Open WebUI's markup, whichever model
  /// that is: another may be selected by the time it goes. [alone], [text] is not
  /// the composer's, which keeps what it holds.
  QueuedChatDraft? enqueue(String text, {Model? model, bool alone = false}) {
    final trimmed = text.trim();
    final (:tray, :context) = _composerHolds(alone);
    if ((trimmed.isEmpty && tray.isEmpty) ||
        !_waits ||
        !_queueableRoute(ref.read)) {
      return null;
    }
    final active = ref.read(activeConversationProvider)!;
    final owner = captureChatMutationOwner(ref, active);
    final kind = _chatOf(active);

    refuseContextNotTaken(ref, chat: active, context: context, model: model);
    final existing = _active;
    final queueId = existing?.id ?? const Uuid().v4();
    // Each file is captured for this queue under an id of its own, so it stays
    // this draft's file however its upload is later replaced.
    final held = [
      for (final file in tray)
        QueuedDraftAttachment(
          id: const Uuid().v4(),
          queueId: queueId,
          upload: file,
        ),
    ];
    final draft = QueuedChatDraft(
      id: const Uuid().v4(),
      text: trimmed,
      attachmentIds: [for (final file in held) file.id],
      contextAttachments: List<ChatContextAttachment>.unmodifiable(context),
    );

    if (existing == null) {
      state = [
        ...state,
        ChatDraftQueue._(
          id: queueId,
          chatId: active.id,
          database: owner.openWebUiDatabase,
          api: owner.openWebUiApi,
          authSessionEpoch: owner.openWebUiAuthSessionEpoch,
          drafts: [draft],
          kind: kind,
          account: chatDraftQueueAccount(ref.read, kind),
          person: _personOf(ref.read, kind),
          temporary: _temporary(ref.read, active, kind),
          othersChat: _othersChat(ref.read, active),
          answerUnseen: true,
        ),
      ];
    } else {
      _replace(
        existing.id,
        (queue) => queue._copyWith(
          drafts: [...queue.drafts, draft],
          answerUnseen: true,
        ),
      );
    }
    // Only what was captured above moves, and only once the draft is stored, so
    // a composer edit made meanwhile is never lost.
    ref.read(queuedDraftAttachmentsProvider.notifier).adopt(held);
    ref.read(attachedFilesProvider.notifier).releaseIdentical(tray);
    if (!alone) ref.read(contextAttachmentsProvider.notifier).clear();
    return draft;
  }

  /// Replaces a draft's text by [text], what became of it as it is drawn
  /// ([withEditedQuestionText]). A draft being sent cannot change.
  bool editDraft(String draftId, String text) {
    final queue = _active;
    final trimmed = text.trim();
    if (queue == null ||
        trimmed.isEmpty ||
        queue.draftById(draftId) == null ||
        queue.isFrozen(draftId)) {
      return false;
    }
    _replace(
      queue.id,
      (queue) => queue._copyWith(
        drafts: [
          for (final draft in queue.drafts)
            if (draft.id == draftId)
              draft.copyWith(text: withEditedQuestionText(draft.text, trimmed))
            else
              draft,
        ],
        admissionFailed: false,
        refusal: () => null,
      ),
    );
    // The failure that held the queue is cleared, so nothing else will look at
    // it again: a ready queue must be reevaluated here. Admission itself still
    // asks a refused Stop again before it sends anything.
    _scheduleDrain();
    return true;
  }

  /// Removes a draft and its files. A draft being sent cannot be removed.
  bool removeDraft(String draftId) {
    final queue = _active;
    final draft = queue?.draftById(draftId);
    if (queue == null || draft == null || queue.isFrozen(draftId)) {
      return false;
    }
    _replace(
      queue.id,
      (queue) => queue._copyWith(
        drafts: [
          for (final other in queue.drafts)
            if (other.id != draftId) other,
        ],
        admissionFailed: false,
      ),
    );
    _releaseAttachments(queue.id, draft.attachmentIds);
    _scheduleDrain();
    return true;
  }

  /// Puts back a draft the user just removed, at [index] of the queue it left
  /// (or of the queue the chat has now). [from] is that queue as it was when
  /// the draft was removed; it names the chat and account the draft belongs
  /// to, and nothing is restored under any other.
  ///
  /// [seenOrder], when given, is the order of draft ids the user saw when they
  /// removed it, the draft included. The draft then goes back next to the
  /// neighbours it had there (see [chatDraftRestoreIndex]), so drafts removed
  /// one after another and put back in any order keep their original order;
  /// [index] only applies when none of those neighbours is queued.
  ///
  /// [attachments] are the draft's files as they were held then, in order. An
  /// upload is never resumed, so a draft comes back only when every one of its
  /// files had finished uploading. Returns whether the draft is queued again.
  bool restoreDraft(
    ChatDraftQueue from,
    QueuedChatDraft draft,
    int index, {
    List<QueuedDraftAttachment> attachments = const <QueuedDraftAttachment>[],
    List<String> seenOrder = const <String>[],
  }) {
    if (attachments.length != draft.attachmentIds.length) return false;
    for (final (i, held) in attachments.indexed) {
      if (held.id != draft.attachmentIds[i] ||
          held.queueId != from.id ||
          held.upload.status != FileUploadStatus.completed ||
          held.upload.fileId == null) {
        return false;
      }
    }
    final active = ref.read(activeConversationProvider);
    if (active != null) from = _asItIsNow(from, active);
    if (active == null ||
        active.id != from.chatId ||
        !_queueableRoute(ref.read) ||
        _chatOf(active) != from.kind ||
        chatDraftQueueAccount(ref.read, from.kind) != from.account) {
      return false;
    }
    final current = _active;
    if (current != null &&
        current.drafts.any((other) => other.id == draft.id)) {
      return false;
    }

    // Removing the last draft dropped its queue. The draft then comes back in
    // a queue of the same identity, so its files keep their owner.
    final queueId = current?.id ?? from.id;
    // It still goes only once the user asks for it, and what is behind it, too.
    if (_left.contains(from.id)) _leave(queueId);
    if (current == null) {
      state = [
        ...state,
        ChatDraftQueue._(
          id: from.id,
          chatId: from.chatId,
          database: from.database,
          api: from.api,
          authSessionEpoch: from.authSessionEpoch,
          person: from.person,
          drafts: [draft],
          kind: from.kind,
          account: from.account,
          temporary: from.temporary,
          othersChat: from.othersChat,
          held: from.held,
          // A hold is the answer's that caused it: an answer that ended well
          // since lets the draft go.
          answerUnseen: from.answerUnseen || from.held,
        ),
      ];
    } else {
      _replace(
        current.id,
        (queue) => queue._copyWith(
          drafts: [...queue.drafts]
            ..insert(
              chatDraftRestoreIndex(
                [for (final other in queue.drafts) other.id],
                seenOrder: seenOrder,
                draftId: draft.id,
                fallback: index,
              ),
              draft,
            ),
        ),
      );
    }
    ref.read(queuedDraftAttachmentsProvider.notifier).adopt([
      for (final held in attachments)
        QueuedDraftAttachment(
          id: held.id,
          queueId: queueId,
          upload: held.upload,
        ),
    ]);
    _scheduleDrain();
    return true;
  }

  /// Removes one file from a draft, typically one that failed to upload.
  bool removeDraftAttachment(String draftId, String attachmentId) {
    final queue = _active;
    final draft = queue?.draftById(draftId);
    if (queue == null ||
        draft == null ||
        queue.isFrozen(draftId) ||
        !draft.attachmentIds.contains(attachmentId)) {
      return false;
    }
    // A draft of files alone would be sent empty once its last file goes.
    if (draft.text.trim().isEmpty &&
        draft.attachmentIds.every((owned) => owned == attachmentId)) {
      return removeDraft(draftId);
    }
    _replace(
      queue.id,
      (queue) => queue._copyWith(
        drafts: [
          for (final other in queue.drafts)
            if (other.id == draftId)
              other.copyWith(
                attachmentIds: [
                  for (final owned in other.attachmentIds)
                    if (owned != attachmentId) owned,
                ],
              )
            else
              other,
        ],
        admissionFailed: false,
      ),
    );
    _releaseAttachments(queue.id, [attachmentId]);
    // A file the queue no longer holds releases nothing, and so wakes nothing.
    _scheduleDrain();
    return true;
  }

  /// Lets a queue whose last batch was refused try again, or one held after
  /// a failed answer go (the user's Send). [agreed] is the person's yes to what
  /// the batch takes along, and [question] what was asked about its Hermes chat,
  /// both for its own send.
  ///
  /// With [draftId], a refused Send Now ([sendNow]) goes on: that draft alone is
  /// the batch, and the others wait for its answer. Gone by now, nothing goes.
  ///
  /// With [queueId], what waits in that queue was asked about: nothing goes when
  /// another chat's is open by now.
  void retryAdmission({
    EarlierMessagesYes? agreed,
    HermesHistoryQuestion? question,
    String? draftId,
    String? queueId,
  }) {
    final queue = _active;
    if (queue == null || !(queue.admissionFailed || queue.held)) return;
    if (queueId != null && queue.id != queueId) return;
    if (draftId != null && queue.draftById(draftId) == null) return;
    _left.remove(queue.id);
    _answered[queue.id] = (agreed: agreed, question: question);
    if (draftId == null) {
      _alone.remove(queue.id);
    } else {
      _alone[queue.id] = draftId;
    }
    _replace(
      queue.id,
      (queue) => queue._copyWith(
        admissionFailed: false,
        refusal: () => null,
        held: false,
        answerUnseen: false,
      ),
    );
    _scheduleDrain();
  }

  /// Stops the running response and sends one draft as the next turn. The other
  /// drafts stay queued and go out together when that turn finishes.
  Future<ChatDraftSendNowOutcome> sendNow(String draftId) async {
    final queue = _active;
    final draft = queue?.draftById(draftId);
    if (queue == null ||
        draft == null ||
        !chatDraftSendNowOffered(
          queue,
          answering: ref.read(chatMainAnswerActiveProvider),
        ) ||
        !_canDrainRoute(ref.read)) {
      return ChatDraftSendNowOutcome.unavailable;
    }
    final held = ref.read(queuedDraftAttachmentsProvider);
    if (chatDraftReadiness(queue, draft, held) != ChatDraftReadiness.ready) {
      return ChatDraftSendNowOutcome.blockedByUpload;
    }

    // Refused before the running answer is stopped for it.
    try {
      _refuseDeviceDocuments(queue, draft, held);
    } on FileRefusalException catch (error) {
      _replace(
        queue.id,
        (queue) => queue._copyWith(
          admissionFailed: true,
          refusal: () => chatErrorContentForException(error),
          fileRefusal: error.refusal,
        ),
      );
      return ChatDraftSendNowOutcome.admissionFailed;
    }

    // The cancellation is certified for the conversation and account that were
    // on screen when the user asked, however long the server takes to answer.
    final owner = captureChatMutationOwner(
      ref,
      ref.read(activeConversationProvider),
    );
    final queueId = queue.id;
    _left.remove(queueId);
    _replace(
      queueId,
      (queue) => queue._copyWith(
        phase: ChatDraftQueuePhase.stopping,
        frozenDraftIds: [draftId],
      ),
    );
    try {
      final stopping = _answerStarts;
      final stopped = await (_answersFromOpenWebUi(queue)
          ? stopOpenWebUiMainResponse(ref)
          : ref.read(stopGenerationSettledProvider)());
      if (!ref.mounted) return ChatDraftSendNowOutcome.changed;
      if (!stopped) {
        // The response has stopped on screen, so the queue would otherwise send
        // the draft on its own as soon as it is idle, with the server's task
        // possibly still running. It waits for the user to retry instead.
        _replace(
          queueId,
          (queue) => queue._copyWith(
            admissionFailed: true,
            stopRefused: true,
            refusal: () => null,
          ),
        );
        return ChatDraftSendNowOutcome.stopFailed;
      }
      // Some runs end after their Stop settles (a LibreChat run ends when its
      // server says so): the draft goes once the stopped one has, never beside
      // the others, which wait while this one is stopping. The run is followed,
      // not its answer's id, which a later frame may rename. A newer answer is
      // not waited for: the draft then waits behind it, queued.
      while (ref.mounted &&
          _active?.id == queueId &&
          ref.read(chatMainAnswerActiveProvider) &&
          _answerStarts == stopping) {
        await (_answerWaits..add(Completer<void>())).last.future;
      }
      if (!ref.mounted ||
          !chatMutationTokenStillActive(ref, owner) ||
          _active?.id != queueId ||
          _active?.draftById(draftId) == null) {
        return ChatDraftSendNowOutcome.changed;
      }
      return await _admit(queueId, [draftId]);
    } finally {
      if (ref.mounted) {
        _replace(queueId, (queue) {
          return queue.phase == ChatDraftQueuePhase.stopping
              ? queue._copyWith(
                  phase: ChatDraftQueuePhase.idle,
                  frozenDraftIds: const <String>[],
                )
              : queue;
        });
        _scheduleDrain();
      }
    }
  }

  /// Refuses [draft] when a file of it is only on this device and the model
  /// chosen now is the Open WebUI server's, as its send would.
  void _refuseDeviceDocuments(
    ChatDraftQueue queue,
    QueuedChatDraft draft,
    List<QueuedDraftAttachment> held,
  ) {
    final facts = chatSendRouteFactsFor(
      ref,
      chat: ref.read(activeConversationProvider),
    );
    // Only a send to the Open WebUI server takes context.
    if (!chatSendTakesContext(facts)) return;
    final states = [
      for (final file in chatDraftFiles(queue, draft, held)) file!.upload,
    ];
    refuseOtherModelFiles(
      [for (final state in states) state.fileId!],
      taken: (id) => !isDeviceDocumentId(id),
      states: states,
    );
  }

  /// Whether the answer Send Now stops in [queue]'s chat is its Open WebUI
  /// server's, whose Stop also settles the server's task before a turn goes
  /// over it: read from the chat's last answer, whatever model is selected
  /// now. Any other answer (a Direct or Hermes one, in an Open WebUI chat
  /// too) stops as the chat's Stop stops it.
  bool _answersFromOpenWebUi(ChatDraftQueue queue) {
    final last = ref
        .read(chatMessagesProvider)
        .where((message) => message.role == 'assistant')
        .lastOrNull;
    return queue.kind == ChatDraftQueueChat.openWebUi &&
        (last == null || chatReplyGoesToOpenWebUi(last));
  }

  /// Queues whose chat started an answer on screen, which may end while the
  /// chat is not: as [ChatDraftQueue.answerUnseen], kept here so the start
  /// of an answer writes no queue state in the frame that rebuilds it.
  final Set<String> _answerStartedIn = <String>{};

  /// How many answers have started on screen.
  int _answerStarts = 0;

  void _answerStarted() {
    _answerStarts++;
    final queueId = _active?.id;
    if (queueId != null) _answerStartedIn.add(queueId);
  }

  /// An answer has ended. If it failed, the drafts waiting on screen hold
  /// for the user's Send rather than follow it into the same failure; one
  /// that ends well lets a held queue go.
  void _answerEnded() {
    final queue = _active;
    if (queue == null ||
        queue.drafts.isEmpty ||
        ref.read(isLoadingConversationProvider)) {
      return;
    }
    _settleHold(queue);
  }

  /// Whether the open chat's queue holds now, for the user's Send or until the
  /// chat, saved meanwhile, is stored here. A host whose send waits before it
  /// commits a batch asks this once it may send: an answer that failed
  /// meanwhile holds the batch too, and the host then returns having sent
  /// nothing.
  bool holdsNow() {
    final queue = _active;
    return queue != null &&
        (_awaitsCopy || _left.contains(queue.id) || _holds(queue));
  }

  bool get _awaitsCopy =>
      ref.read(chatsAwaitingCopyProvider).contains(_active?.chatId);

  /// Whether [queue] holds now, settled first from the chat's last answer
  /// when that answer's end was not seen.
  bool _holds(ChatDraftQueue queue) =>
      queue.answerUnseen || _answerStartedIn.contains(queue.id)
      ? _settleHold(queue)
      : queue.held;

  /// Waiters for the next change to the open chat, its answer or account.
  final List<Completer<void>> _answerWaits = <Completer<void>>[];

  void _wakeAnswerWaits() {
    for (final wait in _answerWaits) {
      wait.complete();
    }
    _answerWaits.clear();
  }

  /// Holds [queue] when the chat's last answer failed, and lets it go when
  /// it did not. Returns whether it holds.
  bool _settleHold(ChatDraftQueue queue) {
    _answerStartedIn.remove(queue.id);
    final last = ref.read(chatMessagesProvider).lastOrNull;
    final failed =
        last != null && last.role == 'assistant' && last.error != null;
    if (failed != queue.held || queue.answerUnseen) {
      _replace(
        queue.id,
        (queue) => queue._copyWith(held: failed, answerUnseen: false),
      );
    }
    return failed;
  }

  /// A temporary chat that stops being the open chat is gone (it is stored
  /// nowhere, and nothing opens it again): its queue goes with it. Its id
  /// changing in place is the same chat.
  void _leftTemporaryChat(Conversation? previous, Conversation? next) {
    if (previous == null || previous.id == next?.id) return;
    if (isActiveConversationInPlaceRemap(ref, previous.id, next?.id)) {
      _keepUnderOwnerOf(next!);
      return;
    }
    _dropTemporary(previous.id);
  }

  /// The one place that lets the queue of the temporary chat [chatId] go: not
  /// while the chat is open or being saved, nor while its batch is admitted.
  /// Each of those asks here again as it ends.
  void _dropTemporary(String? chatId) {
    if (ref.read(activeConversationProvider)?.id == chatId ||
        _beingSaved.contains(chatId)) {
      return;
    }
    _drop((queue) => queue.temporary && queue.chatId == chatId);
  }

  /// The temporary chats being saved ([whileSaved]).
  final Set<String> _beingSaved = <String>{};

  /// Runs [save] of the temporary chat [chatId]. Left meanwhile, it keeps its
  /// queue until it is known whether it was saved ([savedAside]).
  Future<T> whileSaved<T>(String chatId, Future<T> Function() save) async {
    _beingSaved.add(chatId);
    try {
      return await save();
    } finally {
      _beingSaved.remove(chatId);
      if (ref.mounted) _dropTemporary(chatId);
    }
  }

  /// The temporary chat [fromId] was saved as [chat] after it was left: what
  /// waits in it goes once that chat is opened.
  void savedAside(String fromId, Conversation chat) {
    _moveQueue(fromId, chat.id);
    _keepUnderOwnerOf(chat);
  }

  /// A temporary chat that goes on as the account's [chat]
  /// ([takeAgreedEarlierMessages]), or was saved there
  /// ([saveTemporaryChat]), has its queue as that chat's.
  void _keepUnderOwnerOf(Conversation chat) {
    final kind = _chatOf(chat);
    _receivedBy[chat.id] = (kind, chatDraftQueueAccount(ref.read, kind));
    final temporary = _temporary(ref.read, chat, kind);
    for (final queue in state) {
      if (!queue.temporary ||
          queue.chatId != chat.id ||
          queue.kind == kind && temporary) {
        continue;
      }
      _replace(
        queue.id,
        (queue) => queue._copyWith(
          owner: (
            kind: kind,
            account: chatDraftQueueAccount(ref.read, kind),
            token: captureChatMutationOwner(ref, chat),
          ),
          temporary: temporary,
        ),
      );
    }
  }

  @override
  void _drop(bool Function(ChatDraftQueue queue) gone) {
    if (!ref.mounted) return;
    final dropped = [
      for (final queue in state)
        if (gone(queue) && !_admitting.contains(queue.id)) queue,
    ];
    if (dropped.isEmpty) return;
    state = [
      for (final queue in state)
        if (!dropped.contains(queue)) queue,
    ];
    for (final queue in dropped) {
      _answered.remove(queue.id);
      _alone.remove(queue.id);
      _releaseAttachments(queue.id, [
        for (final draft in queue.drafts) ...draft.attachmentIds,
      ]);
    }
  }

  /// The chats that went on under another id, by the old one: a draft removed
  /// before that is put back in the chat as it is now ([restoreDraft]).
  @override
  final Map<String, String> _movedChats = <String, String>{};

  /// Whose a chat became as it took a temporary one's place ([_movedChats]).
  final Map<String, (ChatDraftQueueChat, Object?)> _receivedBy =
      <String, (ChatDraftQueueChat, Object?)>{};

  /// [from], in the open chat [active] if that is the one it was in.
  ChatDraftQueue _asItIsNow(ChatDraftQueue from, Conversation active) {
    var chatId = from.chatId;
    while (_movedChats.containsKey(chatId)) {
      chatId = _movedChats[chatId]!;
    }
    if (chatId == from.chatId || chatId != active.id) return from;
    final kind = _chatOf(active);
    // Only under the account that received it.
    if (_receivedBy[chatId] != (kind, chatDraftQueueAccount(ref.read, kind))) {
      return from;
    }
    return from._copyWith(
      chatId: chatId,
      owner: (
        kind: kind,
        account: chatDraftQueueAccount(ref.read, kind),
        token: captureChatMutationOwner(ref, active),
      ),
      temporary: _temporary(ref.read, active, kind),
    );
  }

  /// [fromId] became [toId] in place (a new chat's server id, a temporary
  /// chat renewed, a Hermes answer continued in another session): its queue
  /// follows it.
  void _moveQueue(String fromId, String toId) {
    if (!ref.mounted || fromId == toId) return;
    _movedChats[fromId] = toId;
    var moved = false;
    final next = [
      for (final queue in state)
        if (queue.chatId == fromId &&
            chatDraftQueueAccount(ref.read, queue.kind) == queue.account)
          () {
            moved = true;
            return queue._copyWith(chatId: toId);
          }()
        else
          queue,
    ];
    if (!moved) return;
    state = next;
    _scheduleDrain();
  }

  /// Releases the files this queue captured for the given [attachmentIds].
  /// Each belongs to one draft of this queue alone, so a file another draft or
  /// queue holds at the same pathname is never touched.
  void _releaseAttachments(String queueId, List<String> attachmentIds) {
    ref
        .read(queuedDraftAttachmentsProvider.notifier)
        .release(queueId, attachmentIds);
  }

  /// Several signals can announce the same finished response. They are folded
  /// into one evaluation, and the admission itself is single-flight.
  @override
  void _scheduleDrain() {
    if (_drainScheduled) return;
    _drainScheduled = true;
    scheduleMicrotask(() {
      _drainScheduled = false;
      if (!ref.mounted) return;
      unawaited(_drainActive());
    });
  }

  Future<void> _drainActive() async {
    _comeBack();
    final queue = _active;
    if (queue == null ||
        queue.drafts.isEmpty ||
        queue.phase != ChatDraftQueuePhase.idle ||
        _waits ||
        ref.read(isLoadingConversationProvider) ||
        !_canDrainRoute(ref.read)) {
      return;
    }
    if (queue.admissionFailed) return;
    if (_left.contains(queue.id)) {
      _replace(
        queue.id,
        (queue) => queue._copyWith(admissionFailed: true, refusal: () => null),
      );
      return;
    }
    if (_holds(queue)) return;
    final alone = queue.draftById(_alone[queue.id] ?? '');
    final batch = alone == null ? queue.drafts : [alone];
    // One file that is still uploading, or failed, holds the whole batch.
    final held = ref.read(queuedDraftAttachmentsProvider);
    if (batch.any(
      (draft) =>
          chatDraftReadiness(queue, draft, held) != ChatDraftReadiness.ready,
    )) {
      return;
    }
    await _admit(queue.id, [for (final draft in batch) draft.id]);
  }

  /// Commits the drafts [draftIds] of one queue as a single turn.
  ///
  /// The batch is frozen: the drafts named now, in queue order, are the whole
  /// turn, and anything queued while it is admitted waits for the next one.
  /// Nothing leaves the queue until the send is committed, so a send refused
  /// before that keeps every draft. After that the turn belongs to the outbox,
  /// whatever happens next, and the drafts are never put back.
  Future<ChatDraftSendNowOutcome> _admit(
    String queueId,
    List<String> draftIds,
  ) async {
    if (!_admitting.add(queueId)) return ChatDraftSendNowOutcome.changed;
    try {
      final answers = _answered.remove(queueId);
      // An answer for one draft is for no other.
      final alone = _alone.remove(queueId);
      final mayUse = alone == null || draftIds.every((id) => id == alone);
      // What the batch waits for before its send counts it is on its way, too.
      return await onItsWay(
        ref,
        () => _admitClaimed(queueId, draftIds, mayUse ? answers : null),
      );
    } finally {
      _admitting.remove(queueId);
      if (ref.mounted) {
        final queue = state.where((queue) => queue.id == queueId).firstOrNull;
        if (queue != null) _dropTemporary(queue.chatId);
        _dropLeftShared();
        // A drain refused while this one ran is asked again: drafts queued
        // meanwhile go once this batch's answer is done.
        _scheduleDrain();
      }
    }
  }

  /// [_admit], with the queue's admission claimed.
  Future<ChatDraftSendNowOutcome> _admitClaimed(
    String queueId,
    List<String> draftIds,
    _BatchAnswers? answers,
  ) async {
    // A Stop settles the visible answer before the server has answered, so the
    // response being idle says nothing about its cancellation: a turn is not
    // admitted over one the server has not accepted, and a refused one is asked
    // again here.
    //
    // Nothing owed, nothing awaited: the batch is frozen in the same turn as
    // the queue was found on screen.
    Future<ChatDraftSendNowOutcome?>? settleOwedStops() {
      final cancelling = _owedCancellation(queueId);
      final owed = cancelling == null ? _owedStoppedAnswers(queueId) : null;
      if (cancelling == null && owed == null) return null;
      return () async {
        if (cancelling != null) {
          final refused = await _settleOwedWork(
            queueId,
            draftIds,
            cancelling,
            stop: true,
          );
          if (refused != null) return refused;
        }
        final stopped = owed ?? _owedStoppedAnswers(queueId);
        if (stopped != null) {
          final refused = await _settleOwedWork(queueId, draftIds, stopped);
          if (refused != null) return refused;
        }
        return null;
      }();
    }

    // Each step below may wait, and the composer is free meanwhile: a Stop
    // pressed, or a delete, merge or Save Chat begun, while one waits is
    // looked at again. The batch goes only after a pass that found nothing
    // owed, the host's wait done and no hold, awaiting nothing since.
    final heldChat = state
        .where((queue) => queue.id == queueId)
        .firstOrNull
        ?.chatId;
    var hostWaited = false;
    while (true) {
      final owed = settleOwedStops();
      if (owed != null) {
        final refused = await owed;
        if (refused != null) return refused;
        if (!ref.mounted) return ChatDraftSendNowOutcome.changed;
        continue;
      }
      // Nothing is owed now: a Stop once refused has gone through, so Send
      // Now has nothing left to ask again, whatever becomes of the batch.
      if (state.any((queue) => queue.id == queueId && queue.stopRefused)) {
        _replace(queueId, (queue) => queue._copyWith(stopRefused: false));
      }
      if (!hostWaited) {
        hostWaited = true;
        // A wait that fails, or a host that throws instead of waiting, admits
        // nothing: the drafts stay, as when a cancellation is refused.
        Future<bool>? settled;
        try {
          settled = ref
              .read(chatDraftQueueAdmissionWaitProvider)()
              ?.then((_) => true, onError: (Object _) => false);
        } catch (_) {
          settled = Future<bool>.value(false);
        }
        if (settled != null) {
          final refused = await _settleOwedWork(queueId, draftIds, settled);
          if (refused != null) return refused;
          if (!ref.mounted) return ChatDraftSendNowOutcome.changed;
          continue;
        }
      }
      // A delete, merge or Save Chat rewrites the transcript the batch would
      // join: the batch goes once it is done.
      if (chatTurnHeldByCore(ref, chatId: heldChat)) {
        await whileChatHeldByCore(ref, chatId: heldChat);
        if (!ref.mounted) return ChatDraftSendNowOutcome.changed;
        continue;
      }
      break;
    }
    // Waiting on the server (or the host) leaves the composer free, so another
    // answer may have started meanwhile. A turn is not sent over it: the drafts
    // stay whole, and the queue drains when that answer is done, as it does
    // after any other.
    if (!ref.mounted) return ChatDraftSendNowOutcome.changed;
    // Nor is it sent into a chat opened meanwhile: the batch is its own
    // chat's, and waits for it. An answer that failed meanwhile holds it.
    if (_active?.id != queueId ||
        _waits ||
        _left.contains(queueId) ||
        _holds(_active!)) {
      return _unfreeze(queueId);
    }
    final queue = state.where((queue) => queue.id == queueId).firstOrNull;
    if (queue == null) return ChatDraftSendNowOutcome.unavailable;
    final batch = [
      for (final draft in queue.drafts)
        if (draftIds.contains(draft.id)) draft,
    ];
    if (batch.isEmpty) return ChatDraftSendNowOutcome.unavailable;

    final held = ref.read(queuedDraftAttachmentsProvider);
    final fileIds = <String>[];
    final fileStates = <FileUploadState>[];
    for (final draft in batch) {
      if (chatDraftReadiness(queue, draft, held) != ChatDraftReadiness.ready) {
        return ChatDraftSendNowOutcome.blockedByUpload;
      }
      for (final file in chatDraftFiles(queue, draft, held)) {
        fileIds.add(file!.upload.fileId!);
        fileStates.add(file.upload);
      }
    }
    final frozenIds = [for (final draft in batch) draft.id];
    final text = [
      for (final draft in batch)
        if (draft.text.isNotEmpty) draft.text,
    ].join('\n\n');
    final contextAttachments = [
      for (final draft in batch) ...draft.contextAttachments,
    ];
    final toolIds = ref.read(selectedToolIdsProvider);

    _replace(
      queueId,
      (queue) => queue._copyWith(
        phase: ChatDraftQueuePhase.admitting,
        frozenDraftIds: frozenIds,
      ),
    );

    ChatSendPlaceholderHandle? placeholder;
    var committed = false;
    _batchGoes(queueId, frozenIds);
    try {
      await ref.read(chatDraftQueueSendProvider)(
        ref,
        text,
        fileIds.isEmpty ? null : fileIds,
        attachmentStates: fileStates,
        toolIds: toolIds.isEmpty ? null : toolIds,
        contextAttachments: contextAttachments,
        agreed: answers?.agreed,
        kept: _batches[queueId],
        // The chat is the queue's own by now, checked above.
        askedBy: answers?.question == null
            ? null
            : captureChatSendOwner(ref, question: answers!.question),
        onAssistantPlaceholderCreated: (handle) {
          placeholder = handle;
          if (_left.contains(queueId)) {
            handle.withdraw();
            throw ChatSendNotSent('Not sent: its account is left.');
          }
          _onTheirWay[queueId] = handle;
          _settled[queueId] = Completer();
        },
        onCommitted: () {
          if (committed) return;
          committed = true;
          _isSettled(queueId);
          _batchLeft(queueId, frozenIds);
          _commit(queueId, frozenIds);
        },
      );
      // A send that returns without committing sent nothing (a Hermes
      // connection that changed on the way, or a host that found the queue
      // held once it could send): the drafts stay.
      if (!committed) {
        if (ref.mounted && _active?.id == queueId && holdsNow()) {
          return _unfreeze(queueId);
        }
        throw ChatSendNotSent('the batch was not sent');
      }
      return ChatDraftSendNowOutcome.admitted;
    } catch (error, stackTrace) {
      if (committed) {
        // The outbox owns this turn now and replays it; the drafts stay sent.
        DebugLogger.error(
          'queued-drain-after-commit-failed',
          scope: 'chat/draft-queue',
          error: error,
          stackTrace: stackTrace,
        );
        return ChatDraftSendNowOutcome.admitted;
      }
      DebugLogger.error(
        'queued-admission-failed',
        scope: 'chat/draft-queue',
        error: error,
        stackTrace: stackTrace,
      );
      if (ref.mounted) {
        discardUncommittedChatSend(ref, placeholder);
        // Taken back for an account that stayed.
        if ((placeholder?.withdrawn ?? false) && !_left.contains(queueId)) {
          return _unfreeze(queueId);
        }
        _replace(
          queueId,
          (queue) => queue._copyWith(
            phase: ChatDraftQueuePhase.idle,
            frozenDraftIds: const <String>[],
            admissionFailed: true,
            refusal: () => _left.contains(queueId)
                ? null
                : chatErrorContentForException(error),
            refusalReason: () => error is ChatContextNotTakenException
                ? ChatDraftRefusalReason.contextNotTaken
                : null,
            fileRefusal: fileRefusalOf(error),
            backendRefusal: error is ChatBackendNotReadyException
                ? error.reason
                : null,
          ),
        );
      }
      return ChatDraftSendNowOutcome.admissionFailed;
    } finally {
      _isSettled(queueId);
      _batchOver(queueId, frozenIds);
    }
  }

  /// The batch was not sent and waits again, whole.
  ChatDraftSendNowOutcome _unfreeze(String queueId) {
    _replace(
      queueId,
      (queue) => queue.phase == ChatDraftQueuePhase.admitting
          ? queue._copyWith(
              phase: ChatDraftQueuePhase.idle,
              frozenDraftIds: const <String>[],
            )
          : queue,
    );
    return ChatDraftSendNowOutcome.changed;
  }

  /// The write of stopped answers the queue's owner still owes its chat, if any.
  /// A stop whose answers could not be stored leaves them owed, and a turn
  /// admitted over them would leave the server holding them as running.
  Future<bool>? _owedStoppedAnswers(String queueId) {
    final queue = state.where((queue) => queue.id == queueId).firstOrNull;
    if (queue == null) return null;
    return ref
        .read(chatMessagesProvider.notifier)
        .settlePendingStoppedAnswers(
          chatId: queue.chatId,
          database: queue.database,
          api: queue.api,
          authSessionEpoch: queue.authSessionEpoch,
        );
  }

  /// The server-side cancellation of a Stop the queue's owner still owes its
  /// chat, if any: one the server has not accepted yet, or refused.
  Future<bool>? _owedCancellation(String queueId) {
    final queue = state.where((queue) => queue.id == queueId).firstOrNull;
    if (queue == null) return null;
    return ref
        .read(chatMessagesProvider.notifier)
        .settlePendingCancellation(
          chatId: queue.chatId,
          database: queue.database,
          api: queue.api,
          authSessionEpoch: queue.authSessionEpoch,
        );
  }

  /// Waits for [owed] (a cancellation or the write of stopped answers) while the
  /// drafts of the batch are frozen. Null when the batch may go on. It belongs
  /// to the store, chat and sign-in it was captured under; if the conversation
  /// or account changed meanwhile, nothing is admitted and the queue is left for
  /// its own owner to drain.
  Future<ChatDraftSendNowOutcome?> _settleOwedWork(
    String queueId,
    List<String> draftIds,
    Future<bool> owed, {
    bool stop = false,
  }) async {
    final owner = captureChatMutationOwner(
      ref,
      ref.read(activeConversationProvider),
    );
    _replace(
      queueId,
      (queue) => queue._copyWith(
        phase: ChatDraftQueuePhase.admitting,
        frozenDraftIds: [
          for (final draft in queue.drafts)
            if (draftIds.contains(draft.id)) draft.id,
        ],
      ),
    );
    final stored = await owed;
    if (!ref.mounted) return ChatDraftSendNowOutcome.changed;
    final here =
        chatMutationTokenStillActive(ref, owner) && _active?.id == queueId;
    if (here && stored) return null;
    _replace(
      queueId,
      (queue) => queue._copyWith(
        phase: ChatDraftQueuePhase.idle,
        frozenDraftIds: const <String>[],
        admissionFailed: here ? true : queue.admissionFailed,
        refusal: here ? () => null : null,
        stopRefused: here && stop && !stored ? true : queue.stopRefused,
      ),
    );
    return here
        ? ChatDraftSendNowOutcome.admissionFailed
        : ChatDraftSendNowOutcome.changed;
  }

  /// The batch is committed: it leaves the queue, and its files with it.
  @override
  void _commit(String queueId, List<String> draftIds) {
    final queue = state.where((queue) => queue.id == queueId).firstOrNull;
    if (queue == null || !ref.mounted) return;
    final sent = [
      for (final draft in queue.drafts)
        if (draftIds.contains(draft.id)) draft,
    ];
    _replace(
      queueId,
      (queue) => queue._copyWith(
        drafts: [
          for (final draft in queue.drafts)
            if (!draftIds.contains(draft.id)) draft,
        ],
        phase: ChatDraftQueuePhase.idle,
        frozenDraftIds: const <String>[],
        admissionFailed: false,
        stopRefused: false,
        // Drafts left wait for the batch's own answer.
        answerUnseen: true,
      ),
    );
    _releaseAttachments(queueId, [
      for (final draft in sent) ...draft.attachmentIds,
    ]);
  }

  /// A local chat id became its server id: the queue keeps following its chat.
  void _followRemap(RemapEvent event) {
    if (event.entityKind != 'chat' || !ref.mounted) return;
    final database = ref.read(appDatabaseProvider);
    final api = ref.read(apiServiceProvider);
    final epoch = ref.read(openWebUiAuthSessionEpochProvider);
    // The Stop the chat still owes the server follows it before any queue is
    // evaluated again under its new id.
    ref
        .read(chatMessagesProvider.notifier)
        .followChatRemap(
          fromId: event.fromId,
          toId: event.toId,
          database: database,
          api: api,
          authSessionEpoch: epoch,
        );
    _moveQueue(event.fromId, event.toId);
  }
}
