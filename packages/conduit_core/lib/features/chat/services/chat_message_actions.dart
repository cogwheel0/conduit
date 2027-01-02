/// Chat page message actions: deleting a message group, re-sending an
/// edited user message, and undoing a Hermes chat's last turn.
///
/// The page owns only the presentation (the confirmation dialog, the edit
/// field and the error toast); the transcript, conversation and server
/// mutations live here, where they are tested without Flutter.
library;

import 'dart:async';

import 'package:conduit_core/features/direct_connections/providers/direct_mcp_rest.dart';
import 'package:conduit_core/auth/messages_on_their_way.dart';
import 'package:conduit_core/database/chat_database_repository.dart'
    show ChatStorageKind;
import 'package:conduit_core/features/chat/attachments/other_model_files.dart';
import 'package:conduit_core/features/chat/services/chat_send_route.dart'
    show chatSendTakesContext;
import 'package:conduit_core/features/chat/composer/sent_messages.dart';
import 'package:conduit_core/features/chat/providers/open_edits.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/services/chat_turn_gate.dart';
import 'package:conduit_core/features/chat/utils/file_utils.dart';
import 'package:conduit_core/features/chat/utils/message_targeting.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart'
    show
        HermesTranscriptPaging,
        HermesTranscriptPagingState,
        hermesApiServiceProvider,
        hermesTranscriptPagingProvider,
        shiftHermesPagingAfterUndo;
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_history_edit.dart';
import 'package:conduit_core/features/hermes/services/hermes_message_mapper.dart';
import 'package:conduit_core/features/chat/providers/attached_files_provider.dart';
import 'package:conduit_core/features/hermes/models/hermes_files_rule.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/file_refusal.dart';
import 'package:conduit_core/services/temporary_chat_summaries.dart';
import 'package:conduit_core/sync/kept_replies.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:conduit_core/utils/message_tree_utils.dart' as message_tree;

/// Every message id that deleting [messageIds] from [messages] removes
/// (a question goes with its answers, an answer alone). Hosts show its length in
/// the confirmation prompt: it is what [deleteChatMessageGroup] removes, by the
/// same plan.
Set<String> chatMessageIdsRemovedByDelete(
  List<ChatMessage> messages,
  List<String> messageIds,
) => _deletePlan(messages, messageIds).removed;

/// How many messages a person sees go as [messageIds] are deleted: the notice
/// under one that may have been sent is none.
int messagesSeenToGo(List<ChatMessage> messages, List<String> messageIds) {
  final removed = _deletePlan(messages, messageIds).removed;
  return removed.length -
      messages
          .where(
            (message) =>
                message.role == 'assistant' &&
                removed.contains(message.id) &&
                removed.length > 1 &&
                message.content.isEmpty &&
                message.error?.failure?.known == AnswerErrorCode.maybeSent,
          )
          .length;
}

/// Deleting [messageIds] from [messages] as [deleteChatMessageGroup] does:
/// the later first, each from the tree the one before it left, so each
/// removal only reparents rows already visited. What goes, and what stays.
({Set<String> removed, List<ChatMessage> left}) _deletePlan(
  List<ChatMessage> messages,
  List<String> messageIds,
) {
  final removed = <String>{};
  var left = messages;
  for (final id in messageIds.reversed) {
    removed.addAll(message_tree.openWebUiDeletedMessageIds(left, id));
    left = message_tree.deleteOpenWebUiMessageFromChatMessages(left, id);
  }
  return (removed: removed, left: left);
}

/// How a [deleteChatMessageGroup] call ended.
enum ChatMessageDeleteOutcome {
  /// Nothing matched the ids; no state changed.
  nothingToDelete,

  /// Removed locally. The server has deleted them too, or, for a chat stored
  /// here, is still to be told by the outbox and may refuse.
  deleted,

  /// The server rejected a delete. The transcript, active conversation and
  /// list entry were restored, except for messages the server had already
  /// deleted, which stay removed; the host should report an error.
  persistFailed,
}

