import 'package:conduit_core/database/models/chat_transcript_window.dart'
    show ChatScrollAnchor;
import 'package:conduit_core/features/hermes/services/hermes_message_place.dart';
import 'package:conduit_core/features/hermes/services/hermes_local_document_trust_store.dart'
    show kHermesConnectionIdentityMetadataKey;
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';

import '../widgets/held_line.dart' show WordsAtTop;

/// Where the chats were left that were shown last, by their ids.
class KeptPlaces {
  static const _most = 20;

  final _places =
      <
        String,
        (ChatScrollAnchor, HermesMessagePlace?, Object? gateway, WordsAtTop?)
      >{};

  /// The chat on screen as it is now, until after it is left: its Hermes connection can
  /// come after its messages, also while another page covers it.
  Conversation? shown;

  /// The words that were at the top of the place that is opened, where they are in
  /// another message by now.
  WordsAtTop? words;

  /// [chat] was left at [place], where [atTop] was read, [among] its messages, which the page knows by what
  /// [shownAs] makes of their ids. Without them a Hermes chat, whose messages have other
  /// ids with each read, opens at its end.
  void keep(
    String chat,
    ChatScrollAnchor place, {
    WordsAtTop? atTop,
    List<ChatMessage>? among,
    String Function(String id)? shownAs,
  }) {
    words = null;
    final messages = among ?? const <ChatMessage>[];
    final at = messages.indexWhere(
      (message) => (shownAs?.call(message.id) ?? message.id) == place.messageId,
    );
    _places.remove(chat);
    _places[chat] = (
      place,
      hermesMessagePlace(messages, at),
      _gatewayOf(shown),
      atTop,
    );
    if (_places.length > _most) _places.remove(_places.keys.first);
  }

  /// [chat] is shown, as [opened] has it: where it was left.
  ChatScrollAnchor? opens(String? chat, Conversation? opened) {
    words = null;
    final (place, inHermes, gateway, atTop) =
        _places[chat] ?? (null, null, null, null);
    final messages = opened?.messages ?? const <ChatMessage>[];
    // Two connections can number theirs alike.
    if (gateway != _gatewayOf(opened)) return null;
    if (place == null ||
        inHermes == null ||
        messages.any((message) => message.id == place.messageId)) {
      return place;
    }
    final found = hermesMessagesAt(messages, inHermes);
    if (found.isEmpty) return place;
    if (found.length > 1) words = atTop;
    // Read whole: no older copy that the last message would tell.
    return ChatScrollAnchor(
      messageId: found.first.id,
      continuesIn: [for (final message in found.skip(1)) message.id],
      offsetWithinMessage: place.offsetWithinMessage,
      fractionWithinMessage: place.fractionWithinMessage,
    );
  }

  static Object? _gatewayOf(Conversation? chat) =>
      chat?.metadata[kHermesConnectionIdentityMetadataKey];

  void renamed(String from, String to) {
    if (_places.remove(from) case final place?) _places[to] = place;
  }

  void forget(String chat) => _places.remove(chat);

  void clear() => _places.clear();
}
