import 'package:clock/clock.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/shared_chat.dart'
    show kChatWriteAccessMetadataKey;
import 'package:conduit_core/providers/app_providers.dart'
    show openWebUiAuthSessionEpochProvider;
import 'package:riverpod/riverpod.dart';

/// How long Open WebUI may still be at a request whose connection broke, before
/// it stores the question: it asks its providers for their models first, for up
/// to 10 seconds.
const requestMayBeUnderWay = Duration(seconds: 15);

/// The sign-in's own [UndecidedReplies].
final undecidedRepliesProvider = Provider<UndecidedReplies>((ref) {
  ref.watch(openWebUiAuthSessionEpochProvider);
  return UndecidedReplies();
});

/// Replies in other people's shared chats that may have arrived. Nothing of such
/// a chat is stored, so they are kept here while the app runs.
///
/// Only a copy of the chat, read from the server once the request can't be under
/// way any more, says what became of one: in it, the reply arrived; not in it, its
/// words go back to the chat's message box. What becomes of another reply says
/// nothing of it.
class UndecidedReplies {
  /// By the chat's id, each its question and the answer that says so.
  final _waiting = <String, List<List<ChatMessage>>>{};
  final _since = Expando<DateTime>();
  final _returned = <String, List<String>>{};
  final _listeners = <void Function()>{};

  /// Those of chat [chatId] that a copy asked for now misses only if they did not
  /// arrive, for [settle].
  List<List<ChatMessage>> of(String chatId) => [
    for (final reply in _waiting[chatId] ?? const <List<ChatMessage>>[])
      if (clock.now().difference(_since[reply]!) >= requestMayBeUnderWay) reply,
  ];

  bool hasAny(String chatId) => _waiting.containsKey(chatId);

  void add(String chatId, List<ChatMessage> reply) {
    _since[reply] = clock.now();
    (_waiting[chatId] ??= []).add(reply);
  }

  /// [copy], read as [response], with those behind it that it doesn't settle.
  /// [asked] are the ones it can tell of ([of], as it was asked for). Without the
  /// [response] it is one branch of the chat, and a reply can be on another. Where
  /// the account may no longer write there is no box for the words.
  Conversation settle(
    Conversation copy,
    Map<String, dynamic>? response,
    List<List<ChatMessage>> asked,
  ) {
    final waiting = _waiting[copy.id];
    if (waiting == null) return copy;
    final stored = switch (response) {
      {'chat': {'history': {'messages': final Map messages}}} => messages,
      _ => null,
    };
    final mayWrite = copy.metadata[kChatWriteAccessMetadataKey] == true;
    waiting.removeWhere((reply) {
      final id = reply.first.id;
      if ((stored?.containsKey(id) ?? false) ||
          copy.messages.any((message) => message.id == id)) {
        return true;
      }
      if (stored == null || !mayWrite || !asked.contains(reply)) return false;
      (_returned[copy.id] ??= []).add(reply.first.content);
      return true;
    });
    if (waiting.isEmpty) _waiting.remove(copy.id);
    return copy.copyWith(
      messages: [...copy.messages, for (final reply in waiting) ...reply],
    );
  }

  /// The user puts the reply [questionId] away, and its words with it.
  void drop(String chatId, String questionId) {
    final waiting = _waiting[chatId]
      ?..removeWhere((reply) => reply.first.id == questionId);
    if (waiting?.isEmpty ?? false) _waiting.remove(chatId);
  }

  /// The words that go back to chat [chatId]'s message box, for who shows it.
  List<String> takeReturned(String chatId) =>
      _returned.remove(chatId) ?? const [];

  /// Runs [take] whenever words may be there ([takeReturned]); the answer ends
  /// that.
  void Function() whenReturned(void Function() take) {
    _listeners.add(take);
    return () => _listeners.remove(take);
  }

  /// Words that [settle] gave back can go into a box now.
  void tellReturned() {
    if (_returned.isEmpty) return;
    for (final take in [..._listeners]) {
      take();
    }
  }
}
