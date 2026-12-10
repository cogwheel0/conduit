import '../../direct_connections/services/direct_model_registry.dart'
    show DirectModelSource;

/// How a new message goes out: through Open WebUI's [outbox], or at once for
/// the reason each other value names.
enum ChatSendRoute {
  /// A temporary chat, never stored.
  temporaryChat,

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
/// [temporaryChat]: the open chat is a temporary one.
/// [temporaryChatEnabled]: the temporary-chat switch is on for a new chat.
/// [hasDatabase]: the app has its local store. [reviewerMode]: the App
/// Review demo. [modelSelected]: a model is chosen. [hermesModel]: it is a
/// Hermes agent. [libreChatModel], [libreChatChat]: a LibreChat model, or a
/// LibreChat chat. [directBinding]: the model is a trusted Direct
/// connection's, reached from the device or through Open WebUI; null for
/// none.
typedef ChatSendRouteFacts = ({
  bool temporaryChat,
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

/// Whether the send takes the composer's context attachments. A LibreChat
/// send never reads them; a Hermes send refuses them
/// (`HermesAttachmentsUnsupportedException`), and so does a Direct
/// connection's on the device (`DirectChatInputException`); every other send
/// puts them in the message.
bool chatSendTakesContext(ChatSendRouteFacts facts) =>
    !facts.hermesModel &&
    !facts.libreChatModel &&
    !facts.libreChatChat &&
    facts.directBinding != DirectModelSource.device;

/// Whether a send made offline is said to be queued: the app has a durable
/// store and the chat is not temporary, whatever the model.
bool chatSendMayQueueOffline(ChatSendRouteFacts facts) =>
    facts.hasDatabase &&
    !facts.reviewerMode &&
    !facts.temporaryChatEnabled &&
    !facts.temporaryChat;
