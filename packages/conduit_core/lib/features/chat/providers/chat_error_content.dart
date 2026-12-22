part of 'chat_providers.dart';

/// The error an answer that failed with [e] keeps: its words, and the failed
/// relay to one of the user's devices the refusal reported.
ChatMessageError chatMessageErrorFor(Object e) => ChatMessageError(
  content: chatErrorContentForException(e),
  relay: e is ChatCompletionHttpException ? e.relay : null,
);

/// A send refused while it was prepared, before anything went to a server:
/// the chat, account or connection it was asked for changed meanwhile, or
/// its model is not one its chat sends with. Its placeholder ends with
/// [kMessageNotSentMessage].
final class ChatSendNotSent extends StateError {
  ChatSendNotSent(super.message);
}

/// Returns a user-friendly error description based on the exception.
String chatErrorContentForException(Object e) {
  if (e is ChatSendNotSent) return kMessageNotSentMessage;
  if (tailscaleAlwaysRefusalMessage(e) case final refused?) return refused;
  if (e is _DirectConversationOwnerUnavailable) {
    return 'This conversation is no longer available.';
  }
  if (e is TemporaryChatNeedsConnectionException) {
    return 'Temporary chats need a live connection to the server. Check '
        'your connection and try again.';
  }
  // Open WebUI 0.13's answer to a temporary chat it no longer holds: one it
  // forgot after a day or a restart, or one first sent from another session.
  if (e is ChatCompletionHttpException &&
      e.statusCode == 404 &&
      e.detail.trim() == TemporaryChatUnavailable.serverDetail) {
    return TemporaryChatUnavailable.userMessage;
  }
  // Any other refusal in the server's own words ("Model not found", a
  // provider's "Incorrect API key provided"), as Open WebUI's client shows
  // it: only the server knows why it said no.
  if (e is ChatCompletionHttpException) {
    final words = _serverRefusalWords(e.detail);
    if (words != null) return words;
  }
  // Only a regeneration whose question has an answer gets here: anything
  // else the server holds waits for its answer.
  if (e is ChatCompletionHeld) return kReplyStillRunningMessage;
  if (e is HermesAttachmentsUnsupportedException) return e.message;
  if (e is HermesDesktopGatewayStartingException) return e.message;
  if (e is HermesGatewaySignInRequired) return e.message;
  if (e is HermesChatInputException) return e.message;
  if (e is HermesLocalDocumentException) return e.message;
  if (e is DirectChatInputException) return e.message;
  if (e is ChatContextNotTakenException) return e.message;
  if (e is DirectProviderException) return e.message;
  if (e is CodeInterpreterUnavailableException) {
    return '${e.message} Send the message again without it.';
  }

  final msg = e.toString();
  if (msg.contains('400')) {
    return 'There was an issue with the message format. This might be '
        'because the image attachment couldn\'t be processed, the request '
        'format is incompatible with the selected model, or the message '
        'contains unsupported content. Please try sending the message '
        'again, or try without attachments.';
  } else if (msg.contains('500')) {
    return 'Unable to connect to the AI model. The server returned an '
        'error (500). This is typically a server-side issue. Please try '
        'again or contact your administrator.';
  } else if (msg.contains('404')) {
    DebugLogger.log(
      'Model or endpoint not found (404)',
      scope: 'chat/providers',
    );
    return 'The selected AI model doesn\'t seem to be available. '
        'Please try selecting a different model or check with your '
        'administrator.';
  } else {
    return 'An unexpected error occurred while processing your request. '
        'Please try again or check your connection.';
  }
}

/// Why a send that never reached the chat was refused for its files, in words
/// written for the user; null for any other failure. None carries a server's
/// text or a path: at most the file's own name.
String? sendFileRefusal(Object e) => switch (e) {
  HermesAttachmentsUnsupportedException(:final message) ||
  HermesChatInputException(:final message) ||
  HermesLocalDocumentException(:final message) => message,
  _ => null,
};

/// The text of a refused completion request when it reads as words to a
/// person: not empty, not a page of HTML from a proxy, not a JSON body (a
/// validation error's field list) and not a wall of text.
String? _serverRefusalWords(String detail) {
  final words = detail.trim();
  if (words.isEmpty || words.length > 600) return null;
  if (words.startsWith('<') || words.startsWith('{') || words.startsWith('[')) {
    return null;
  }
  return words;
}

/// What a LibreChat turn that failed with [error] says.
String _libreChatTurnError(Object error) =>
    tailscaleAlwaysRefusalMessage(error) ??
    (error is LibreChatApiException
        ? error.message
        : 'The LibreChat server could not answer.');
