/// Drafts queued behind a running response, on every backend but a Hermes
/// Desktop Gateway (which keeps a queue of its own).
///
/// Like Open WebUI's own queue, every draft waiting when the response finishes
/// is combined into one next message (text joined by a blank line, attachments
/// in order) and sent once. Drafts live in session memory only: a restart loses
/// them, which the composer says when it queues one.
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

import 'package:conduit_core/features/chat/attachments/attachment_routing.dart'
    show AttachmentDestination;
import 'package:conduit_core/features/chat/composer/composer_availability.dart'
    show isHermesDesktopComposer;
import 'package:conduit_core/features/chat/models/chat_context_attachment.dart';
import 'package:conduit_core/features/chat/providers/attached_files_provider.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/providers/context_attachments_provider.dart';
import 'package:conduit_core/features/chat/services/chat_turn_gate.dart';
import 'package:conduit_core/features/direct_connections/direct_connections.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart'
    show hermesActiveConnectionIdProvider;
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart'
    show isNativeHermesConversation;
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart'
    show activeLibreChatAccountProvider;
import 'package:conduit_core/features/librechat/providers/librechat_sync_providers.dart'
    show libreChatActiveGenerationsProvider;
import 'package:conduit_core/features/tools/providers/tools_providers.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/models/chat_comparison.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart'
    show PrimaryAccountKind, primaryAccountKindProvider;
import 'package:conduit_core/sync/id_remapper.dart' show RemapEvent;
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:conduit_core/utils/debug_logger.dart';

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

/// Whether a draft's files are ready to send.
enum ChatDraftReadiness {
  ready,

  /// A file is still uploading, so the whole queue waits.
  uploading,

  /// A file failed or is gone. The draft stays editable; nothing is dropped.
  failed,
}

/// One queued message: what the composer held when it was queued.
@immutable
final class QueuedChatDraft {
  const QueuedChatDraft({
    required this.id,
    required this.text,
    this.attachmentIds = const <String>[],
    this.contextAttachments = const <ChatContextAttachment>[],
  });

  final String id;
  final String text;

  /// The draft's files, in the order they were attached. Each names the
  /// [QueuedDraftAttachment] this draft's queue captured for it, where its
  /// upload keeps reporting. A pathname never identifies one.
  final List<String> attachmentIds;
  final List<ChatContextAttachment> contextAttachments;

  QueuedChatDraft copyWith({String? text, List<String>? attachmentIds}) =>
      QueuedChatDraft(
        id: id,
        text: text ?? this.text,
        attachmentIds: attachmentIds ?? this.attachmentIds,
        contextAttachments: contextAttachments,
      );
}

/// Where a queue is in handing its drafts over.
enum ChatDraftQueuePhase {
  idle,

  /// Send-now is stopping the running response before it admits one draft.
  stopping,

  /// A frozen batch is being admitted to the outbox.
  admitting,
}

/// The drafts waiting on one conversation, with the owner they were queued
/// under.
@immutable
final class ChatDraftQueue {
  const ChatDraftQueue._({
    required this.id,
    required this.chatId,
    required this.database,
    required this.api,
    required this.authSessionEpoch,
    required this.drafts,
    required this.kind,
    required this.account,
    this.temporary = false,
    this.phase = ChatDraftQueuePhase.idle,
    this.frozenDraftIds = const <String>[],
    this.admissionFailed = false,
    this.refusal,
    this.refusalReason,
    this.held = false,
    this.stopRefused = false,
    this.answerUnseen = false,
  });

  final String id;

  /// Who keeps the chat, which decides the account the queue belongs to.
  final ChatDraftQueueChat kind;

  /// The account or connection the queue was made under, as [kind] names it
  /// ([chatDraftQueueAccount]): another one never shows or drains it.
  final Object? account;

  /// A temporary chat's: it goes with the chat, which cannot be opened again.
  final bool temporary;

