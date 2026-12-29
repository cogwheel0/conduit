import '../../direct_connections/services/direct_model_registry.dart'
    show DirectModelSource;

/// How a new message goes out: through Open WebUI's [outbox], or at once for
/// the reason each other value names.
enum ChatSendRoute {
  /// A temporary chat, never stored.
  temporaryChat,

  /// Another person's chat, which takes replies or refuses them: never stored.
  sharedChat,

  /// A Hermes agent, which runs its turns itself.
  hermes,

  /// A LibreChat model or chat, whose server keeps its turns across a
  /// dropped connection.
  libreChat,

  /// A Direct connection's model, from the device or through Open WebUI.
  direct,

  /// Nothing durable to write to: no local store, the App Review demo, no
  /// model, or the temporary-chat switch on.
  notDurable,

  /// Open WebUI: the message and its request are written in one step, so
  /// the send survives a quit and goes out once online.
  outbox,
}

/// What decides a send's route.
///
/// [temporaryChat]: the open chat is a temporary one. [othersChat]: it is
/// another person's.
/// [temporaryChatEnabled]: the temporary-chat switch is on for a new chat.
/// [hasDatabase]: the app has its local store. [reviewerMode]: the App
/// Review demo. [modelSelected]: a model is chosen. [hermesModel]: it is a
/// Hermes agent. [libreChatModel], [libreChatChat]: a LibreChat model, or a
/// LibreChat chat. [directBinding]: the model is a trusted Direct
/// connection's, reached from the device or through Open WebUI; null for
/// none.
typedef ChatSendRouteFacts = ({
  bool temporaryChat,
  bool othersChat,
  bool temporaryChatEnabled,
  bool hasDatabase,
  bool reviewerMode,
  bool modelSelected,
  bool hermesModel,
  bool libreChatModel,
  bool libreChatChat,
  DirectModelSource? directBinding,
});

/// How a new message is sent, the first reason that applies winning.
ChatSendRoute chatSendRoute(ChatSendRouteFacts facts) {
  if (facts.temporaryChat) return ChatSendRoute.temporaryChat;
  if (facts.othersChat) return ChatSendRoute.sharedChat;
  if (facts.hermesModel) return ChatSendRoute.hermes;
  if (facts.libreChatModel || facts.libreChatChat) {
    return ChatSendRoute.libreChat;
  }
  if (facts.directBinding != null) return ChatSendRoute.direct;
  if (!facts.hasDatabase ||
      facts.reviewerMode ||
      !facts.modelSelected ||
      facts.temporaryChatEnabled) {
    return ChatSendRoute.notDurable;
  }
  return ChatSendRoute.outbox;
}

/// Whether the send says when its turn reaches its run: a Hermes turn or a
/// device Direct one. An Open WebUI Direct one, sent through the server,
/// does not. The composer keeps such a send's draft until then.
bool chatSendSignalsTurnStart(ChatSendRouteFacts facts) =>
    facts.hermesModel || facts.directBinding == DirectModelSource.device;

/// Whether the send takes the composer's context attachments. A LibreChat,
/// Hermes or device Direct send refuses them before the turn shows
/// ([ChatContextNotTakenException]); every other send puts them in the
/// message.
bool chatSendTakesContext(ChatSendRouteFacts facts) =>
    !facts.hermesModel &&
    !facts.libreChatModel &&
    !facts.libreChatChat &&
    facts.directBinding != DirectModelSource.device;

/// Raised when a send carries context attachments that its backend does not
/// take ([chatSendTakesContext]), before anything is written or sent: the
/// context and the draft stay.
final class ChatContextNotTakenException implements Exception {
  const ChatContextNotTakenException();

  String get message =>
      'This model cannot use notes, knowledge or web pages. Remove them to '
      'send.';

  @override
  String toString() => message;
}

/// Why a new message will not be sent, as the send refuses it before
/// anything is written. Each reason is one of the send's own checks.
enum ChatSendRefusal {
  /// No model is chosen (`isSendBlocked`).
  noModel,

  /// A LibreChat chat with a model that is not LibreChat's
  /// (`_sendMessageInternal`).
  libreChatChatOtherModel,

  /// A LibreChat model in a chat that is not LibreChat's
  /// (`_sendLibreChatMessage`).
  libreChatModelOtherChat,

  /// A LibreChat model starting a new chat with the temporary-chat switch
  /// on (`LibreChatTemporaryChatException`).
  libreChatTemporaryChat,

  /// A new chat with the temporary-chat switch on, which the account may not
  /// have with this model (`TemporaryChatNotAllowedException`).
  temporaryChatNotAllowed,

  /// A Direct (or Apple) model the app minted whose connection is gone (a
  /// removed profile): `isSendBlocked` refuses it before anything is sent.
  /// Its trusted origin decides, not its id: a server's own model whose id
  /// merely starts with `direct:` is the server's.
  directModelUnavailable,

  /// A chat kept on the device by a Direct connection, continued with a
  /// model that is not one (`isModelCompatibleWithConversation`).
  directChatOtherModel,
}

/// Why the send will refuse the next message, or null when it will try it,
/// checked in the send's order. [newChat]: no chat is open yet.
/// [directLocalChat]: the open chat is kept on the device by a Direct
/// connection. [directModelUnbound]: the chosen model was minted as a Direct
/// one and its connection is gone ([facts]' `directBinding` is null then),
/// as `isSendBlocked` reads it. Both are required: `chatSendRefusalFor`
/// reads them with the facts. [temporaryAllowed]: a new chat with the model
/// may be a temporary one (`mayStartTemporaryChat`).
///
/// What the facts do not carry is not decided here: an answer still running
/// (the message waits or is queued), no server session (nothing reaches the
/// server without one, an upload included), a deleted chat (refused by the
/// protocol's send before the core is asked), and what the server itself
/// refuses.
ChatSendRefusal? chatSendRefusal(
  ChatSendRouteFacts facts, {
  required bool newChat,
  required bool directLocalChat,
  required bool directModelUnbound,
  bool temporaryAllowed = true,
}) {
  if (facts.libreChatModel) {
    if (!newChat && !facts.libreChatChat) {
      return ChatSendRefusal.libreChatModelOtherChat;
    }
    if (newChat && facts.temporaryChatEnabled) {
      return ChatSendRefusal.libreChatTemporaryChat;
    }
    return null;
  }
  if (facts.libreChatChat) return ChatSendRefusal.libreChatChatOtherModel;
  if (!facts.modelSelected) return ChatSendRefusal.noModel;
  if (directModelUnbound) return ChatSendRefusal.directModelUnavailable;
  if (directLocalChat && facts.directBinding != DirectModelSource.device) {
    return ChatSendRefusal.directChatOtherModel;
  }
  if (newChat && facts.temporaryChatEnabled && !temporaryAllowed) {
    return ChatSendRefusal.temporaryChatNotAllowed;
  }
  return null;
}
