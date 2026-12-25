part of 'chat_providers.dart';

/// What of the open temporary chat the account's server has not been sent, as
/// a model of the account is asked next: what a Direct connection or an Apple
/// model was told. The person says first whether it may go there
/// ([agreeToEarlierMessages]).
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
/// beside it. An address is the host, with its port and path where the host
/// says no more than the name, or that other server is at the same one.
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
  final address =
      name == host || namesakes.any((other) => hostOf(other) == host)
      ? serverAddressInFull(server.url)
      : host;
  return name == host ? (address, null) : (name, address);
}

/// The person's yes to [EarlierMessages], kept beside the open chat until what
/// it was given for has started or was refused. It moves nothing by itself.
final class EarlierMessagesYes extends Notifier<AgreedEarlierMessages?> {
  @override
  AgreedEarlierMessages? build() => null;

  void _set(AgreedEarlierMessages? yes) => state = yes;
}

/// A yes, and what comes of it ([EarlierMessagesYes]).
typedef AgreedEarlierMessages = ({
  EarlierMessages agreed,
  void Function()? requireWanted,

  /// What [readyToTakeEarlierMessages] waited for.
  ({Object? api, Object? session, String? socket})? ready,
});

final earlierMessagesYesProvider =
    NotifierProvider<EarlierMessagesYes, AgreedEarlierMessages?>(
      EarlierMessagesYes.new,
    );

EarlierMessagesYes _yesOf(dynamic ref) =>
    ref.read(earlierMessagesYesProvider.notifier) as EarlierMessagesYes;

/// The person said yes to [earlier]. The turn, batch or call it is for may take
/// the chat along ([takeAgreedEarlierMessages]), which ends the yes. Who says it
/// for a turn ends it when the turn was refused ([endEarlierMessagesYes]); a
/// batch and a call end their own. [requireWanted] is asked at that last moment, and throws once it is
/// wanted no more.
void agreeToEarlierMessages(
  dynamic ref,
  EarlierMessages earlier, {
  void Function()? requireWanted,
}) =>
    _yesOf(ref)
        ._set((agreed: earlier, requireWanted: requireWanted, ready: null));

/// What the yes was given for has started, or was refused.
void endEarlierMessagesYes(dynamic ref) => _yesOf(ref)._set(null);

/// Refuses a turn on the selected model that would take what was said before
/// to the account's server unasked. Nothing of the turn is written before it.
void requireEarlierMessagesSent(dynamic ref) {
  final earlier = earlierMessagesNotSent(ref);
  if (earlier == null) return;
  final yes = ref.read(earlierMessagesYesProvider) as AgreedEarlierMessages?;
  if (yes?.agreed.agreement != earlier.agreement) {
    throw EarlierMessagesNotSent(earlier);
  }
}

/// The waits of a handover, before the last checks of what starts: null where
/// none is agreed to, or they are done. Throws as a send does when the account cannot take the
/// turn, its server included: nothing moves for one that can't be reached.
Future<void>? readyToTakeEarlierMessages(dynamic ref) {
  final yes = ref.read(earlierMessagesYesProvider) as AgreedEarlierMessages?;
  if (yes == null || earlierMessagesNotSent(ref) == null) return null;
  if (yes.ready case final ready?
      when identical(_readApiServiceOrNull(ref), ready.api) &&
          identical(_readOpenWebUiAuthSessionEpoch(ref), ready.session) &&
          _connectedSocketSessionId(
                _readOpenWebUiSocketForApi(ref, ready.api),
              ) ==
              ready.socket) {
    return null;
  }
  return () async {
    final asked = ref.read(selectedModelProvider) as Model?;
    final api = _readApiServiceOrNull(ref);
    final session = _readOpenWebUiAuthSessionEpoch(ref);
    // A deletion still out decides what the chat says.
    await whileChatHeldByCore(ref, chatId: yes.agreed.chatId);
    if (asked == null || api is! ApiService || !openWebUiSignedIn(ref)) {
      throw const ChatBackendNotReadyException(
        ChatBackendNotReady.openWebUiSignedOut,
      );
    }
    await accountStoreForTurn(ref, asked, temporary: true);
    // The turn reads them too, and goes nowhere without.
    await api.getUserSettings();
    final socket = _readOpenWebUiSocketForApi(ref, api);
    final needsSocket = ref.read(temporaryChatNeedsSocketProvider) as bool;
    final socketSession = needsSocket
        ? await _ensureConnectedSocketSessionId(socket)
        : _connectedSocketSessionId(socket);
    if (needsSocket && socketSession == null) {
      throw const TemporaryChatNeedsConnectionException();
    }
    if (!identical(ref.read(earlierMessagesYesProvider), yes)) return;
    _yesOf(ref)._set((
      agreed: yes.agreed,
      requireWanted: yes.requireWanted,
      ready: (api: api, session: session, socket: socketSession),
    ));
  }();
}