  /// The conversation's id, following a local-to-server remap.
  final String chatId;
  final Object? database;
  final Object? api;
  final Object? authSessionEpoch;
  final List<QueuedChatDraft> drafts;
  final ChatDraftQueuePhase phase;

  /// The drafts a stop or an admission is working on right now. They cannot be
  /// edited or removed; any others can.
  final List<String> frozenDraftIds;

  /// The last batch was refused before it was committed. The drafts are still
  /// here; nothing sends them again until the user retries.
  final bool admissionFailed;

  /// Why the last batch was refused, in the send's own words
  /// ([chatErrorContentForException]); null when it says nothing more.
  final String? refusal;

  /// Why the last batch was refused, where a UI has words of its own for
  /// it; null for any other refusal.
  final ChatDraftRefusalReason? refusalReason;

  /// The answer the drafts waited for failed: they wait for the user's Send
  /// ([ChatDraftQueueController.retryAdmission]), or for a later answer that
  /// ends well, rather than following it into the same failure.
  final bool held;

  /// A Stop the queue asked for (Send Now's, or one a batch was owed) was
  /// refused by the server, whose task may still be running: Send Now
  /// stays offered, to ask it again.
  final bool stopRefused;

  /// The answer the drafts wait for has not been seen to end: it may have
  /// ended while its chat was not on screen, where nothing watches it. The
  /// chat's last answer, as the chat shows it again, settles [held] before
  /// the queue goes.
  final bool answerUnseen;

  ChatDraftQueue _copyWith({
    String? chatId,
    List<QueuedChatDraft>? drafts,
    ChatDraftQueuePhase? phase,
    List<String>? frozenDraftIds,
    bool? admissionFailed,
    String? Function()? refusal,
    ChatDraftRefusalReason? Function()? refusalReason,
    bool? held,
    bool? stopRefused,
    bool? answerUnseen,
  }) => ChatDraftQueue._(
    id: id,
    chatId: chatId ?? this.chatId,
    database: database,
    api: api,
    authSessionEpoch: authSessionEpoch,
    drafts: drafts ?? this.drafts,
    kind: kind,
    account: account,
    temporary: temporary,
    phase: phase ?? this.phase,
    frozenDraftIds: frozenDraftIds ?? this.frozenDraftIds,
    admissionFailed: admissionFailed ?? this.admissionFailed,
    refusal: refusal == null ? this.refusal : refusal(),
    refusalReason: refusal == null ? this.refusalReason : refusalReason?.call(),
    held: held ?? this.held,
    stopRefused: stopRefused ?? this.stopRefused,
    answerUnseen: answerUnseen ?? this.answerUnseen,
  );

  QueuedChatDraft? draftById(String draftId) =>
      drafts.where((draft) => draft.id == draftId).firstOrNull;

  bool isFrozen(String draftId) => frozenDraftIds.contains(draftId);
}

/// A reason a batch was refused that a UI says in its own words.
enum ChatDraftRefusalReason {
  /// It carries context its chat's model cannot use
  /// ([ChatContextNotTakenException]).
  contextNotTaken,
}

/// Whether [queue]'s Send Now (stop the running answer, then send one
/// draft) is offered: while an answer runs in its chat ([answering], the
/// chat's [chatMainAnswerActiveProvider]), or while a Stop it asked for is
/// refused and owed. Held after a failed answer, or refused with nothing
/// to stop, the queue's own Send (or Try Again) is the way.
bool chatDraftSendNowOffered(ChatDraftQueue queue, {required bool answering}) =>
    queue.phase == ChatDraftQueuePhase.idle && (answering || queue.stopRefused);

/// What became of a send-now request.
enum ChatDraftSendNowOutcome {
  /// The draft was committed as the next turn.
  admitted,

  /// There is no such draft, or the conversation cannot take a queued turn.
  unavailable,

  /// The draft has a file that is not ready.
  blockedByUpload,

