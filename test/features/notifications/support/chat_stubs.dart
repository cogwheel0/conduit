import 'package:conduit_core/database/mappers/chat_blob_mapper.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/providers/app_providers.dart';

/// The open chat, an unstored one, or none; a test can leave it.
final class OpenChatStub extends ActiveConversationNotifier {
  OpenChatStub(this.chatId);

  final String? chatId;

  @override
  Conversation? build() => chatId == null
      ? null
      : Conversation(
          id: chatId!,
          title: 'New Chat',
          createdAt: DateTime.utc(2026),
          updatedAt: DateTime.utc(2026),
        );

  void leave() => state = null;
}

/// A stored chat [id] without messages.
ChatRows storedChatRows(String id) => ChatRows(
  chat: ChatRowData(
    id: id,
    title: 'Kiln log',
    currentMessageId: null,
    createdAt: 1,
    updatedAt: 1,
  ),
  messages: const [],
  blobHadTitle: true,
  blobTitleValue: 'Kiln log',
  blobHadHistory: true,
  historyHadMessages: true,
  historyHadCurrentId: true,
);
