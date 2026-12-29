/// Another person's chat this account may write in: Open WebUI shares a chat,
/// or a folder, with Allow replies since 0.12.0, and says so to the one who reads
/// the chat since 0.13.4.
library;

import 'conversation.dart';

/// Conversation metadata: the server lets the account that read the chat write
/// in it. Says something only of another person's chat, which is never stored
/// here.
const String kChatWriteAccessMetadataKey = 'openwebui_write_access';

/// [kChatWriteAccessMetadataKey] of a chat as Open WebUI sends it.
Map<String, dynamic> chatWriteAccessMetadata(Map<String, dynamic> response) => {
  if (response['write_access'] == true) kChatWriteAccessMetadataKey: true,
};

/// [conversation] with [mayWrite] as its right.
Conversation withChatWriteAccess(Conversation conversation, bool mayWrite) =>
    conversation.copyWith(
      metadata: {
        for (final MapEntry(:key, :value) in conversation.metadata.entries)
          if (key != kChatWriteAccessMetadataKey) key: value,
        if (mayWrite) kChatWriteAccessMetadataKey: true,
      },
    );