  /// The server did not accept the stop, so nothing was sent.
  stopFailed,

  /// The conversation or account changed while the response was stopping.
  changed,

  /// The turn was refused before it was committed. The draft is still queued.
  admissionFailed,
}

/// Where [draftId] goes back among [ids], given [seenOrder], the ids in the
/// order the user saw when it was removed (the draft included).
///
/// It goes right after the nearest draft that preceded it there and is still
/// in [ids], else right before the nearest one that followed it. Neighbours
/// that left meanwhile, or were removed and are not back yet, are skipped, so
/// drafts removed one after another and put back in any order end up in the
/// order they started in. With no neighbour left, or no [seenOrder], it goes
/// to [fallback], clamped to [ids].
int chatDraftRestoreIndex(
  List<String> ids, {
  required List<String> seenOrder,
  required String draftId,
  required int fallback,
}) {
  final at = seenOrder.indexOf(draftId);
  if (at >= 0) {
    for (var i = at - 1; i >= 0; i--) {
      final found = ids.indexOf(seenOrder[i]);
      if (found >= 0) return found + 1;
    }
    for (var i = at + 1; i < seenOrder.length; i++) {
      final found = ids.indexOf(seenOrder[i]);
      if (found >= 0) return found;
    }
  }
  return fallback.clamp(0, ids.length);
}

/// [draft]'s files in order, found among the files [queue] itself captured. A
/// file another queue holds, under another account or on another chat, is never
/// one of them, even at the same pathname. A file that is no longer held is
/// null.
List<QueuedDraftAttachment?> chatDraftFiles(
  ChatDraftQueue queue,
  QueuedChatDraft draft,
  List<QueuedDraftAttachment> held,
) => [
  for (final id in draft.attachmentIds)
    held
        .where((entry) => entry.queueId == queue.id && entry.id == id)
        .firstOrNull,
];

/// What [draft] is shown as: its words, else the names of its files.
String chatDraftPreview(
  ChatDraftQueue queue,
  QueuedChatDraft draft,
  List<QueuedDraftAttachment> held,
) => draft.text.isNotEmpty
    ? draft.text
    : [
        for (final file in chatDraftFiles(queue, draft, held))
          ?file?.upload.fileName,
      ].join(', ');

/// Whether [draft]'s files are all uploaded, judged against [held].
ChatDraftReadiness chatDraftReadiness(
  ChatDraftQueue queue,
  QueuedChatDraft draft,
  List<QueuedDraftAttachment> held,
) {
  var uploading = false;
  for (final entry in chatDraftFiles(queue, draft, held)) {
    final file = entry?.upload;
    if (file == null) return ChatDraftReadiness.failed;
    switch (file.status) {
      case FileUploadStatus.failed:
        return ChatDraftReadiness.failed;
      case FileUploadStatus.pending:
      case FileUploadStatus.uploading:
        uploading = true;
      case FileUploadStatus.completed:
        if (file.fileId == null) return ChatDraftReadiness.failed;
    }
  }
  return uploading ? ChatDraftReadiness.uploading : ChatDraftReadiness.ready;
}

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
/// Hermes connection; this device's database.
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
      ChatDraftQueueChat.device => read(appDatabaseProvider),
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
      read(temporaryChatEnabledProvider) == true;
}

/// Whether a draft may be queued now: a response is running on a conversation
/// that takes queued turns. Existing drafts stay visible and manageable
/// whatever this says.
final chatDraftQueueOfferProvider = Provider<bool>(_chatDraftQueueOffer);

bool _chatDraftQueueOffer(Ref ref) {
  if (!ref.watch(chatMainAnswerActiveProvider)) return false;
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
  chatDraftQueueProvider.overrideWith(ChatDraftQueueController.new),
  chatDraftQueueAdmissionWaitProvider.overrideWith(_turnGateAdmissionWait),
  chatTurnHoldsProvider.overrideWith(ChatTurnHolds.new),
];

