import 'package:conduit_core/features/chat/server_speech/own_speech.dart';
import 'package:conduit_core/features/chat/server_speech/server_speech.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:riverpod/riverpod.dart';

import 'hermes_service.dart' show hermesSessionOf;
import 'stored_chat.dart';

/// The speech of the backend stored chat [chatId] was saved with.
Future<ServerSpeechProvider?> speechOfStoredChat(
  ProviderContainer container,
  String chatId,
) async {
  if (hermesSessionOf(chatId) != null) {
    return AnswerOwner(
      chatId: chatId,
      chat: null,
      model: null,
      accounts: speechAccounts(container.read),
    ).speech(container);
  }
  final Conversation chat;
  try {
    chat = await readStoredChat(container, chatId);
  } on Object {
    return null;
  }
  return speechOfSavedModel(container, chat.model, chat);
}
