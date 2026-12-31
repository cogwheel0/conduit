// Saving a temporary chat to Open WebUI: the local-only transcript becomes a
// server conversation and the chat leaves temporary mode. The chat page
// calls it; the rules are tested here without Flutter.
import 'dart:async';

import 'package:conduit_core/features/chat/utils/shown_question_text.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/features/chat/services/chat_draft_queue.dart'
    show
        ChatDraftQueue,
        ChatDraftQueueController,
        ChatsAwaitingCopy,
        chatDraftQueueProvider,
        chatsAwaitingCopyProvider;
import 'package:conduit_core/features/chat/composer/composer_draft_binding.dart'
    show MessageBoxes, messageBoxesProvider;
import 'package:conduit_core/features/chat/composer/composer_draft_context.dart'
    show resolveComposerDraftContext;
import 'package:conduit_core/features/chat/composer/draft_boxes.dart';
import 'package:conduit_core/features/chat/services/chat_turn_gate.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/services/openwebui_session_request.dart';
import 'package:conduit_core/features/direct_connections/services/direct_chat_storage.dart'
    show directMessageRow;
import 'package:conduit_core/features/direct_connections/services/direct_model_registry.dart'
    show DirectModelSource, directBindingOf;
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/chat_title.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/conversation_parsing.dart'
    show storedMessagesById;
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/sync/sync_api_client.dart'
    show SyncApiClient, syncApiClientProvider;
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:riverpod/riverpod.dart';

/// What [saveTemporaryChat] did.
enum TemporaryChatSaveOutcome {
  /// The chat is now a server conversation.
  saved,

  /// The server has made the chat, but another one is on screen by now, which
  /// stays, or the temporary one was deleted: the saved one is in the list.
  savedAside,

  /// Nothing to do, or the chat on screen changed before the server was asked,
  /// or the account at any time.
  skipped,

  /// The server refused, the transcript could not be read, the chat went on
  /// faster than the server could be asked, or a chat it made without the last
  /// changes could not be deleted: the chat stays temporary.
  failed,
}

/// The saved chat's title: the first user message, cut at 50 characters,
/// or "New Chat" for an empty one.
String temporaryChatTitle(List<ChatMessage> messages) {
  if (messages.isEmpty) return kNewChatTitle;
  final first = messages.firstWhere(
    (message) => message.role == 'user',
    orElse: () => messages.first,
  );
  final content = shownQuestionText(first.content);
  if (content.isEmpty) return kNewChatTitle;
  return content.length > 50 ? '${content.substring(0, 50)}...' : content;
}

/// Saves the active temporary chat to the server and switches the chat to
/// it. [isCurrentOwner] is the page's check that the chat it started saving
/// is still the one on screen (the Flutter page's conversation generation).
/// A chat the user deleted meanwhile ([isDeleted]) is no longer open.
/// It is saved with [model], the one selected when not given.
///
/// The save is dropped ([TemporaryChatSaveOutcome.skipped]) if the API client
/// or the Open WebUI session changes on the way, or the chat before the server
/// is asked. Once it has made the chat, that one is saved whatever is on screen
/// ([TemporaryChatSaveOutcome.savedAside]); [onSavedAside] is told which.
///
/// The chat is held meanwhile ([chatTurnHoldsProvider]): a queued batch would
/// go to the temporary chat being replaced.
///
/// A message deleted, cut off by an edit or added while the server makes the
/// chat ([_Transcript]) has it make another, once, and the outbox deletes the
/// first: Open WebUI would delete the next question along with an answer. An
/// account that may not delete chats keeps the first, and a deleted message.
Future<TemporaryChatSaveOutcome> saveTemporaryChat(
  dynamic ref, {
  Model? model,
  bool Function()? isCurrentOwner,
  bool Function()? isDeleted,
  void Function(Conversation saved)? onSavedAside,
}) {
  if (ref.read(isChatStreamingProvider) == true ||
      ref.read(apiServiceProvider) == null) {
    return Future.value(TemporaryChatSaveOutcome.skipped);
  }
  final chatId = (ref.read(activeConversationProvider) as Conversation?)?.id;
  if (chatId == null) return Future.value(TemporaryChatSaveOutcome.skipped);
  final ChatTurnHolds holds = ref.read(chatTurnHoldsProvider.notifier);
  final ChatDraftQueueController queue = ref.read(
    chatDraftQueueProvider.notifier,
  );
  return holds.holding(
    chatId,
    () => queue.whileSaved(
      chatId,
      // Held: what must go again is put into this account's database, which may
      // be another's turn to be in use by then.
      () {
        final outcome = Completer<TemporaryChatSaveOutcome>();
        OpenWebUiAccountHold.during(ref, (account) async {
          Future<void> Function()? lastCopyGoes;
          outcome.complete(
            await _saveTemporaryChat(
              ref,
              account,
              model,
              isCurrentOwner,
              isDeleted,
              onSavedAside,
              (discard) => lastCopyGoes = discard,
            ),
          );
          await lastCopyGoes?.call();
        }).then<void>(
          (_) {},
          onError: (Object error, StackTrace stackTrace) => outcome.isCompleted
              ? _notDiscarded(error, stackTrace)
              : outcome.completeError(error, stackTrace),
        );
        return outcome.future;
      },
    ),
  );
}