/// How a queue hands its batch over: the send every ordinary message uses
/// ([durableSend]), with [ref] the queue's own. [attachmentStates] are the
/// batch's files, held by the queue, whose ids are [fileIds]: the send checks
/// and takes those, not the composer's. [onCommitted] runs once the send
/// has committed the batch ([durableSend]'s own): from then on the batch is
/// the send's, whatever becomes of its answer.
typedef ChatDraftQueueSend = Future<void> Function(
  dynamic ref,
  String text,
  List<String>? fileIds, {
  required List<FileUploadState> attachmentStates,
  List<String>? toolIds,
  List<ChatContextAttachment>? contextAttachments,
  void Function(ChatSendPlaceholderHandle handle)?
  onAssistantPlaceholderCreated,
  void Function()? onCommitted,
});

/// The send a queue's batch goes through. [durableSend] everywhere mobile
/// runs; a host that follows each turn it starts (the desktop daemon, which
/// projects a chat scope's turns onto its windows) overrides it in its chat
/// scopes, so a turn the queue starts is followed like any other.
final chatDraftQueueSendProvider = Provider<ChatDraftQueueSend>(
  (_) => _durableQueueSend,
);

/// What a queue's batch waits for before it is admitted, once the stop or the
/// stopped answers the chat owed are settled; null when it waits for nothing.
typedef ChatDraftQueueAdmissionWait = Future<void>? Function();

/// What a batch waits for before it is admitted: it runs after the batch's
/// answer has ended and before the batch is admitted, and is the chat's turn
/// gate ([untilChatQuietForTurn]) as the host's [chatTurnGateSettingsProvider]
/// tunes it. On the phone that is a delete, merge or Save Chat still out, and
/// otherwise nothing, so the batch goes the moment its answer ends. The
/// composer is free meanwhile, as while a Stop waits on the server: a message
/// sent then goes first, and the batch follows that answer. A wait that fails
/// admits nothing, and the drafts stay.
final chatDraftQueueAdmissionWaitProvider =
    Provider<ChatDraftQueueAdmissionWait>(_turnGateAdmissionWait);

ChatDraftQueueAdmissionWait _turnGateAdmissionWait(Ref ref) =>
    () => untilChatQuietForTurn(ref);

Future<void> _durableQueueSend(
  dynamic ref,
  String text,
  List<String>? fileIds, {
  required List<FileUploadState> attachmentStates,
  List<String>? toolIds,
  List<ChatContextAttachment>? contextAttachments,
  void Function(ChatSendPlaceholderHandle handle)?
  onAssistantPlaceholderCreated,
  void Function()? onCommitted,
}) => durableSend(
  ref,
  text,
  fileIds,
  attachmentStates: attachmentStates,
  toolIds: toolIds,
  contextAttachments: contextAttachments,
  onAssistantPlaceholderCreated: onAssistantPlaceholderCreated,
  onCommitted: onCommitted,
);

class ChatDraftQueueController extends Notifier<List<ChatDraftQueue>> {
  bool _drainScheduled = false;

  /// The queues whose batch is being admitted ([_admit]). One admission runs
  /// per queue, claimed before its first wait: a drain asked for meanwhile
  /// (reading the queue can itself ask for one) never sends the same drafts
  /// again once the host's wait lets both through.
  final Set<String> _admitting = <String>{};
  bool _lifetimeNoticeShown = false;

  /// True the first time it is asked in a session. Queued drafts do not survive
  /// a restart, and the composer says so once, when the first one is queued.
  bool takeLifetimeNotice() {
    final first = !_lifetimeNoticeShown;
    _lifetimeNoticeShown = true;
    return first;
  }

