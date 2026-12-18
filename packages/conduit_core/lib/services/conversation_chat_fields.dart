part of 'conversation_parsing.dart';

// The chat-level fields of an Open WebUI chat payload, as a full parse and a
// list summary read them.

/// The chat's own `chat.params`. Only a nested `chat` object carries it; list
/// summaries without one read as no overrides.
Map<String, dynamic> _chatParams(Object? chatObject) =>
    openWebUiChatParamsFrom(chatObject is Map ? chatObject['params'] : null);

/// The chat's checklist: `todos` from Open WebUI 0.14.0, `tasks` before.
List<dynamic>? _chatChecklist(Map<String, dynamic> chatData) {
  final list = chatData['todos'] ?? chatData['tasks'];
  return list is List ? list : null;
}

/// [kUnlistedChatMetadataKey] and the chat it was started from, for a chat
/// its server keeps for itself ([isUnlistedChatResponse]).
Map<String, dynamic> _unlistedChatMetadata(Map<String, dynamic> chatData) {
  if (!isUnlistedChatResponse(chatData)) return const {};
  final parent = _coerceJsonMap(chatData['meta'])['parent_chat_id'];
  return {
    kUnlistedChatMetadataKey: true,
    if (parent is String && parent.isNotEmpty)
      kUnlistedChatParentMetadataKey: parent,
  };
}

/// A chat's tag ids, wherever this payload keeps them.
///
/// Open WebUI's authoritative copy is `meta.tags` on the chat row; a
/// top-level `tags` (older payloads, the list envelope) and the blob's own
/// `tags` are fallbacks, in that order.
List<String> _chatTags(Map<String, dynamic> chatData) {
  final meta = _coerceJsonMap(chatData['meta']);
  for (final candidate in <Object?>[
    meta['tags'],
    chatData['tags'],
    _coerceJsonMap(chatData['chat'])['tags'],
  ]) {
    final tags = _coerceStringList(candidate);
    if (tags.isNotEmpty) return tags;
  }
  return const <String>[];
}