/// The last step of what starts, once nothing can refuse it any more: goes on
/// with the open temporary chat as one of the account's. A new temporary chat of
/// the account's, with the same messages, takes the old one's place. No chat
/// changes its owner: what still comes for the old one finds it gone. The queue
/// and the draft ([draftFollowsChat]) follow by the old and the new id
/// ([activeConversationInPlaceRemapProvider]).
///
/// Whether it did: false where there was nothing to ask. There is no wait in
/// it. It throws, and leaves the chat as it was, when the person did not agree
/// to just this ([EarlierMessagesNotSent]), or the account changed.
bool takeAgreedEarlierMessages(dynamic ref) {
  requireEarlierMessagesSent(ref);
  final now = earlierMessagesNotSent(ref);
  if (now == null) return false;
  final yes = ref.read(earlierMessagesYesProvider) as AgreedEarlierMessages;
  final ready = yes.ready;
  if (ready == null) throw EarlierMessagesNotSent(now);
  if (!identical(_readApiServiceOrNull(ref), ready.api) ||
      !identical(_readOpenWebUiAuthSessionEpoch(ref), ready.session)) {
    throw ChatSendNotSent('Not sent: the account changed.');
  }
  if (ref.read(isChatStreamingProvider) == true) {
    throw ChatSendNotSent('Not sent: the chat changed.');
  }
  // Any chat of an account not ready is cleared.
  if (!openWebUiAccountStorageIsCertified(ref)) {
    throw ChatSendNotSent('Not sent: its account is not ready.');
  }
  yes.requireWanted?.call();
  final chat = ref.read(activeConversationProvider) as Conversation;
  final asked = ref.read(selectedModelProvider) as Model;
  final next = asTheAccounts(
    chat.copyWith(
      id: newTemporaryChatId(ready.socket),
      model: asked.id,
      messages: ref.read(chatMessagesProvider) as List<ChatMessage>,
      updatedAt: DateTime.now(),
    ),
  );
  endEarlierMessagesYes(ref);
  ref
      .read(activeConversationInPlaceRemapProvider.notifier)
      .mark(fromId: chat.id, toId: next.id);
  ref.read(activeConversationProvider.notifier).set(next);
  return true;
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

/// A new temporary chat's id: `local:<socket session>:<uuid>`.
///
/// Open WebUI 0.13 reads the socket session that started a temporary chat from
/// its id, after the prefix and up to a colon, and refuses the chat's first
/// request from any other session, or any id whose rest is not a lowercase
/// hyphenated uuid. Older servers only check the prefix. Without a session
/// the id is `local:<uuid>`, which only an older server answers (over HTTP).
String newTemporaryChatId(String? socketSessionId) {
  final id = const Uuid().v4();
  if (socketSessionId == null || socketSessionId.isEmpty) return 'local:$id';
  return 'local:$socketSessionId:$id';
}

/// The session part of a temporary chat id `local:<session>:<uuid>`, or null
/// for an id that names none.
String? temporaryChatSessionOf(String chatId) {
  if (!chatId.startsWith('local:')) return null;
  final rest = chatId.substring('local:'.length);
  final colon = rest.indexOf(':');
  return colon <= 0 ? null : rest.substring(0, colon);
}

/// The id the temporary chat [chatId] is sent under from the socket session
/// [sessionId].
///
/// Open WebUI 0.13 takes a temporary chat it does not hold yet only from the
/// session its id names. A chat it holds follows the account's newest
/// session, so a later turn from another session is fine. When the id names
/// another session, the server is asked through its resume endpoint, which
/// also moves a chat it holds to [sessionId]. A chat it does not hold
/// ([unknownToServer] when this send named it), whose first request failed
/// or that the server forgot, is renamed in place for [sessionId]: the server
/// keeps nothing else of a temporary chat, as every request carries the whole
/// conversation. Servers before 0.13 do not check the session, and keep the
/// id.
Future<String> _temporaryChatIdForSession(
  dynamic ref, {
  required ApiService api,
  required String chatId,
  required String sessionId,
  required bool unknownToServer,
}) async {
  // Only a temporary chat: temporary mode can be on while a saved chat is
  // open, and a saved chat's id is the server's.
  if (!isTemporaryChat(chatId)) return chatId;
  if (temporaryChatSessionOf(chatId) == sessionId) return chatId;
  // A chat kept on the device, such as one made offline that has not reached
  // the server yet, has an id its stored rows depend on.
  final active = ref.read(activeConversationProvider) as Conversation?;
  if (active == null ||
      active.id != chatId ||
      chatStorageKindOf(active) != null) {
    return chatId;
  }
  if (!unknownToServer) {
    try {
      await api.resumeTemporaryChat(chatId, sessionId: sessionId);
      return chatId;
    } on TemporaryChatUnavailable {
      // Not held for this session: renamed below.
    } catch (error) {
      DebugLogger.log(
        'temporary-chat-session-check-failed',
        scope: 'chat/providers',
        data: {'errorType': error.runtimeType.toString()},
      );
      return chatId;
    }
  }
  final renewedId = newTemporaryChatId(sessionId);
  ref
      .read(activeConversationProvider.notifier)
      .remapIdInPlace(fromId: chatId, toId: renewedId);
  return renewedId;
}