/// An edit the user gave up before its transcript was cut: nothing was sent.
final class ChatEditCancelledException implements Exception {
  const ChatEditCancelledException();

  @override
  String toString() => 'ChatEditCancelledException: the edit was given up';
}

/// An edit asked of a view that closed before anything was sent (an account
/// change closes its chat's): nothing was cut or sent.
final class ChatViewClosedException implements Exception {
  const ChatViewClosedException();

  @override
  String toString() => 'ChatViewClosedException: the chat was closed';
}

/// Deletes every row of one grouped response (or one user message) from the
/// active chat, as the Flutter page's `_deleteMessageGroup` did after its
/// confirmation.
///
/// Ids are applied bottom-up so each removal only reparents rows already
/// visited. A removed streaming message has its transport stopped first. In a
/// chat stored here the messages are gone at once, and the outbox tells the
/// server. In any other server-backed chat each id is deleted on the server
/// first; a failure restores the state captured before the delete, minus the
/// ids the server confirmed, so the transcript never shows a message the server
/// no longer has.
///
/// [isStillCurrent] is checked after the server round trip: a view no longer
/// current is neither rolled back nor touched (the Flutter page passes its
/// `mounted`, the desktop's chat scope whether it is still open).
///
/// The chat is held meanwhile ([chatTurnHoldsProvider]): a queued batch sent
/// before the server answers would be lost from the transcript put back.
Future<ChatMessageDeleteOutcome> deleteChatMessageGroup(
  dynamic ref,
  List<String> messageIds, {
  bool Function()? isStillCurrent,
}) async {
  if (messageIds.isEmpty) return ChatMessageDeleteOutcome.nothingToDelete;
  if (putAwayUndecidedReply(ref, messageIds.first)) {
    return ChatMessageDeleteOutcome.deleted;
  }
  final forgetEdits = forgetsEditsOf(ref, messageIds);
  final holds = ref.read(chatTurnHoldsProvider.notifier) as ChatTurnHolds;
  final outcome = await holds.holding(
    (ref.read(activeConversationProvider) as Conversation?)?.id,
    () => _deleteChatMessageGroup(ref, messageIds, isStillCurrent),
  );
  if (outcome == ChatMessageDeleteOutcome.deleted) forgetEdits();
  return outcome;
}

