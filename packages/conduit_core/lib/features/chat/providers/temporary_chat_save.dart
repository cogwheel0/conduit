// Saving a temporary chat to Open WebUI: the local-only transcript becomes a
// server conversation and the chat leaves temporary mode. The chat page
// calls it; the rules are tested here without Flutter.
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/chat/services/chat_turn_gate.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/direct_connections/services/direct_chat_storage.dart'
    show directMessageRow;
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/utils/debug_logger.dart';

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

  /// The server refused or the transcript could not be read.
  failed,
}

/// The saved chat's title: the first user message, cut at 50 characters,
/// or "New Chat" for an empty one.
String temporaryChatTitle(List<ChatMessage> messages) {
  if (messages.isEmpty) return 'New Chat';
  final first = messages.firstWhere(
    (message) => message.role == 'user',
    orElse: () => messages.first,
  );
  final content = first.content;
  if (content.isEmpty) return 'New Chat';
  return content.length > 50 ? '${content.substring(0, 50)}...' : content;
}

/// Saves the active temporary chat to the server and switches the chat to
/// it. [isCurrentOwner] is the page's check that the chat it started saving
/// is still the one on screen (the Flutter page's conversation generation).
/// A chat the user deleted meanwhile ([isDeleted]) is no longer open.
///
/// The save is dropped ([TemporaryChatSaveOutcome.skipped]) if the API client
/// or the Open WebUI session changes on the way, or the chat before the server
/// is asked. Once it has made the chat, that one is saved whatever is on screen
/// ([TemporaryChatSaveOutcome.savedAside]); [onSavedAside] is told which.
///
/// The chat is held meanwhile ([chatTurnHoldsProvider]): a queued batch would
/// go to the temporary chat being replaced.
Future<TemporaryChatSaveOutcome> saveTemporaryChat(
  dynamic ref, {
  bool Function()? isCurrentOwner,
  bool Function()? isDeleted,
  void Function(Conversation saved)? onSavedAside,
}) {
  if (ref.read(isChatStreamingProvider) == true) {
    return Future.value(TemporaryChatSaveOutcome.skipped);
  }
  return (ref.read(chatTurnHoldsProvider.notifier) as ChatTurnHolds).holding(
    (ref.read(activeConversationProvider) as Conversation?)?.id,
    () => _saveTemporaryChat(ref, isCurrentOwner, isDeleted, onSavedAside),
  );
}

Future<TemporaryChatSaveOutcome> _saveTemporaryChat(
  dynamic ref,
  bool Function()? isCurrentOwner,
  bool Function()? isDeleted,
  void Function(Conversation saved)? onSavedAside,
) async {
  // Typed: `ref` is dynamic, and an untyped Conversation would take
  // `const []` below as a List<dynamic>.
  final Conversation? source = ref.read(activeConversationProvider);
  final ApiService? api = ref.read(apiServiceProvider);
  if (source == null || api == null) return TemporaryChatSaveOutcome.skipped;
  final sourceId = conversationScopedId(source);
  final authEpoch = ref.read(openWebUiAuthSessionEpochProvider);
  final AppDatabase? database = ref.read(appDatabaseProvider);

  bool sameSession() =>
      identical(ref.read(apiServiceProvider), api) &&
      identical(ref.read(openWebUiAuthSessionEpochProvider), authEpoch);

  bool isOpen() {
    if (isDeleted?.call() ?? false) return false;
    final active = ref.read(activeConversationProvider);
    return active != null && conversationScopedId(active) == sourceId;
  }

  bool owns() =>
      (isCurrentOwner?.call() ?? true) && isOpen() && sameSession();

  try {
    final List<ChatMessage> messages = (await readCompleteActiveChatHistory(
      ref,
    )).messages;
    final folder = await folderOfAccount(ref, source.folderId);
    if (messages.isEmpty || !owns()) return TemporaryChatSaveOutcome.skipped;
    // Saved outside its folder it would look done. The chat stays open, to be
    // saved once the folders can be read.
    if (!folder.known) return TemporaryChatSaveOutcome.failed;

    // An administrator can have ruled it out during those waits.
    if (ref.read(temporaryChatEnforcedProvider) == true) {
      return TemporaryChatSaveOutcome.failed;
    }

    final Model? selectedModel = ref.read(selectedModelProvider);
    final Conversation created = await api.createConversation(
      title: temporaryChatTitle(messages),
      messages: messages,
      model: selectedModel?.id ?? '',
      systemPrompt: source.systemPrompt,
      folderId: folder.id,
      chatParams: source.chatParams.isEmpty ? null : source.chatParams,
    );
    await _keepDocumentText(database, created, messages);
    // It exists now, whoever asked for it is gone or not.
    if (!sameSession()) return TemporaryChatSaveOutcome.skipped;
    if (!isOpen()) {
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
    ref.read(activeConversationProvider.notifier).set(saved);
    _list(ref, saved);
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
  }
}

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
