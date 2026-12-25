part of 'chat_providers.dart';

/// What of the open temporary chat the account's server has not been sent, as
/// a model of the account is asked next: what a Direct connection or an Apple
/// model was told. The person says first whether it may go there
/// ([takeEarlierMessagesToAccount]).
@immutable
final class EarlierMessages {
  const EarlierMessages._({
    required this.chatId,
    required this.agreement,
    required this.server,
    required this.serverHost,
    required this.model,
    required this.hasDocuments,
  });

  final String chatId;

  /// What a yes to these names: this chat, on this server, and by a
  /// fingerprint what was said in it and the address it goes to. An answer
  /// asked for again keeps its message's id, and a server its own when its
  /// address is edited, so the ids alone would not tell.
  final String agreement;

  /// What the account's server is called, and its address where another one
  /// here is called the same.
  final String server;
  final String? serverHost;

  /// The name of the model asked next.
  final String model;

  /// Whether a document read on this device is among them: its text stays here.
  final bool hasDocuments;
}

/// A fingerprint of [address] and what [messages] would tell the server there:
/// their words, files and tool output, and those of the versions beside them.
/// What comes to a message later without being said (its usage, suggested
/// follow-ups) is not in it.
String _fingerprintOf(String? address, List<ChatMessage> messages) => sha256
    .convert(
      utf8.encode(
        jsonEncode([
          address,
          for (final message in messages) ...[
            message.id,
            message.role,
            message.content,
            message.contextSummary,
            message.attachmentIds,
            message.files,
            message.output,
            for (final version in message.versions)
              [version.id, version.content, version.files, version.output],
          ],
        ], toEncodable: (value) => '$value'),
      ),
    )
    .toString();

/// A turn refused before anything of it was written or sent, because it would
/// take [earlier] to the account's server unasked.
final class EarlierMessagesNotSent extends ChatSendNotSent {
  EarlierMessagesNotSent(this.earlier)
    : super('Not sent: the earlier messages have not been to the server.');

  final EarlierMessages earlier;
}

/// [EarlierMessages] of the open chat for a turn on [model], the one selected
/// when not given; null when there is nothing to ask. A Direct or Apple model
/// was asked last in a chat with the mark, and every turn of the account's
/// takes the whole chat along: without the mark all of it has been there.
EarlierMessages? earlierMessagesNotSent(dynamic ref, {Model? model}) {
  final chat = ref.read(activeConversationProvider) as Conversation?;
  final asked = model ?? ref.read(selectedModelProvider) as Model?;
  if (chat == null ||
      asked == null ||
      !isUnstoredChat(chat) ||
      chat.metadata['backend'] != kDirectTransport ||
      ref.read(reviewerModeProvider) == true ||
      isHermesModel(asked) ||
      isLibreChatModel(asked)) {
    return null;
  }
  final binding = (ref.read(directModelRegistryProvider) as DirectModelRegistry)
      .resolve(asked);
  // One minted here whose connection is gone answers nowhere.
  if (binding == null
      ? hasReservedDirectIdentity(asked)
      : binding.source == DirectModelSource.device) {
    return null;
  }
  final messages = ref.read(chatMessagesProvider) as List<ChatMessage>;
  final server =
      (ref.read(activeServerProvider) as AsyncValue<ServerConfig?>).value;
  final others =
      (ref.read(serverConfigsProvider) as AsyncValue<List<ServerConfig>>)
          .value ??
      const <ServerConfig>[];
  final (name, address) = _serverCalled(server, others);
  return EarlierMessages._(
    chatId: chat.id,
    agreement:
        '${server?.id} ${chat.id} ${_fingerprintOf(server?.url, messages)}',
    server: name,
    serverHost: address,
    model: asked.name,
    hasDocuments: messages.any(
      (message) => messageFileIds(message).any(isDeviceDocumentId),
    ),
  );
}

/// What the question calls [server], and its address where another server
/// among [accounts] has the same name. One called by its host has no address
/// beside it. An address is the host, with its port and path where that other
/// server is at the same host.
(String, String?) _serverCalled(
  ServerConfig? server,
  List<ServerConfig> accounts,
) {
  if (server == null) return ('', null);
  String hostOf(ServerConfig config) => Uri.tryParse(config.url)?.host ?? '';
  final name = configServerDisplayName(server, null);
  final host = hostOf(server);
  final namesakes = accounts.where(
    (other) =>
        other.url != server.url && configServerDisplayName(other, null) == name,
  );
  if (namesakes.isEmpty) return (name, null);
  final address = namesakes.any((other) => hostOf(other) == host)
      ? serverAddressInFull(server.url)
      : host;
  return name == host ? (address, null) : (name, address);
}