Future<ChatMessageDeleteOutcome> _deleteChatMessageGroup(
  dynamic ref,
  List<String> messageIds,
  bool Function()? isStillCurrent,
) async {
  final latestMessages = List<ChatMessage>.from(
    ref.read(chatMessagesProvider) as List<ChatMessage>,
    growable: false,
  );
  final orderedIds = messageIds.reversed.toList(growable: false);
  final (removed: removedIds, :left) = _deletePlan(latestMessages, messageIds);
  if (removedIds.isEmpty) return ChatMessageDeleteOutcome.nothingToDelete;
  // A saved chat's summaries are its server's to keep.
  final updatedMessages =
      isTemporaryChat(
        (ref.read(activeConversationProvider) as Conversation?)?.id,
      )
      ? withoutSummariesOfDeleted(latestMessages, left)
      : left;

  final removedStreaming = [
    for (final candidate in latestMessages)
      if (removedIds.contains(candidate.id) && candidate.isStreaming) candidate,
  ];
  final messagesNotifier =
      ref.read(chatMessagesProvider.notifier) as ChatMessagesNotifier;
  if (removedStreaming.isNotEmpty) {
    // Stopped as Stop stops it, the stop owed until the server takes it.
    unawaited(
      stopRemovedAnswer(ref, removedStreaming.first, shown: latestMessages),
    );
    messagesNotifier.cancelActiveMessageStream();
  }
  messagesNotifier.setMessages(updatedMessages);

  final activeConversation =
      ref.read(activeConversationProvider) as Conversation?;
  if (activeConversation == null) return ChatMessageDeleteOutcome.deleted;

  final updatedConversation = inheritNativeHermesConversationProvenance(
    activeConversation,
    activeConversation.copyWith(
      messages: updatedMessages,
      updatedAt: DateTime.now(),
    ),
  );
  ref.read(activeConversationProvider.notifier).set(updatedConversation);
  ref.read(conversationsProvider.notifier).recordActivity(updatedConversation);

  final api = ref.read(apiServiceProvider);
  final isTemporary = isTemporaryChat(updatedConversation.id);
  final mayBeStored = isTemporary
      ? chatStorageKindOf(updatedConversation) == ChatStorageKind.openWebUi
      : api != null && conversationUsesOpenWebUiStorage(updatedConversation);
  if (!mayBeStored && (api == null || isTemporary)) {
    return ChatMessageDeleteOutcome.deleted;
  }
  final goneOnServer = <String>{};
  final movedOnServer = <String, String?>{};
  var chatId = updatedConversation.id;
  try {
    final here = mayBeStored
        ? await deleteOpenWebUiMessagesHere(
            ref,
            chatId,
            orderedIds,
            shown: removedIds,
          )
        : null;
    if (here != null) {
      chatId = here;
    } else if (!isTemporary) {
      final ApiService server = api;
      await deleteKeepingRepliesWith(
        server,
        chatId,
        orderedIds,
        delete: (id) => server.deleteConversationMessage(chatId, id),
        onChanged: (gone, moved) {
          goneOnServer.addAll(gone);
          movedOnServer.addAll(moved);
        },
      );
    }
  } catch (error, stackTrace) {
    DebugLogger.error(
      'delete-message-persist-failed',
      scope: 'chat/actions',
      error: error,
      stackTrace: stackTrace,
    );
    if (isStillCurrent != null && !isStillCurrent()) {
      return ChatMessageDeleteOutcome.persistFailed;
    }
    // Put back only what the server still has, where it has it now: a message's
    // delete there can leave tool rows that the plan here takes along, and what
    // is to stay was moved first.
    var restoredMessages = message_tree.chatMessagesWithout(
      latestMessages,
      goneOnServer,
      parents: movedOnServer,
    );
    // The answers this delete stopped come back stopped: nothing streams them.
    final stoppedIds = {for (final message in removedStreaming) message.id};
    if (stoppedIds.isNotEmpty) {
      restoredMessages = [
        for (final message in restoredMessages)
          stoppedIds.contains(message.id)
              ? message.copyWith(isStreaming: false)
              : message,
      ];
    }
    // The server may have made the chat meanwhile: it keeps its new id.
    final open = ref.read(activeConversationProvider) as Conversation?;
    final moved =
        isTemporary &&
        isActiveConversationInPlaceRemap(ref, activeConversation.id, open?.id);
    final before = moved ? open! : activeConversation;
    final restoredConversation =
        identical(restoredMessages, latestMessages) && !moved
        ? before
        : inheritNativeHermesConversationProvenance(
            before,
            before.copyWith(messages: restoredMessages),
          );
    messagesNotifier.setMessages(restoredMessages);
    ref.read(activeConversationProvider.notifier).set(restoredConversation);
    ref
        .read(conversationsProvider.notifier)
        .recordActivity(restoredConversation);
    return ChatMessageDeleteOutcome.persistFailed;
  }
  // A view closed meanwhile (an account change closes its chat's) is not
  // touched: its providers are gone.
  if (isStillCurrent == null || isStillCurrent()) {
    ref.read(conversationsProvider.notifier).trustConversation(chatId);
  }
  return ChatMessageDeleteOutcome.deleted;
}

final RegExp _fileIdPattern = RegExp(r'/api/v1/files/([^/]+)(?:/content)?$');

const _uploadedTypes = {'file', 'image'};

