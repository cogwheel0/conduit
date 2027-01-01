import '../../../models/chat_message.dart';
import 'hermes_message_mapper.dart';

/// Where a message stands in a Hermes session, in any read of it: so many messages
/// [after] the one of a [row]. Its id doesn't say it, as each read names its messages
/// anew.
typedef HermesMessagePlace = ({int row, int after});

/// The place of [messages]' message [at], null outside of a Hermes session. An answer
/// written here knows no row of its own until the chat is read again, its question does.
HermesMessagePlace? hermesMessagePlace(List<ChatMessage> messages, int at) {
  for (var i = at; i >= 0; i--) {
    if (hermesChatMessageRowId(messages[i]) case final row?) {
      return (row: row, after: at - i);
    }
    if (messages[i].role == 'user') break;
  }
  return null;
}

/// The message of [messages] at [place], none where they have it no more, or not yet. An
/// answer written here is one message, and can be read as several: then all of them.
List<ChatMessage> hermesMessagesAt(
  List<ChatMessage> messages,
  HermesMessagePlace place,
) {
  final from = messages.indexWhere(
    (message) => hermesChatMessageRowId(message) == place.row,
  );
  if (from < 0) return const [];
  return place.after == 0
      ? [messages[from]]
      : messages
            .skip(from + 1)
            .takeWhile((message) => message.role != 'user')
            .skip(place.after - 1)
            .toList();
}
