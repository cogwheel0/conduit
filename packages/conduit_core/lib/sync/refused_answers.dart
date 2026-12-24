import 'package:conduit_core/database/mappers/chat_blob_mapper.dart';

/// Whether [answer] is one the app refused to ask for: that it ended, and why,
/// are this device's own.
bool isRefusedHere(MessageRowData answer) =>
    switch (answer.payload['metadata']) {
      {'completionRefused': true} && final Map metadata =>
        metadata['completionSubmitted'] != true &&
            metadata['responseDone'] != true,
      _ => false,
    };

extension ChatRowsForServer on ChatRows {
  /// These rows with [messages] in place of their own.
  ChatRows withMessages(List<MessageRowData> messages) => ChatRows(
    chat: chat,
    messages: messages,
    unmappableMessages: unmappableMessages,
    unmappableMessageOrder: unmappableMessageOrder,
    blobHadTitle: blobHadTitle,
    blobTitleValue: blobTitleValue,
    blobHadHistory: blobHadHistory,
    historyHadMessages: historyHadMessages,
    historyHadCurrentId: historyHadCurrentId,
    historyExtra: historyExtra,
  );

  /// These rows with each answer the app refused to ask for ([isRefusedHere])
  /// as it was while it waited: the server was asked nothing.
  ChatRows withRefusedAnswersWaiting() => withMessages([
    for (final message in messages)
      isRefusedHere(message) ? _waiting(message) : message,
  ]);

  static MessageRowData _waiting(MessageRowData message) {
    final rest = {
      for (final MapEntry(:key, :value)
          in (message.payload['metadata'] as Map).entries)
        if (key != 'completionRefused') '$key': value,
    };
    return MessageRowData(
      id: message.id,
      chatId: message.chatId,
      parentId: message.parentId,
      role: message.role,
      content: message.content,
      model: message.model,
      createdAt: message.createdAt,
      orderIndex: message.orderIndex,
      payload: {...message.payload}
        ..remove('done')
        ..remove('error')
        ..remove('isStreaming')
        ..remove('metadata')
        ..addAll({if (rest.isNotEmpty) 'metadata': rest}),
    );
  }
}