/// [onceFailed] takes the delete of the last copy there is of a temporary chat
/// that is open. Nothing may be awaited between that look and the outcome: left
/// during a wait, the temporary chat would be gone, and the copy too.
Future<TemporaryChatSaveOutcome> _saveTemporaryChat(
  dynamic ref,
  OpenWebUiAccountHold account,
  Model? model,
  bool Function()? isCurrentOwner,
  bool Function()? isDeleted,
  void Function(Conversation saved)? onSavedAside,
  void Function(Future<void> Function() discard) onceFailed,
) async {
  // Typed: `ref` is dynamic, and an untyped Conversation would take
  // `const []` below as a List<dynamic>.
  final Conversation? source = ref.read(activeConversationProvider);
  final ApiService? api = ref.read(apiServiceProvider);
  if (source == null || api == null) return TemporaryChatSaveOutcome.skipped;
  final sourceId = conversationScopedId(source);

  bool sameSession() =>
      identical(ref.read(apiServiceProvider), api) && account.isCurrent;

  bool deleted() =>
      (isDeleted?.call() ?? false) ||
      (ref.read(deletedTemporaryChatsProvider) as Set<String>).contains(
        source.id,
      );

  bool isOpen() {
    if (deleted()) return false;
    final active = ref.read(activeConversationProvider);
    return active != null && conversationScopedId(active) == sourceId;
  }

  bool owns() => (isCurrentOwner?.call() ?? true) && isOpen() && sameSession();

  final transcript = _Transcript(ref, isOpen);
  try {
    transcript.history = (await readCompleteActiveChatHistory(ref)).messages;
    final folder = await folderOfAccount(ref, source.folderId);
    var messages = transcript.now;
    if (messages.isEmpty || !owns()) return TemporaryChatSaveOutcome.skipped;
    // Saved outside its folder it would look done. The chat stays open, to be
    // saved once the folders can be read.
    if (!folder.known) return TemporaryChatSaveOutcome.failed;

    // An administrator can have ruled it out during those waits.
    if (ref.read(temporaryChatEnforcedProvider) == true) {
      return TemporaryChatSaveOutcome.failed;
    }

    final Model? selectedModel = model ?? ref.read(selectedModelProvider);
    final direct = directBindingOf(selectedModel);
    final noteAnswerer = answererToNote(
      ref,
      [selectedModel],
      onlyAnswerer: true,
    );
    Future<Conversation> create() => api.createConversation(
      title: temporaryChatTitle(messages),
      messages: messages,
      // A connection the account keeps is known there by its provider's id.
      model: direct?.openWebUiModelId ?? selectedModel?.id ?? '',
      onDirectConnection: direct?.source == DirectModelSource.device,
      systemPrompt: source.systemPrompt,
      folderId: folder.id,
      chatParams: source.chatParams.isEmpty ? null : source.chatParams,
    );

    /// Whether [chat], made of [sent], is gone or about to be. One that stays
    /// is in the list, where the user can see it.
    Future<_Discarded> discard(
      Conversation chat,
      List<ChatMessage> sent,
    ) async {
      final gone = await _discard(
        ref,
        api,
        account,
        chat,
        sent,
        sameSession: sameSession,
      );
      if (gone != _Discarded.gone && sameSession()) _list(ref, chat);
      return gone;
    }

    var created = await create();
    await _keepDocumentText(account.database, created, messages);
    if (sameSession() && !transcript.isStill(messages)) {
      final first = (chat: created, messages: messages);
      messages = transcript.now;
      if (!(ref.read(
        openWebUiChatPermissionsProvider,
      ) as OpenWebUiChatPermissions).delete) {
        // It has all that was asked by then: only what is new would be lost.
        if (isOpen() && !transcript.onlyLost(first.messages)) {
          _list(ref, created);
          return TemporaryChatSaveOutcome.failed;
        }
        messages = first.messages;
      } else if (messages.isEmpty) {
        return await discard(created, first.messages) == _Discarded.gone
            ? TemporaryChatSaveOutcome.skipped
            : TemporaryChatSaveOutcome.failed;
      } else {
        try {
          // An answer still being written can't be saved yet.
          if (messages.any((message) => message.isStreaming)) {
            throw StateError('The chat went on during the save.');
          }
          created = await create();
        } catch (_) {
          if (isOpen() && sameSession()) {
            onceFailed(() => discard(first.chat, first.messages));
            rethrow;
          }
          // The temporary chat is gone: the first one is all there is.
          messages = first.messages;
        }
        if (!identical(created, first.chat)) {
          final gone = await discard(first.chat, first.messages);
          await _keepDocumentText(account.database, created, messages);
          if (isOpen() &&
              sameSession() &&
              (gone == _Discarded.failed || !transcript.isStill(messages))) {
            onceFailed(() => discard(created, messages));
            return TemporaryChatSaveOutcome.failed;
          }
        }
      }
    }
    // It exists now, whoever asked for it is gone or not.
    if (!sameSession()) return TemporaryChatSaveOutcome.skipped;
    noteAnswerer(created, account.database);
    (ref.read(draftBoxesProvider) as DraftBoxes).moved(
      sourceId,
      conversationScopedId(created),
    );
    if (!isOpen()) {
      // What was written in a deleted chat went with it.
      if (!deleted()) {
        temporaryChatSavedAside(ref, from: source, to: created);
        _waitForFirstCopy(ref, account.database, created.id);
      }
      _list(ref, created);
      onSavedAside?.call(created);
      return TemporaryChatSaveOutcome.savedAside;
    }

    // The created chat carries what it was created with, which is what the
    // temporary chat had been sent with.
    final Conversation saved = created.copyWith(
      messages: messages,
      chatParams: created.chatParams.isEmpty
          ? source.chatParams
          : created.chatParams,
    );
    ref.read(temporaryChatEnabledProvider.notifier).set(false);
    // The same chat under another id: its queue, draft, picked model and
    // place follow it.
    ref
        .read(activeConversationInPlaceRemapProvider.notifier)
        .mark(fromId: source.id, toId: saved.id);
    final IsManualModelSelection pick = ref.read(
      isManualModelSelectionProvider.notifier,
    );
    final picked = pick.pickIn(source) != null;
    ref.read(activeConversationProvider.notifier).set(saved);
    if (picked) pick.set(true);
    _list(ref, saved);
    _waitForFirstCopy(ref, account.database, saved.id);
    return TemporaryChatSaveOutcome.saved;
  } catch (error, stackTrace) {
    DebugLogger.error(
      'temporary-chat-save-failed',
      scope: 'chat/page',
      error: error,
      stackTrace: stackTrace,
    );
    return owns()
        ? TemporaryChatSaveOutcome.failed
        : TemporaryChatSaveOutcome.skipped;
  } finally {
    transcript.close();
  }
}

