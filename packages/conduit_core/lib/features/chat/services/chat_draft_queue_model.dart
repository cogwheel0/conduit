part of 'chat_draft_queue.dart';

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

  /// With the names picked in it as Open WebUI's markup.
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
    this.person,
    this.temporary = false,
    this.othersChat = false,
    this.phase = ChatDraftQueuePhase.idle,
    this.frozenDraftIds = const <String>[],
    this.admissionFailed = false,
    this.refusal,
    this.refusalReason,
    this.fileRefusal,
    this.backendRefusal,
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

  /// Who signed in to [account] in an Open WebUI chat, and where: the same once
  /// they have signed in again, which makes it another account. Null once what
  /// waits is not to come back.
  final Object? person;

  /// A temporary chat's: it goes with the chat, which cannot be opened again.
  final bool temporary;

  /// In another person's chat, of which nothing is stored: it waits there while
  /// the account is in use, and has no draft to go to after.
  final bool othersChat;

  /// Whether it is lost once its account is left.
  bool get goesWithAccount => temporary || othersChat;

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

  /// The file the last batch was refused for, for a UI to say in its own
  /// words; null for any other refusal.
  final FileRefusal? fileRefusal;

  /// Why the chat's backend did not take the last batch, for a UI to say in
  /// its own words; null for any other refusal.
  final ChatBackendNotReady? backendRefusal;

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
    ({
      ChatDraftQueueChat kind,
      Object? account,
      ChatMutationOwnerToken token,
    })?
    owner,
    bool? temporary,
    List<QueuedChatDraft>? drafts,
    ChatDraftQueuePhase? phase,
    List<String>? frozenDraftIds,
    bool? admissionFailed,
    String? Function()? refusal,
    ChatDraftRefusalReason? Function()? refusalReason,
    FileRefusal? fileRefusal,
    ChatBackendNotReady? backendRefusal,
    bool? held,
    bool? stopRefused,
    bool? answerUnseen,
  }) => ChatDraftQueue._(
    id: id,
    person: person,
    chatId: chatId ?? this.chatId,
    database: owner == null ? database : owner.token.openWebUiDatabase,
    api: owner == null ? api : owner.token.openWebUiApi,
    authSessionEpoch: owner == null
        ? authSessionEpoch
        : owner.token.openWebUiAuthSessionEpoch,
    drafts: drafts ?? this.drafts,
    kind: owner?.kind ?? kind,
    account: owner == null ? account : owner.account,
    temporary: temporary ?? this.temporary,
    othersChat: othersChat,
    phase: phase ?? this.phase,
    frozenDraftIds: frozenDraftIds ?? this.frozenDraftIds,
    admissionFailed: admissionFailed ?? this.admissionFailed,
    refusal: refusal == null ? this.refusal : refusal(),
    refusalReason: refusal == null ? this.refusalReason : refusalReason?.call(),
    fileRefusal: refusal == null ? this.fileRefusal : fileRefusal,
    backendRefusal: refusal == null ? this.backendRefusal : backendRefusal,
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
    ? shownQuestionText(draft.text)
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

/// The chats just saved whose first copy is not stored here yet: it would
/// replace the transcript without a turn begun before it, so what waits in them
/// waits on.
final chatsAwaitingCopyProvider =
    NotifierProvider<ChatsAwaitingCopy, Set<String>>(ChatsAwaitingCopy.new);

class ChatsAwaitingCopy extends Notifier<Set<String>> {
  @override
  Set<String> build() => const <String>{};

  /// [chatId] is one of them until [stored] ends.
  Future<void> until(String chatId, Future<void> stored) async {
    state = {...state, chatId};
    try {
      await stored;
    } finally {
      if (ref.mounted) state = {...state}..remove(chatId);
    }
  }
}

/// Whether what waits in the open chat waits for its first copy: the next
/// message goes behind it.
final queueAwaitsCopyProvider = Provider<bool>(_queueAwaitsCopy);

bool _queueAwaitsCopy(Ref ref) =>
    ref
        .watch(chatsAwaitingCopyProvider)
        .contains(ref.watch(activeConversationProvider.select((c) => c?.id))) &&
    ref.watch(activeChatDraftQueueProvider) != null;
