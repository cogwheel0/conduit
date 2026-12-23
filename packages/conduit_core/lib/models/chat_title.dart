/// The title a chat carries until it has a name: Open WebUI and LibreChat
/// both store this English text, and so does the app.
const String kNewChatTitle = 'New Chat';

/// Whether [title] only says that the chat has no name yet. Each UI then
/// shows its own language's "New Chat"; what is stored stays as it is.
bool isPlaceholderChatTitle(String title) {
  final trimmed = title.trim();
  return trimmed.isEmpty ||
      trimmed.toLowerCase() == kNewChatTitle.toLowerCase();
}

/// The name in [title], as it is; empty while the chat has none
/// ([isPlaceholderChatTitle]).
String chatNameOf(String title) => isPlaceholderChatTitle(title) ? '' : title;