/// The temporary chat [from] was saved as [to] when another chat was open by
/// then: the messages that wait in it, and the words left in the message box,
/// go along. No remap is marked, as that is the open chat's.
void temporaryChatSavedAside(
  dynamic ref, {
  required Conversation from,
  required Conversation to,
}) {
  (ref.read(chatDraftQueueProvider.notifier) as ChatDraftQueueController)
      .savedAside(from.id, to);
  unawaited(
    (ref.read(messageBoxesProvider) as MessageBoxes).savedAside(
      from.id,
      resolveComposerDraftContext(
        ref.read,
        active: to,
        selected: null,
        pendingFolderId: null,
        temporaryEnabled: false,
      ),
    ),
  );
}

/// Where a message waits in the chat just saved as [chatId], it waits until the
/// server's copy is stored here ([chatsAwaitingCopyProvider]).
void _waitForFirstCopy(dynamic ref, AppDatabase? database, String chatId) {
  final List<ChatDraftQueue> queues = ref.read(chatDraftQueueProvider);
  if (!queues.any((queue) => queue.chatId == chatId)) return;
  final ChatsAwaitingCopy awaiting = ref.read(
    chatsAwaitingCopyProvider.notifier,
  );
  unawaited(awaiting.until(chatId, _firstCopy(ref, database, chatId)));
}