/// The uploaded-file ids an edited [message] re-sends with its new text.
///
/// Prefers `attachmentIds`; otherwise reads the `files` array for uploaded
/// files and images only, taking a file's id from its `id` or its
/// `/api/v1/files/{id}` URL. Any other entry Open WebUI writes (a note, a
/// chat, a canvas, a folder, pasted text, a machine's file) has an id that
/// is no file's, and a Hermes local descriptor is a historical reference,
/// not an upload.
List<String>? editedMessageAttachmentIds(ChatMessage message) {
  final attachmentIds = message.attachmentIds;
  if (attachmentIds != null && attachmentIds.isNotEmpty) {
    final ids = attachmentIds
        .map((id) => id.trim())
        .where((id) => id.isNotEmpty)
        .toList(growable: false);
    if (ids.isNotEmpty) return ids;
  }

  final files = message.files;
  if (files == null || files.isEmpty) return null;

  final ids = <String>[];
  final seen = <String>{};
  void addId(String? value) {
    final id = value?.trim();
    if (id == null || id.isEmpty || !seen.add(id)) return;
    ids.add(id);
  }

  for (final file in files) {
    if (!_uploadedTypes.contains(file['type'])) continue;
    if (file['source'] == 'hermes_local') continue;
    final explicitId = file['id']?.toString();
    if (explicitId != null && explicitId.trim().isNotEmpty) {
      addId(explicitId);
      continue;
    }
    final fileUrl = getFileUrl(file);
    if (fileUrl == null) continue;
    addId(_fileIdPattern.firstMatch(fileUrl)?.group(1) ?? fileUrl);
  }
  return ids.isEmpty ? null : ids;
}

/// Re-sends the user message [messageId] with [newText] as a new turn, as
/// the Flutter bubble's inline edit did: a native Hermes chat replays through
/// Hermes; any other chat drops the message and everything after it, then
/// sends the edited text (with the message's uploads and the selected tools)
/// through [durableSend].
///
/// Returns false when there is nothing to do (blank text, unchanged text of a
/// question that has its answer, or the message is gone). A failed send rethrows, so the host can report it.
///
/// [onTaken] runs once when the edit is the chat's for good: the send says so
/// itself ([ChatSendPlaceholderHandle.accepted]), its run has started, or Hermes
/// may have it in a chat of its own, or, in a chat kept nowhere but on its page,
/// it is shown. Until then the words
/// are only the host's, which keeps them. A send that ends without that has
/// failed and leaves the chat as it was; a failure after it is the answer's.
///
/// [onShown] is told the ids of the edited question and its answer, once both
/// are in the transcript.
///
/// [isStillCurrent] is checked once the backend is ready, before the
/// transcript is cut: a view no longer current is neither read nor written,
/// and nothing is sent ([ChatViewClosedException]).
///
/// [isCancelled] says whether the user gave the edit up (Cancel, Stop). It is
/// asked at that moment too ([ChatEditCancelledException]), in a native Hermes
/// chat again before its run is made ready, and not after: a send that is under
/// way ends as a stopped one does.
Future<bool> resendEditedUserMessage(
  dynamic ref, {
  required String messageId,
  required String newText,
  bool Function()? isStillCurrent,
  bool Function()? isCancelled,
  void Function()? onTaken,
  void Function(String question, String answer)? onShown,
  void Function(ChatSendPlaceholderHandle handle)?
  onAssistantPlaceholderCreated,

  /// The person's yes to what this takes to the account's server.
  EarlierMessagesYes? agreed,

  /// The model it was asked of; the chat's now without one.
  TurnModel? model,
  // Its backend is waited for before the send counts the message itself.
}) => onItsWay(ref, () async {
  if (_changesNothing(ref, messageId, newText)) return false;
  // If the app ends before the chat has it, its words are in the chat's draft.
  final kept = keepEditedMessage(
    ref,
    newText.trim(),
    question: (ref.read(chatMessagesProvider) as List<ChatMessage>)
        .where((message) => message.id == messageId)
        .firstOrNull,
  );
  // Its editor has the words again, unless that was closed with the chat.
  void notSent() => isStillCurrent?.call() ?? true
      ? kept?.refused()
      : kept?.notSent();
  try {
    final sent = await _resendEdited(
      ref,
      kept,
      messageId: messageId,
      text: newText.trim(),
      isStillCurrent: isStillCurrent,
      isCancelled: isCancelled,
      onTaken: onTaken,
      onShown: onShown,
      onAssistantPlaceholderCreated: onAssistantPlaceholderCreated,
      agreed: agreed,
      model: model,
    );
    // Who took it has said so. A send also ends quietly, as when it is stopped or
    // the app quits: the edit stands in its chat then, and nobody has it.
    sent && kept != null ? standsUntaken(ref, kept) : notSent();
    return sent;
  } catch (error) {
    // One that Hermes didn't take stays kept: its editor has the words only until
    // the app ends. Saved once more, or cancelled there, it is let go.
    final keeps =
        error is HermesTurnRefused && (isStillCurrent?.call() ?? true);
    if (!keeps) notSent();
    rethrow;
  }
});

