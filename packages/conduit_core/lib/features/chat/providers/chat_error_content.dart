part of 'chat_providers.dart';

/// The error an answer of [source] that failed with [e] keeps: why
/// ([AnswerFailure]) and the same in English, or the failed relay to one of
/// the user's devices the refusal reported. Without a source, as for Hermes,
/// it keeps its words alone.
ChatMessageError chatMessageErrorFor(Object e, [AnswerSource? source]) {
  if (_ownErrorText(e) case final text?) return ChatMessageError(content: text);
  if (e is DirectProviderException) {
    return source == null
        ? ChatMessageError(content: e.message)
        : _directAnswerErrorOf(e.message, e.failure, source);
  }
  if (e is LibreChatApiException && source != null) {
    return libreChatAnswerError(e, source);
  }
  if (e is ChatCompletionHttpException) {
    if (e.relay case final relay?) {
      return ChatMessageError(
        content: e.words ?? answerServerWords(e.detail) ?? '',
        relay: relay,
      );
    }
    // Read where the refusal arrived: the server in use may be another now.
    final failure =
        e.failure ??
        openWebUiAnswerError(
          e.detail,
          status: e.statusCode,
          viaTether: false,
          serverName: source?.name,
        ).failure!;
    return ChatMessageError(
      content: answerErrorEnglish(
        failure.known!,
        kind: 'Open WebUI',
        words: failure.words,
      ),
      failure: failure,
    );
  }
  return source == null
      ? ChatMessageError(content: _errorTextWithoutReason(e))
      : answerErrorFor(answerErrorCodeOfException(e), source);
}

/// A send refused while it was prepared, before anything went to a server:
/// the chat, account or connection it was asked for changed meanwhile, or
/// its model is not one its chat sends with. Its placeholder ends with
/// [kMessageNotSentMessage].
final class ChatSendNotSent extends StateError {
  ChatSendNotSent(super.message);
}

/// A turn refused because the account's settings, which hold a tool server or
/// terminal picked for it, could not be read: no answer was asked for. The
/// outbox keeps a failure as its [toString].
final class ChatSettingsUnread implements Exception {
  const ChatSettingsUnread();

  @override
  String toString() => kSettingsUnreadMessage;
}

/// What a failure says as text alone, in English ([chatMessageErrorFor]).
String chatErrorContentForException(Object e) =>
    chatMessageErrorFor(e).content ?? '';

/// The failures that keep a sentence of their own.
String? _ownErrorText(Object e) {
  if (e is ChatSendNotSent) return kMessageNotSentMessage;
  if (e is ChatSettingsUnread) return kSettingsUnreadMessage;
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
  // Only a regeneration whose question has an answer gets here: anything
  // else the server holds waits for its answer.
  if (e is ChatCompletionHeld) return kReplyStillRunningMessage;
  if (fileRefusalOf(e) case final refusal?) return fileRefusalStoredText(refusal);
  if (e is HermesDesktopGatewayStartingException) return e.message;
  if (e is HermesGatewaySignInRequired) return e.message;
  if (e is DirectChatInputException) return e.message;
  if (e is ChatContextNotTakenException) return e.message;
  if (e is CodeInterpreterUnavailableException) {
    return '${e.message} Send the message again without it.';
  }
  return null;
}

/// What a failure says that no [AnswerFailure] is made of yet.
String _errorTextWithoutReason(Object e) {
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

/// The error a Direct answer that ended with [event] keeps.
ChatMessageError _directAnswerError(
  DirectStreamError event,
  DirectConnectionProfile profile,
) => _directAnswerErrorOf(
  event.message,
  event.failure,
  AnswerSource.direct(profile),
);

ChatMessageError _directAnswerErrorOf(
  String message,
  DirectFailure? failure,
  AnswerSource source,
) {
  // A sentence the app knows by its text, and what Apple's models say of
  // themselves (Apple Intelligence is off, say), stay as they are.
  if (isDirectToolLoopNoAnswerError(message) ||
      (failure == null && source.kind.startsWith('Apple '))) {
    return ChatMessageError(content: message);
  }
  final toolServer = failure?.toolServer;
  return answerErrorFor(
    failure?.code ?? AnswerErrorCode.unknown,
    toolServer == null ? source : AnswerSource('MCP', name: toolServer),
    words: failure?.words,
  );
}

/// [messages] as they are shown: a reason that was read from a server's copy
/// without its account ([savedAnswerFailure]) gets the server's name and its
/// words now.
List<ChatMessage> _withOwnReasons(dynamic ref, List<ChatMessage> messages) {
  bool unnamed(ChatMessageError? error) =>
      error?.failure != null && error!.failure!.name == null;
  bool any(ChatMessage message) =>
      unnamed(message.error) ||
      message.versions.any((version) => unnamed(version.error));
  if (!messages.any(any)) return messages;
  final api = _readApiServiceOrNull(ref);
  if (api is! ApiService) return messages;
  ChatMessageError? own(ChatMessageError? error) => !unnamed(error)
      ? error
      : error!.copyWith(
          failure: ownAnswerFailure(
            error.failure!,
            content: error.content,
            serverName: api.serverConfig.name,
            sensitiveValues: api.sentSecrets,
          ),
        );
  return [
    for (final message in messages)
      any(message)
          ? message.copyWith(
              error: own(message.error),
              versions: [
                for (final version in message.versions)
                  version.copyWith(error: own(version.error)),
              ],
            )
          : message,
  ];
}

/// The Open WebUI server in use, as an answer's error names it.
AnswerSource _openWebUiSource(dynamic ref) {
  String? name;
  try {
    name = (ref.read(activeServerProvider) as AsyncValue<ServerConfig?>)
        .value
        ?.name;
  } catch (_) {
    // No server to name: its kind does.
  }
  return AnswerSource('Open WebUI', name: name);
}

/// The LibreChat server in use, as an answer's error names it.
AnswerSource _libreChatSource(dynamic ref) {
  final account =
      ref.read(activeLibreChatAccountProvider) as LibreChatAccount?;
  return libreChatSource(account?.server, name: account?.serverTitle);
}

/// What a LibreChat reply that ended with [frame] failed with: a provider's
/// refusal comes in an ordinary final frame, as the reply's one part.
ChatMessageError? _libreChatFrameError(
  LibreChatStreamFinal? frame,
  AnswerSource source,
) {
  final reply = LibreChatMessage.fromJson(frame?.responseMessage);
  return reply == null ? null : LibreChatMessageMapper.errorOf(reply, source);
}