  @override
  List<ChatDraftQueue> build() {
    void reevaluate(dynamic previous, dynamic next) => _scheduleDrain();
    ref.listen<bool>(chatMainAnswerActiveProvider, (previous, next) {
      if (previous == true && !next) _answerEnded();
      if (previous != true && next) _answerStarted();
      _scheduleDrain();
    });
    ref.listen<Conversation?>(activeConversationProvider, (previous, next) {
      _leftTemporaryChat(previous, next);
      _scheduleDrain();
    });
    ref.listen(activeConversationInPlaceRemapProvider, (_, remap) {
      if (remap != null) _moveQueue(remap.fromId, remap.toId);
    });
    ref.listen(primaryAccountKindProvider, reevaluate);
    ref.listen(activeLibreChatAccountProvider, reevaluate);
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

  ChatDraftQueue? get _active => _queueForActive(ref.read, state);

  int _indexOf(String queueId) =>
      state.indexWhere((queue) => queue.id == queueId);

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
  QueuedChatDraft? enqueue(String text) {
    final trimmed = text.trim();
    final tray = ref.read(attachedFilesProvider);
    if ((trimmed.isEmpty && tray.isEmpty) ||
        !ref.read(chatMainAnswerActiveProvider) ||
        !_queueableRoute(ref.read)) {
      return null;
    }
    final active = ref.read(activeConversationProvider)!;
    final owner = captureChatMutationOwner(ref, active);
    final kind = _chatOf(active);

    final context = ref.read(contextAttachmentsProvider);
    refuseContextNotTaken(ref, chat: active, context: context);
    final existing = _active;
    final queueId = existing?.id ?? const Uuid().v4();
    // Each file is captured for this queue under an id of its own, so it stays
    // this draft's file however its upload is later replaced.
    final filesTo = _filesTo(kind);
    final held = [
      for (final file in tray)
        QueuedDraftAttachment(
          id: const Uuid().v4(),
          queueId: queueId,
          upload: file,
          destination: filesTo,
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
          temporary:
              isTemporaryChat(active.id) &&
              kind == ChatDraftQueueChat.openWebUi &&
              ref.read(temporaryChatEnabledProvider) == true,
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
    ref.read(contextAttachmentsProvider.notifier).clear();
    return draft;
  }

  /// Replaces a draft's text. A draft being sent cannot change.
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
            if (draft.id == draftId) draft.copyWith(text: trimmed) else draft,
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
    if (current == null) {
      state = [
        ...state,
        ChatDraftQueue._(
          id: from.id,
          chatId: from.chatId,
          database: from.database,
          api: from.api,
          authSessionEpoch: from.authSessionEpoch,
          drafts: [draft],
          kind: from.kind,
          account: from.account,
          temporary: from.temporary,
          held: from.held,
          answerUnseen: from.answerUnseen,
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
          destination: held.destination,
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
  /// a failed answer go (the user's Send).
  void retryAdmission() {
    final queue = _active;
    if (queue == null || !(queue.admissionFailed || queue.held)) return;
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

    // The cancellation is certified for the conversation and account that were
    // on screen when the user asked, however long the server takes to answer.
    final owner = captureChatMutationOwner(
      ref,
      ref.read(activeConversationProvider),
    );
    final queueId = queue.id;
    _replace(
      queueId,
      (queue) => queue._copyWith(
        phase: ChatDraftQueuePhase.stopping,
        frozenDraftIds: [draftId],
      ),
    );
    try {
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
          (queue) => queue._copyWith(admissionFailed: true, stopRefused: true),
        );
        return ChatDraftSendNowOutcome.stopFailed;
      }
      if (!chatMutationTokenStillActive(ref, owner) ||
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

  /// Where a [kind] chat's files went when attached: a Direct model's (in an
  /// Open WebUI chat too) stay on this device, as Hermes's and Apple's do.
  AttachmentDestination _filesTo(ChatDraftQueueChat kind) {
    final model = ref.read(selectedModelProvider);
    final direct =
        model != null &&
        (hasReservedDirectIdentity(model) ||
            ref.read(directModelRegistryProvider).resolve(model) != null);
    return switch (kind) {
      ChatDraftQueueChat.libreChat => AttachmentDestination.libreChat,
      ChatDraftQueueChat.hermes => AttachmentDestination.hermes,
      ChatDraftQueueChat.device => AttachmentDestination.device,
      ChatDraftQueueChat.openWebUi when direct => AttachmentDestination.device,
      ChatDraftQueueChat.openWebUi => AttachmentDestination.openWebUi,
    };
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

  void _answerStarted() {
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
    if (previous == null ||
        previous.id == next?.id ||
        isActiveConversationInPlaceRemap(ref, previous.id, next?.id)) {
      return;
    }
    _drop((queue) => queue.temporary && queue.chatId == previous.id);
  }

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
      _releaseAttachments(queue.id, [
        for (final draft in queue.drafts) ...draft.attachmentIds,
      ]);
    }
  }

  /// [fromId] became [toId] in place (a new chat's server id, a temporary
  /// chat renewed, a Hermes answer continued in another session): its queue
  /// follows it.
  void _moveQueue(String fromId, String toId) {
    if (!ref.mounted || fromId == toId) return;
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
    final queue = _active;
    if (queue == null ||
        queue.drafts.isEmpty ||
        queue.phase != ChatDraftQueuePhase.idle ||
        ref.read(chatMainAnswerActiveProvider) ||
        ref.read(isLoadingConversationProvider) ||
        !_canDrainRoute(ref.read)) {
      return;
    }
    final unseen = queue.answerUnseen || _answerStartedIn.contains(queue.id);
    if (unseen ? _settleHold(queue) : queue.held) return;
    if (queue.admissionFailed) return;
    // One file that is still uploading, or failed, holds the whole queue.
    final held = ref.read(queuedDraftAttachmentsProvider);
    if (queue.drafts.any(
      (draft) =>
          chatDraftReadiness(queue, draft, held) != ChatDraftReadiness.ready,
    )) {
      return;
    }
    await _admit(queue.id, [for (final draft in queue.drafts) draft.id]);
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
      return await _admitClaimed(queueId, draftIds);
    } finally {
      _admitting.remove(queueId);
      if (ref.mounted) {
        // A temporary chat left while its batch waited is gone, and its
        // queue with it ([_leftTemporaryChat] let it be meanwhile).
        final open = ref.read(activeConversationProvider)?.id;
        _drop((q) => q.id == queueId && q.temporary && q.chatId != open);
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
        _active!.held ||
        ref.read(chatMainAnswerActiveProvider)) {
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
    try {
      await ref.read(chatDraftQueueSendProvider)(
        ref,
        text,
        fileIds.isEmpty ? null : fileIds,
        attachmentStates: fileStates,
        toolIds: toolIds.isEmpty ? null : toolIds,
        contextAttachments: contextAttachments,
        onAssistantPlaceholderCreated: (handle) => placeholder = handle,
        onCommitted: () {
          if (committed) return;
          committed = true;
          _commit(queueId, frozenIds);
        },
      );
      // A send that returns without committing sent nothing (a Hermes
      // connection that changed on the way): the drafts stay.
      if (!committed) {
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
        _replace(
          queueId,
          (queue) => queue._copyWith(
            phase: ChatDraftQueuePhase.idle,
            frozenDraftIds: const <String>[],
            admissionFailed: true,
            refusal: () => chatErrorContentForException(error),
            refusalReason: () => error is ChatContextNotTakenException
                ? ChatDraftRefusalReason.contextNotTaken
                : null,
          ),
        );
      }
      return ChatDraftSendNowOutcome.admissionFailed;
    }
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
        stopRefused: here && stop && !stored ? true : queue.stopRefused,
      ),
    );
    return here
        ? ChatDraftSendNowOutcome.admissionFailed
        : ChatDraftSendNowOutcome.changed;
  }

  /// The batch is committed: it leaves the queue, and its files with it.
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