/// The user gave up the edit of question [messageId] that Hermes refused.
void giveUpRefusedEdit(dynamic ref, String messageId) =>
    (ref.read(sentMessagesProvider) as SentMessages).safe(messageId);

bool _changesNothing(dynamic ref, String messageId, String newText) {
  final messages = ref.read(chatMessagesProvider) as List<ChatMessage>;
  final index = indexOfMessageId(messages, messageId);
  final text = newText.trim();
  return index < 0 ||
      text.isEmpty ||
      text == messages[index].content &&
          !isUnansweredQuestion(messages, messageId);
}

Future<bool> _resendEdited(
  dynamic ref,
  SentMessage? kept, {
  required String messageId,
  required String text,
  required bool Function()? isStillCurrent,
  required bool Function()? isCancelled,
  required void Function()? onTaken,
  required void Function(String question, String answer)? onShown,
  required void Function(ChatSendPlaceholderHandle handle)?
  onAssistantPlaceholderCreated,
  required EarlierMessagesYes? agreed,
  required TurnModel? model,
}) async {
  var told = false;
  void taken() {
    if (told) return;
    told = true;
    onTaken?.call();
  }

  // Before the transcript is cut: the send's own preparation (the mixed
  // chat's connection offer, then the answering backend), so a refusal
  // leaves the transcript as it was.
  bool closed() => isStillCurrent != null && !isStillCurrent();
  void requireWanted() {
    if (closed()) throw const ChatViewClosedException();
    if (isCancelled?.call() ?? false) throw const ChatEditCancelledException();
  }

  var asked = captureChatSendOwner(ref, model: model);
  Future<void>? prepare() {
    final prepared = prepareChatTurnBackend(
      ref,
      agreed: agreed,
      question: asked.question,
      model: asked.model,
    );
    return prepared == null
        ? readyToTakeEarlierMessages(ref, agreed)
        : prepared.then((_) => readyToTakeEarlierMessages(ref, agreed));
  }

  final prepared = prepare();
  if (prepared != null) {
    try {
      await prepared;
    } catch (_) {
      // What the wait met is moot for a view that has gone, or a cancelled
      // edit.
      requireWanted();
      rethrow;
    }
  }
  requireWanted();
  if (_changesNothing(ref, messageId, text)) return false;
  final messages = ref.read(chatMessagesProvider) as List<ChatMessage>;
  final index = indexOfMessageId(messages, messageId);
  final original = messages[index];
  // One turn at a time in a LibreChat chat: refused before the transcript
  // changes, so nothing it shows goes and the edit can be sent once the
  // reply is done.
  final openChat = ref.read(activeConversationProvider) as Conversation?;
  if (isLibreChatConversation(openChat) &&
      isLibreChatReplyRunning(ref, openChat)) {
    throw const LibreChatReplyRunningException();
  }

  ChatSendPlaceholderHandle? pendingSend;
  List<ChatMessage>? cut;
  ChatSendOwner? cutFor;
  // A chat kept nowhere but on its page has the edit once it is shown there.
  final pageOnly =
      openChat == null ||
      ref.read(reviewerModeProvider) == true ||
      (chatStorageKindOf(openChat) == null && isTemporaryChat(openChat.id));
  bool isTaken() {
    final sent = pendingSend;
    return told || sent != null && (sent.accepted || pageOnly);
  }

  try {
    final active = ref.read(activeConversationProvider) as Conversation?;
    if (isNativeHermesConversation(active)) {
      await regenerateEditedHermesUserMessage(
        ref,
        messageId: messageId,
        content: text,
        kept: kept,
        // Once more once the cut is found, which can wait.
        requireWanted: requireWanted,
        question: asked.question,
        onShown: (answer) => onShown?.call(messageId, answer),
        onTaken: taken,
      );
      taken();
      return true;
    }
    // Nothing could send it: refused before the transcript is cut.
    final selected = turnModelNow(ref, agreed, asked.model);
    if (selected == null) {
      throw StateError('No model is selected to send the edit with.');
    }
    // Sent again it takes the composer's notes and pages where a send does:
    // refused before the transcript is cut. Elsewhere it leaves them be.
    final takesContext = chatSendTakesContext(
      chatSendRouteFactsFor(ref, chat: active, model: selected),
    );
    if (takesContext && !chatSendTrayIsCurrent(ref, asked)) {
      throw ChatSendNotSent('Not sent: what it takes along changed.');
    }
    final resent = isLibreChatConversation(active)
        ? reattachLibreChatFiles(ref, original)
        : editedMessageAttachmentIds(original);
    // Refused before the transcript is cut: the message's files sent again
    // to Hermes in a chat its server keeps would be stored there anew. The
    // send checks the same states again and so cannot refuse after the cut.
    final states = List<FileUploadState>.of(
      ref.read(attachedFilesProvider) as List<FileUploadState>,
    );
    ensureHermesFilesStayInHermesChats(
      toHermes: isHermesModel(selected),
      chatId: active?.id,
      attachmentIds: resent,
      states: states,
    );
    // Only a send to the Open WebUI server takes context. Refused here, as
    // the send itself would refuse it only after the cut.
    if (takesContext) {
      refuseOtherModelFiles(
        messageFileIds(original),
        taken: (id) => !isDeviceDocumentId(id),
        states: states,
        files: original.files ?? const [],
        reason: FileRefusalReason.notSentWithEdit,
      );
    }
    final keep = truncateMessagesAfterId(
      messages,
      messageId,
      includeTarget: false,
    );
    if (takeAgreedEarlierMessages(ref, agreed, asked.model)) {
      asked = captureChatSendOwner(
        ref,
        question: asked.question,
        model: asked.model,
      );
    }
    (ref.read(chatMessagesProvider.notifier) as ChatMessagesNotifier)
        .setMessages(keep);
    cut = ref.read(chatMessagesProvider) as List<ChatMessage>;
    cutFor = captureChatSendOwner(ref);
    final toolIds = ref.read(toolIdsInUseProvider) as List<String>;
    await durableSend(
      ref,
      text,
      resent,
      attachmentStates: states,
      contextAttachments: takesContext ? null : const [],
      toolIds: toolIds.isNotEmpty ? toolIds : null,
      onAssistantPlaceholderCreated: (handle) {
        pendingSend = handle..takenBackUnlessAccepted = true;
        (ref.read(chatMessagesProvider.notifier) as ChatMessagesNotifier)
            .storeOnlyOnceAccepted(handle);
        onAssistantPlaceholderCreated?.call(handle);
        onShown?.call(handle.userMessageId!, handle.assistantMessageId);
      },
      // A Direct or Hermes answer is stored by then, and runs on.
      onTurnStarted: taken,
      backendPrepared: true,
      askedBy: asked,
      mayBeHeld: false,
      agreed: agreed,
      sent: kept,
    );
    requireEditTaken(ref, cut);
    // A send can also end without going out, and says so by nothing else.
    if (!isTaken()) {
      Error.throwWithStackTrace(
        pendingSend?.failure ?? ChatSendNotSent('Not sent: it never started.'),
        StackTrace.current,
      );
    }
    taken();
    return true;
  } catch (error) {
    if (closed()) rethrow;
    final sent = pendingSend;
    if (isTaken()) {
      recoverFailedChatSend(ref, error, sent);
      taken();
      rethrow;
    }
    // Not taken, and nothing else has changed the page since: the message
    // and what followed it are shown again.
    discardUncommittedChatSend(ref, sent);
    final current = ref.read(activeConversationProvider) as Conversation?;
    final page = ref.read(chatMessagesProvider) as List<ChatMessage>;
    if (cut != null &&
        cutFor != null &&
        chatSendAccountIsCurrent(ref, cutFor) &&
        (isSameStoredConversation(openChat, current) ||
            isActiveConversationInPlaceRemap(ref, openChat?.id, current?.id))) {
      if (_sameMessageIds(page, cut)) {
        (ref.read(chatMessagesProvider.notifier) as ChatMessagesNotifier)
            .setMessages([
              // One changed since is newer than what was cut.
              if (page.isNotEmpty) ...[
                ...page.take(page.length - 1),
                _linkedAs(messages[page.length - 1], page.last),
              ],
              ...messages.sublist(cut.length),
            ]);
      }
      // A backend that ended the answer copied the page into the open chat,
      // the edit with it.
      if (current != null && !identical(current.messages, openChat?.messages)) {
        ref
            .read(activeConversationProvider.notifier)
            .set(
              current.copyWith(
                messages: ref.read(chatMessagesProvider) as List<ChatMessage>,
              ),
            );
      }
    }
    rethrow;
  }
}