/// Refuses a turn on the selected model that would take what was said before
/// to the account's server unasked. Nothing of the turn is written before it.
void requireEarlierMessagesSent(dynamic ref) {
  if (earlierMessagesNotSent(ref) case final earlier?) {
    throw EarlierMessagesNotSent(earlier);
  }
}

/// Goes on with the open temporary chat as one of the account's, after the
/// person said yes to [agreed]: a new temporary chat of the account's, with
/// the same messages, takes the old one's place. No chat changes its owner:
/// what still comes for the old one finds it gone. The queue and the draft
/// ([draftFollowsChat]) follow by the old and the new id
/// ([activeConversationInPlaceRemapProvider]). Nothing is sent yet. Returns the
/// new chat's id.
///
/// Throws [EarlierMessagesNotSent] when the chat is no longer what was agreed
/// to, and as a send does when the account cannot take the turn: the old chat
/// then stays as it was. So it does when [requireWanted], asked after every
/// wait, throws.
Future<String> takeEarlierMessagesToAccount(
  dynamic ref,
  EarlierMessages agreed, {
  Model? model,
  void Function()? requireWanted,
}) {
  final asked = model ?? ref.read(selectedModelProvider) as Model?;
  final api = _readApiServiceOrNull(ref);
  final session = _readOpenWebUiAuthSessionEpoch(ref);
  void requireAgreed() {
    requireWanted?.call();
    if (!identical(_readApiServiceOrNull(ref), api) ||
        !identical(_readOpenWebUiAuthSessionEpoch(ref), session)) {
      throw ChatSendNotSent('Not sent: the account changed.');
    }
    final now = earlierMessagesNotSent(ref, model: asked);
    if (now == null ||
        now.chatId != agreed.chatId ||
        ref.read(isChatStreamingProvider) == true) {
      throw ChatSendNotSent('Not sent: the chat changed.');
    }
    if (now.agreement != agreed.agreement) {
      throw EarlierMessagesNotSent(now);
    }
  }

  return Future<String>.sync(() async {
    // A deletion still out decides what the chat says.
    await whileChatHeldByCore(ref, chatId: agreed.chatId);
    return (ref.read(chatTurnHoldsProvider.notifier) as ChatTurnHolds).holding(
      agreed.chatId,
      () async {
        requireAgreed();
        if (asked == null || !openWebUiSignedIn(ref)) {
          throw const ChatBackendNotReadyException(
            ChatBackendNotReady.openWebUiSignedOut,
          );
        }
        await accountStoreForTurn(ref, asked, temporary: true);
        final socket = _readOpenWebUiSocketForApi(ref, api);
        final needsSocket = ref.read(temporaryChatNeedsSocketProvider) as bool;
        final socketSession = needsSocket
            ? await _ensureConnectedSocketSessionId(socket)
            : _connectedSocketSessionId(socket);
        if (needsSocket && socketSession == null) {
          throw const TemporaryChatNeedsConnectionException();
        }
        requireAgreed();
        // Any chat of an account not ready is cleared.
        if (!openWebUiAccountStorageIsCertified(ref)) {
          throw ChatSendNotSent('Not sent: its account is not ready.');
        }
        final chat = ref.read(activeConversationProvider) as Conversation;
        final next = asTheAccounts(
          chat.copyWith(
            id: newTemporaryChatId(socketSession),
            model: asked.id,
            messages: ref.read(chatMessagesProvider) as List<ChatMessage>,
            updatedAt: DateTime.now(),
          ),
        );
        ref
            .read(activeConversationInPlaceRemapProvider.notifier)
            .mark(fromId: chat.id, toId: next.id);
        ref.read(activeConversationProvider.notifier).set(next);
        return next.id;
      },
    );
  });
}

/// Whether what the composer holds for the chat [previousId] goes along to
/// [nextId]: the open chat is the same one under another id, as when a Hermes
/// answer goes on in another session, or a temporary chat goes on as the
/// account's.
bool draftFollowsChat(
  ChatModelRead read, {
  required String previousId,
  required String nextId,
}) {
  final remap = read(activeConversationInPlaceRemapProvider);
  return remap != null &&
      remap.fromId == previousId &&
      remap.toId == nextId &&
      isTemporaryChat(previousId) &&
      isTemporaryChat(nextId);
}
