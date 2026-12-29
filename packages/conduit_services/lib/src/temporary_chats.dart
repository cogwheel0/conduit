import 'package:conduit_core/database/chat_database_repository.dart'
    show ChatStorageKind;
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show folderOfAccount;
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart'
    show isHermesSessionConversation;
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/providers/account_change_chats.dart'
    show
        ChatOwner,
        accountAnsweredIn,
        chatOwnerOf,
        keepAccountAnswered,
        temporaryChatIsTheDevices;
import 'package:conduit_core/providers/app_providers.dart'
    show chatStorageKindOf, isTemporaryChat;
import 'package:riverpod/riverpod.dart' show ProviderContainer;

/// Conversations the server never stores.
///
/// A temporary chat has a `local:` id, which Open WebUI declines to persist
/// and the sync engine never pulls. Something still has to remember what
/// was said, or the second message goes out without the first. That
/// something is this, in memory. It is forgotten when the daemon exits,
/// which is the point of the feature.
final class TemporaryChats {
  final Map<String, List<ChatMessage>> _transcripts =
      <String, List<ChatMessage>>{};

  /// The chat each transcript is of, without its messages: its own settings,
  /// its folder, its model and which backend it is.
  final Map<String, Conversation> _chats = <String, Conversation>{};

  /// Ids deleted in this process. An answer still running, or a chat scope
  /// still lingering, would otherwise write a deleted chat back.
  final Set<String> _deleted = <String>{};

  /// The chat that took another's place, by the old id: a temporary one, or
  /// the stored one it was saved as.
  final Map<String, String> _successors = <String, String>{};

  /// Ids whose chat is kept here no more, for whatever reason.
  final Set<String> _ended = <String>{};

  static bool isTemporary(String? chatId) => isTemporaryChat(chatId);

  /// Whether [conversation] is a temporary chat stored nowhere: a scope's,
  /// or the one the app has open.
  static bool isUnstored(Conversation? conversation) =>
      conversation != null &&
      isTemporaryChat(conversation.id) &&
      chatStorageKindOf(conversation) != ChatStorageKind.openWebUi &&
      !isHermesSessionConversation(conversation);

  bool contains(String chatId) => _transcripts.containsKey(chatId);

  /// The temporary chats kept now.
  List<String> get ids => List<String>.of(_transcripts.keys);

  /// The conversation so far, oldest first. Empty for an unknown id.
  List<ChatMessage> transcript(String chatId) =>
      List<ChatMessage>.unmodifiable(_transcripts[chatId] ?? const []);

  /// The chat [chatId] as its scope last held it, with what was said in it;
  /// null for one no scope has held.
  Conversation? conversation(String chatId) =>
      _chats[chatId]?.copyWith(messages: transcript(chatId));

  /// Whose [chatId] is, with [messages] in it now ([ownerOfChat]).
  ChatOwner ownerOf(String chatId, Iterable<ChatMessage> messages) =>
      ownerOfChat(_held(chatId).copyWith(messages: List.of(messages)));

  /// Whose [chat] is, with what is in it now if it is a [temporary] one.
  ChatOwner ownerNow(Conversation chat, {required bool temporary}) => temporary
      ? ownerOfChat(conversation(chat.id) ?? chat)
      : chatOwnerOf(chat);

  /// Whose the temporary [chat] is. One in which only this device's models
  /// answered is the device's, however it is kept; any other is decided as the
  /// open chat is ([chatOwnerOf]).
  static ChatOwner ownerOfChat(Conversation chat) =>
      temporaryChatIsTheDevices(chat.messages) && !accountAnsweredIn(chat)
      ? ChatOwner.device
      : chatOwnerOf(chat);

  /// [chatId] as it is kept, whether a scope has held it or not.
  Conversation _held(String chatId) {
    final now = DateTime.now();
    return (_chats[chatId] ??
            Conversation(id: chatId, title: '', createdAt: now, updatedAt: now))
        .copyWith(messages: transcript(chatId));
  }

  /// Whether [chatId] was deleted: it is not written or answered again.
  bool isDeleted(String chatId) => _deleted.contains(chatId);