/// [message] with the links it had [before] a send linked it to its question.
ChatMessage _linkedAs(ChatMessage before, ChatMessage message) {
  const key = 'childrenIds';
  final links = before.metadata?[key];
  final metadata = <String, dynamic>{...?message.metadata}..remove(key);
  if (links != null) metadata[key] = links;
  return message.copyWith(metadata: metadata.isEmpty ? null : metadata);
}

bool _sameMessageIds(List<ChatMessage> left, List<ChatMessage> right) {
  if (left.length != right.length) return false;
  for (var index = 0; index < left.length; index++) {
    if (left[index].id != right[index].id) return false;
  }
  return true;
}

/// Sessions with an undo in flight: a second undo would read the same last
/// turn and drop another one on the server.
final Set<String> _hermesUndoing = <String>{};

/// Undoes the last turn of the active Hermes Desktop Gateway chat: its last
/// user message and everything after it leave the chat and the session's
/// stored transcript, so other Hermes apps see the same history.
///
/// A last turn that never reached the session leaves only the chat. One the
/// session holds but cannot be matched for certain, or one followed by turns
/// the chat does not show, is refused rather than dropping the wrong turn.
/// Returns false when there is nothing to undo here, or an undo of this
/// chat is already running.
Future<bool> undoLastHermesTurn(dynamic ref) async {
  final active = ref.read(activeConversationProvider) as Conversation?;
  final service = ref.read(hermesApiServiceProvider);
  final sessionId = active?.metadata['hermesSessionId'];
  if (!isNativeHermesConversation(active) ||
      service is! HermesDesktopApiService ||
      sessionId is! String) {
    return false;
  }
  if (!_hermesUndoing.add(sessionId)) return false;
  try {
    return await _undoLastHermesTurn(ref, active!, service, sessionId);
  } finally {
    _hermesUndoing.remove(sessionId);
  }
}

