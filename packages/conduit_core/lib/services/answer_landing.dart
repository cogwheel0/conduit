/// What makes an answer of a message, wherever that is asked.
library;

import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/services/conversation_parsing.dart';

/// Whether [message] holds an answer, or the reason it has none. An answer
/// still being written does too.
bool answerLanded(ChatMessage message) {
  if (message.content.trim().isNotEmpty) return true;
  if (message.output?.isNotEmpty == true) return true;
  if (message.files?.isNotEmpty == true) return true;
  if (message.embeds?.isNotEmpty == true) return true;
  if (message.sources.isNotEmpty) return true;
  if (message.codeExecutions.isNotEmpty) return true;
  if (message.followUps.isNotEmpty) return true;
  if (message.error != null) return true;

  return false;
}

/// Whether [message], an answer as the server gave it, has ended or holds what
/// makes an answer ([answerLanded]).
bool savedAnswerLanded(Map message) {
  if (message['done'] == true) return true;
  final id = '${message['id']}';
  final alone = <String, dynamic>{...message, 'id': id, 'parentId': null};
  final read = parseFullConversationModel({
    'chat': <String, dynamic>{
      'history': <String, dynamic>{
        'currentId': id,
        'messages': <String, dynamic>{id: alone},
      },
    },
  });
  return read.messages.any(answerLanded);
}

/// Whether the server says of [message], an answer as it gave it, that it has
/// ended. Words without that mark, from a server before 0.9, may still be
/// growing: only its tasks tell. Not one this device refused to send, which
/// only looks ended.
bool savedAnswerFinished(Map message) {
  if (message['metadata'] case {'completionRefused': true}) return false;
  return message['done'] == true;
}