/// Ends once chat [chatId] is stored in [database], by its pull now or by a
/// later sync, or is known to be gone, here or on the server.
Future<void> _firstCopy(
  dynamic ref,
  AppDatabase? database,
  String chatId,
) async {
  final ProviderContainer container = ref is ProviderContainer
      ? ref
      : ref.container;
  final SyncApiClient? client = ref.read(syncApiClientProvider);
  // Not here yet reads as gone does: the database knows what it deleted since.
  final chats = database?.chatsDao;
  final since = chats?.beginServerRead() ?? 0;
  final over = Completer<void>();
  void end() {
    if (!over.isCompleted) over.complete();
  }

  /// Open WebUI answers 401 for a missing chat, and for an ended session too.
  Future<void> askWhetherGone() async {
    try {
      if (client == null || await client.probeChatExists(chatId)) return;
      await client.getChatListPage(1);
      end();
    } catch (_) {
      // Not known.
    }
  }

  // A sync that did not bring it may know why. Listened to from the start: the
  // chat's scope can close during any wait.
  final synced = container.listen(syncEngineProvider, (before, now) {
    if (before?.phase == SyncPhase.running && now.phase == SyncPhase.idle) {
      unawaited(askWhetherGone());
    }
  });
  try {
    try {
      final copy = await container
          .read(syncEngineProvider.notifier)
          .pullChatNow(chatId);
      if (copy == null) await askWhetherGone();
    } catch (error) {
      DebugLogger.warning(
        'saved-chat-first-copy-failed',
        scope: 'chat/save',
        data: {'errorType': error.runtimeType.toString()},
      );
      await askWhetherGone();
    }
    // Without one nothing is stored here that could take the transcript's
    // place.
    if (database == null || over.isCompleted) return;
    final row = database.select(database.chats)
      ..where((chat) => chat.id.equals(chatId));
    final stored = row.watchSingleOrNull().listen(
      (chat) {
        final settled = chat == null
            ? chats!.deletedAfterRead(chatId, since)
            : chat.bodySynced || chat.deleted;
        if (settled) end();
      },
      // Closed, with its account.
      onError: (_) => end(),
      onDone: end,
    );
    await over.future;
    await stored.cancel();
  } finally {
    synced.close();
  }
}

/// The messages of the chat being saved, as they are while it is open and as
/// they were when it was left. Compared with what the server was sent, whatever
/// changed them: a delete, an edit that cuts off what follows, a new answer.
final class _Transcript {
  _Transcript(dynamic ref, this._isOpen)
    : _container = ref is ProviderContainer ? ref : ref.container {
    _look();
    // A page can clear its messages just before it leaves the chat: they count
    // once the step they changed in is over.
    _changes = _container.listen(
      chatMessagesProvider,
      (_, _) => scheduleMicrotask(() {
        try {
          _look();
        } on StateError {
          // Its window closed in the same step.
        }
      }),
    );
  }

  final ProviderContainer _container;
  final bool Function() _isOpen;
  late final ProviderSubscription<List<ChatMessage>> _changes;
  bool _closed = false;

  /// The whole chat as it was read, of which the page may show only the end.
  List<ChatMessage> history = const [];
  List<ChatMessage> _shown = const [];
  final _everShown = <String>{};

  void _look() {
    if (_closed || !_isOpen()) return;
    _shown = _container.read(chatMessagesProvider);
    _everShown.addAll(_shown.map((message) => message.id));
  }

  List<ChatMessage> get now {
    _look();
    // Left, an answer is written no further.
    final shown = {
      for (final message in _shown)
        if (_isOpen() || !message.isStreaming) message.id: message,
    };
    return [
      for (final message in history)
        if (shown.remove(message.id) case final now?)
          now
        else if (!_everShown.contains(message.id))
          message,
      ...shown.values,
    ];
  }

  /// Whether the chat is still what was [sent].
  bool isStill(List<ChatMessage> sent) {
    (String, String, String?) said(ChatMessage message) =>
        (message.id, message.content, message.contextSummary);
    final now = this.now;
    return now.length == sent.length &&
        now.indexed.every((one) => said(one.$2) == said(sent[one.$1]));
  }

  /// Whether every message of it was [sent], word for word.
  bool onlyLost(List<ChatMessage> sent) {
    final words = {for (final message in sent) message.id: message.content};
    return now.every((message) => words[message.id] == message.content);
  }

