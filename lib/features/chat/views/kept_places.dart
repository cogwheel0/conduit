import 'package:conduit_core/database/models/chat_transcript_window.dart'
    show ChatScrollAnchor;
import 'package:conduit_core/features/hermes/services/hermes_message_place.dart';
import 'package:conduit_core/features/hermes/services/hermes_local_document_trust_store.dart'
    show kHermesConnectionIdentityMetadataKey;
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';

/// Where the chats were left that were shown last, by their ids.
class KeptPlaces {
  static const _most = 20;

  final _places =
      <String, (ChatScrollAnchor, HermesMessagePlace?, Object? gateway)>{};

  /// The Hermes connection of the chat on screen: two can number theirs alike.
  Object? _gateway;

  /// [chat] was left at [place], [among] its messages, which the page knows by what
  /// [shownAs] makes of their ids. Without them a Hermes chat, whose messages have other
  /// ids with each read, opens at its end.
  void keep(
    String chat,
    ChatScrollAnchor place, {
    List<ChatMessage>? among,
    String Function(String id)? shownAs,
  }) {
    final messages = among ?? const <ChatMessage>[];
    final at = messages.indexWhere(
      (message) => (shownAs?.call(message.id) ?? message.id) == place.messageId,
    );
    _places.remove(chat);
    _places[chat] = (place, hermesMessagePlace(messages, at), _gateway);
    if (_places.length > _most) _places.remove(_places.keys.first);
  }

  /// [chat] is shown, as [opened] has it: where it was left.
  ChatScrollAnchor? opens(String? chat, Conversation? opened) {
    _gateway = opened?.metadata[kHermesConnectionIdentityMetadataKey];
    final (place, inHermes, gateway) = _places[chat] ?? (null, null, null);
    final messages = opened?.messages ?? const <ChatMessage>[];
    if (place == null ||
        inHermes == null ||
        gateway != _gateway ||
        messages.any((message) => message.id == place.messageId)) {
      return place;
    }
    final message = hermesMessageAt(messages, inHermes);
    if (message == null) return place;
    // Read whole: no older copy that the last message would tell.
    return ChatScrollAnchor(
      messageId: message.id,
      offsetWithinMessage: place.offsetWithinMessage,
      fractionWithinMessage: place.fractionWithinMessage,
    );
  }

  void renamed(String from, String to) {
    if (_places.remove(from) case final place?) _places[to] = place;
  }

  void forget(String chat) => _places.remove(chat);

  void clear() => _places.clear();
}