/// Moves a tail-paged chat's window down by the rows the undo took off the
/// end, so the next older page starts where the chat now ends rather than
/// past rows this chat has not shown yet.
void _shiftHermesPagingAfterUndo(
  dynamic ref,
  String sessionId,
  List<Map<String, dynamic>> transcript,
  int? undoneRow,
) {
  if (undoneRow == null) return;
  final paging = ref.read(hermesTranscriptPagingProvider)
      as HermesTranscriptPagingState?;
  final shifted = shiftHermesPagingAfterUndo(
    paging,
    sessionId: sessionId,
    removedRowIds: <int>{
      for (final row in transcript.skip(undoneRow)) ?hermesTranscriptRowId(row),
    },
  );
  if (identical(shifted, paging)) return;
  (ref.read(hermesTranscriptPagingProvider.notifier) as HermesTranscriptPaging)
      .set(shifted);
}

bool _sameUserTurns(List<ChatMessage> left, List<ChatMessage> right) {
  List<String> turns(List<ChatMessage> messages) => [
    for (final message in messages)
      if (message.role == 'user') message.id,
  ];
  final a = turns(left);
  final b = turns(right);
  if (a.length != b.length) return false;
  for (var index = 0; index < a.length; index++) {
    if (a[index] != b[index]) return false;
  }
  return true;
}