  void close() {
    _closed = true;
    _changes.close();
  }
}

/// What became of a chat the server made that is not to stay.
enum _Discarded {
  /// Deleted, or the outbox has it.
  gone,

  /// Another device wrote in it: it is a chat of its own now.
  kept,

  /// Neither the database nor the server took the delete.
  failed,
}

/// Deletes [chat], which the server made of [sent] and nobody will see: by the
/// outbox, which asks until the server has done it, and no pull lists it
/// meanwhile.
Future<_Discarded> _discard(
  dynamic ref,
  ApiService api,
  OpenWebUiAccountHold account,
  Conversation chat,
  List<ChatMessage> sent, {
  required bool Function() sameSession,
}) async {
  if (sameSession() && await _wroteElsewhere(api, chat, sent)) {
    return _Discarded.kept;
  }
  final database = account.database;
  if (database != null && account.mayStore) {
    try {
      final ConversationLocks locks = ref.read(chatLocksProvider);
      await locks.runExclusive(
        chat.id,
        () => database.transaction(() async {
          await database.chatsDao.upsertEnvelopeStub(
            id: chat.id,
            title: chat.title,
            createdAt: chat.createdAt.millisecondsSinceEpoch ~/ 1000,
            updatedAt: chat.updatedAt.millisecondsSinceEpoch ~/ 1000,
          );
          await database.chatsDao.tombstoneWithOutbox(chat.id);
        }),
      );
      if (sameSession()) {
        final SyncEngine sync = ref.read(syncEngineProvider.notifier);
        sync.drainNowForDatabase(database).ignore();
      }
      return _Discarded.gone;
    } catch (error, stackTrace) {
      _notDiscarded(error, stackTrace);
    }
  }
  if (!sameSession()) return _Discarded.failed;
  try {
    await api.deleteConversation(chat.id);
    return _Discarded.gone;
  } catch (error, stackTrace) {
    _notDiscarded(error, stackTrace);
    return _Discarded.failed;
  }
}

/// Whether the server's copy of [chat] has a message that was not [sent]: a
/// turn on another device, which lists it for a moment. Unknown counts as no.
Future<bool> _wroteElsewhere(
  ApiService api,
  Conversation chat,
  List<ChatMessage> sent,
) async {
  try {
    final raw = await api
        .getChatRaw(chat.id)
        .timeout(const Duration(seconds: 5));
    final ids = {for (final message in sent) message.id};
    return raw != null && !ids.containsAll(storedMessagesById(raw).keys);
  } catch (_) {
    return false;
  }
}

void _notDiscarded(Object error, StackTrace stackTrace) => DebugLogger.error(
  'temporary-chat-copy-not-deleted',
  scope: 'chat/save',
  error: error,
  stackTrace: stackTrace,
);

/// Puts [saved] into the list of chats, before the next sync would.
void _list(dynamic ref, Conversation saved) {
  ref
      .read(conversationsProvider.notifier)
      .upsertConversation(
        saved.copyWith(
          messages: const <ChatMessage>[],
          updatedAt: DateTime.now(),
        ),
        trustFolderConversation:
            saved.folderId != null && saved.folderId!.isNotEmpty,
      );
  refreshConversationsCache(ref);
}

/// The text of the documents a Direct model read in [messages] did not go to
/// the server with [created]: it is kept in [database], for later questions.
Future<void> _keepDocumentText(
  AppDatabase? database,
  Conversation created,
  List<ChatMessage> messages,
) async {
  final rows = [
    for (final (index, message) in messages.indexed)
      if (message.files?.any((file) => file['source'] == 'direct_local') ??
          false)
        directMessageRow(
          chatId: created.id,
          message: message,
          parentId: index == 0 ? null : messages[index - 1].id,
          childrenIds: const [],
          orderIndex: index,
        ),
  ];
  if (database == null || rows.isEmpty) return;
  try {
    await database.chatsDao.upsertEnvelopeStub(
      id: created.id,
      title: created.title,
      createdAt: created.createdAt.millisecondsSinceEpoch ~/ 1000,
      updatedAt: created.updatedAt.millisecondsSinceEpoch ~/ 1000,
    );
    await database.messagesDao.keepDeviceText(created.id, rows);
  } catch (error, stackTrace) {
    // The chat is saved; only a later Direct question misses the document.
    DebugLogger.error(
      'temporary-chat-document-text-not-kept',
      scope: 'chat/save',
      error: error,
      stackTrace: stackTrace,
    );
  }
}