  /// The folder [chatId] is in while the account in charge has it
  /// ([folderOfAccount]). Kept while nobody can say: what uses it asks again.
  Future<String?> folderOf(ProviderContainer container, String chatId) async {
    final kept = _chats[chatId]?.folderId;
    final folder = await folderOfAccount(container, kept);
    return folder.known ? folder.id : kept;
  }

  void start(String chatId) {
    if (isDeleted(chatId)) return;
    _transcripts.putIfAbsent(chatId, () => []);
  }

  void append(String chatId, ChatMessage message) {
    if (isDeleted(chatId)) return;
    _transcripts.putIfAbsent(chatId, () => []).add(message);
  }

  /// Replaces the transcript with [messages], and what is kept of the chat
  /// with [chat]: the chat's scope held the conversation while it answered, and
  /// this is what remains of it after, with the folder it is in now: none once
  /// that folder was deleted.
  void replace(
    String chatId,
    List<ChatMessage> messages, {
    required Conversation? chat,
  }) {
    if (isDeleted(chatId)) return;
    // What takes the chat's place inherits that an account answered in it.
    final before = _held(chatId);
    final next = (chat ?? before).copyWith(id: chatId, messages: messages);
    _chats[chatId] = keepAccountAnswered(
      keepAccountAnswered(before, next),
      next,
    ).copyWith(messages: const []);
    _transcripts[chatId] = <ChatMessage>[
      for (final message in messages) message.copyWith(isStreaming: false),
    ];
  }

  /// Told of each chat that is kept here no more.
  void Function(String chatId)? onForgotten;

  void forget(String chatId) {
    onForgotten?.call(chatId);
    _transcripts.remove(chatId);
    _chats.remove(chatId);
    _ended.add(chatId);
  }

  /// The app left [chatId], which nothing keeps unless it is kept here.
  void left(String chatId) {
    if (!contains(chatId)) _ended.add(chatId);
  }

  /// Forgets [chatId] for good: the user deleted it.
  void delete(String chatId) {
    forget(chatId);
    _deleted.add(chatId);
  }

  /// [next] takes the place of [chatId], which is written no more.
  void goesOnAs(String chatId, String next) {
    final older = [
      chatId,
      for (final MapEntry(:key, :value) in _successors.entries)
        if (value == chatId) key,
    ];
    delete(chatId);
    for (final id in older) {
      _successors[id] = next;
    }
  }

  /// Which chat [id] names now, and where it is: the one answer for a request
  /// that names a chat by an id it may no longer have. [isOpen] says whether the
  /// app has a chat open.
  TemporaryChatNow now(String id, {required bool Function(String id) isOpen}) {
    final chatId = _successors[id] ?? id;
    if (contains(chatId)) return TemporaryChatKept(chatId);
    if (!isTemporaryChat(chatId) || isOpen(chatId)) {
      return NoTemporaryChat(chatId);
    }
    return _ended.contains(chatId) || _successors.containsKey(id)
        ? TemporaryChatEnded(chatId)
        : NoTemporaryChat(chatId);
  }

  /// The account in charge changed: a chat saved under the last one is not the
  /// next one's to name.
  void leaveAccount() =>
      _successors.removeWhere((_, next) => !isTemporaryChat(next));

  /// Forgets them all: the account they were had under is no longer the
  /// one in use, and the next must not read or continue them.
  void clear() {
    ids.forEach(forget);
    leaveAccount();
  }
}

/// What an id names now ([TemporaryChats.now]).
sealed class TemporaryChatNow {
  const TemporaryChatNow(this.chatId);

  /// The id the chat goes by now.
  final String chatId;
}

/// A temporary chat kept here.
final class TemporaryChatKept extends TemporaryChatNow {
  const TemporaryChatKept(super.chatId);
}

/// One that was, and is nowhere any more: no server ever had it.
final class TemporaryChatEnded extends TemporaryChatNow {
  const TemporaryChatEnded(super.chatId);
}

/// None kept here: a stored chat, or one the app has open.
final class NoTemporaryChat extends TemporaryChatNow {
  const NoTemporaryChat(super.chatId);
}