Future<bool> _undoLastHermesTurn(
  dynamic ref,
  Conversation active,
  HermesDesktopApiService service,
  String sessionId,
) async {
  final scopedId = conversationScopedId(active);
  List<ChatMessage> shown() =>
      ref.read(chatMessagesProvider) as List<ChatMessage>;
  final messages = List<ChatMessage>.of(shown());
  final lastUser = messages.lastIndexWhere(
    (message) => message.role == 'user',
  );
  if (lastUser < 0) return false;
  if (messages.any((message) => message.isStreaming)) {
    throw StateError('A reply is still running in this Hermes chat.');
  }

  final transcript = await service.getCurrentSessionMessages(sessionId);
  final userRows = <int>[
    for (var row = 0; row < transcript.length; row++)
      if (hermesTranscriptUserContent(transcript[row]) != null) row,
  ];
  final row = hermesTranscriptUserRowIndex(
    transcript: transcript,
    messages: messages,
    index: lastUser,
  );
  final ordinal = hermesSentUserTurnsBefore(messages, lastUser);
  final stored = row != null && userRows.isNotEmpty && row == userRows.last;
  var previousUser = lastUser - 1;
  while (previousUser >= 0 &&
      (messages[previousUser].role != 'user' ||
          hermesUserTurnNeverSent(messages, previousUser))) {
    previousUser--;
  }
  final previousRow = previousUser >= 0
      ? hermesTranscriptUserRowIndex(
          transcript: transcript,
          messages: messages,
          index: previousUser,
          inPlaceOnly: true,
        )
      : null;
  final previousUserPos = previousRow == null
      ? -1
      : userRows.indexOf(previousRow);
  final expectedRowCount = previousUserPos >= 0 ? previousUserPos + 1 : ordinal;
  if (!stored &&
      !hermesUserTurnNeverSent(messages, lastUser) &&
      (row != null || userRows.length > expectedRowCount)) {
    throw StateError(
      'The last turn could not be found in the Hermes chat. Reopen the chat '
      'and try again.',
    );
  }
  // The legacy undo drops whatever turn is last: one sent from this chat
  // while the transcript was read would be dropped instead.
  if (!_sameUserTurns(shown(), messages)) {
    throw StateError('The Hermes chat changed. Try again.');
  }
  if (stored &&
      !await service.undoLastTurn(
        sessionId,
        rowId: hermesTranscriptRowId(transcript[row]),
      )) {
    // Hermes dropped nothing: the chat keeps the turn the session kept.
    throw StateError('Hermes did not undo the last turn.');
  }
  final current = ref.read(activeConversationProvider) as Conversation?;
  if (current == null || !conversationMatchesScopedId(current, scopedId)) {
    return true;
  }
  // Only the undone turn leaves: anything sent since stays.
  final undone = {for (final message in messages.skip(lastUser)) message.id};
  if (!shown().any((message) => undone.contains(message.id))) {
    // The chat was opened again meanwhile, and its messages may be read
    // from before the undo: it reads the transcript again instead.
    service.refreshShortenedTranscript(sessionId);
    return true;
  }
  final kept = List<ChatMessage>.unmodifiable([
    for (final message in shown())
      if (!undone.contains(message.id)) message,
  ]);
  // The words of an edit that is undone are let go with it.
  (ref.read(sentMessagesProvider) as SentMessages).safe(messages[lastUser].id);
  (ref.read(chatMessagesProvider.notifier) as ChatMessagesNotifier)
      .setMessages(kept);
  _shiftHermesPagingAfterUndo(ref, sessionId, transcript, row);
  final updated = inheritNativeHermesConversationProvenance(
    current,
    current.copyWith(messages: kept, updatedAt: DateTime.now()),
  );
  ref.read(activeConversationProvider.notifier).set(updated);
  return true;
}
