import 'package:conduit_core/database/mappers/chat_blob_mapper.dart';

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

  /// These rows with each answer the app refused to ask for as it was while it
  /// waited: that it ended, and why, are this device's own, and the server was
  /// asked nothing.
  ChatRows withRefusedAnswersWaiting() => withMessages([
    for (final message in messages)
      switch (message.payload['metadata']) {
        {'completionRefused': true} && final Map metadata
            when metadata['completionSubmitted'] != true &&
                metadata['responseDone'] != true =>
          _waiting(message, metadata),
        _ => message,
      },
  ]);

  static MessageRowData _waiting(
    MessageRowData message,
    Map<dynamic, dynamic> metadata,
  ) {
    final rest = {
      for (final MapEntry(:key, :value) in metadata.entries)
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
