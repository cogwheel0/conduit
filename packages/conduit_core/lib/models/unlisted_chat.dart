/// A chat Open WebUI's server keeps for itself (`meta.internal`), such as a
/// sub-agent's own chat. Its lists never hold it; Conduit opens it from the
/// delegating chat's report, read-only, and never stores it.
library;

import 'conversation.dart';

/// Conversation metadata: set on a chat its server keeps for itself.
const String kUnlistedChatMetadataKey = 'openwebui_unlisted';

/// Conversation metadata: the chat such a chat was started from
/// (`meta.parent_chat_id`), where its page goes back to.
const String kUnlistedChatParentMetadataKey = 'openwebui_parent_chat_id';

/// Whether a chat as Open WebUI sends it is one its server keeps for
/// itself: never stored here, whoever asks for it.
bool isUnlistedChatResponse(Map<String, dynamic> response) {
  final meta = response['meta'];
  return meta is Map && meta['internal'] == true;
}

/// Whether [conversation] is a chat its server keeps for itself.
bool isUnlistedChat(Conversation? conversation) =>
    conversation?.metadata[kUnlistedChatMetadataKey] == true;

/// The chat [conversation] was started from, when it is an unlisted chat
/// that names one.
String? unlistedChatParentId(Conversation? conversation) {
  if (!isUnlistedChat(conversation)) return null;
  final parent = conversation!.metadata[kUnlistedChatParentMetadataKey];
  return parent is String && parent.isNotEmpty ? parent : null;
}
