part of 'chat_providers.dart';

/// What of the open temporary chat has not been where its next turn goes: to
/// the account's server, what a Direct connection, an Apple model or Hermes was
/// told; to a Direct connection, Private Cloud Compute or Hermes, what anyone
/// else was. The person says first whether it may go there
/// ([EarlierMessagesYes]).
@immutable
final class EarlierMessages {
  const EarlierMessages._({
    required this.chatId,
    required this.agreement,
    required this.server,
    required this.serverHost,
    required this._asked,
    this.hasDocuments = false,
    this.sendsDocuments = false,
    this.hermesKeeps = false,
    this.goAlong = true,
    this._handsOver = false,
    this._connection,
  });

  final String chatId;

  /// What a yes to these names: this chat, on this server, by a fingerprint
  /// what was said in it and the address it goes to, and the account's Direct
  /// connection that is asked, if any. An answer asked for again keeps its
  /// message's id, and a server or a connection its own when its address is
  /// edited, so the ids alone would not tell.
  final String agreement;

  /// The connection it goes to, by its mark in the chat ([toldConnectionOf],
  /// [toldThroughAccount]); null where that is the account's server alone.
  final String? _connection;

  /// Whether the chat goes on as one of the account's, whose server has not had
  /// all of it.
  final bool _handsOver;

  /// What the account's server or the connection is called, and its address
  /// where another one here, or the model asked, is called the same.
  final String server;
  final String? serverHost;

  final Model _asked;

  /// The name of the model asked next.
  String get model => _asked.name;

  /// Whether a document read on this device is among them whose text stays here.
  final bool hasDocuments;

  /// Whether the text of the chat's documents goes along: a connection is told
  /// it with the rest, as for any question of a chat.
  final bool sendsDocuments;

  /// Whether Hermes answers, which keeps the question and the answer in a
  /// session of its own until somebody deletes it there.
  final bool hermesKeeps;

  /// Whether what was said before goes along. False only where Hermes takes the
  /// new message alone (Hermes Desktop): what is asked about then is that it
  /// keeps it, once in a chat.
  final bool goAlong;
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
/// when not given; null when there is nothing to ask. Every turn takes the
/// whole chat along, so whoever was asked last has had all of it: a connection
/// by its mark ([toldConnectionOf]), else the account's server. What stays on
/// this device asks nothing (Apple On-Device).
EarlierMessages? earlierMessagesNotSent(dynamic ref, {Model? model}) {
  final chat = ref.read(activeConversationProvider) as Conversation?;
  final asked = model ?? ref.read(selectedModelProvider) as Model?;
  if (chat == null ||
      asked == null ||
      !isUnstoredChat(chat) ||
      isHermesSessionConversation(chat) ||
      ref.read(reviewerModeProvider) == true ||
      isLibreChatModel(asked)) {
    return null;
  }
  final binding = (ref.read(directModelRegistryProvider) as DirectModelRegistry)
      .resolve(asked);
  // One minted here whose connection is gone answers nowhere.
  if (binding == null && hasReservedDirectIdentity(asked)) return null;
  final told = toldConnectionOf(chat);
  final messages = ref.read(chatMessagesProvider) as List<ChatMessage>;
  if (isHermesModel(asked)) {
    return _notToldToHermes(ref, asked, chat, messages, told: told);
  }
  if (binding?.source == DirectModelSource.device) {
    return _notToldTo(ref, binding!, asked, chat, messages, told: told);
  }
  final through = _throughAccount(ref, binding);
  if (told == null) {
    return through == null || _hasAllThroughAccount(ref, chat, through)
        ? null
        : _notToldThroughAccount(ref, through, asked, chat, messages);
  }
  final server =
      (ref.read(activeServerProvider) as AsyncValue<ServerConfig?>).value;
  final others =
      (ref.read(
        serverConfigsProvider,
      ) as AsyncValue<List<ServerConfig>>).value ??
      const <ServerConfig>[];
  final (name, address) = server == null
      ? ('', null)
      : _calledHere(_placeOf(server), others.map(_placeOf), asked);
  final sendsDocuments = through != null && messages.any(_hasServerDocument);
  return EarlierMessages._(
    chatId: chat.id,
    agreement:
        '${server?.id} ${chat.id} ${_fingerprintOf(server?.url, messages)}'
        // One object for as long as the connection asks the same place.
        '${binding == null ? '' : ' ${_connectionNumbers[binding] ??= ++_lastConnectionNumber}'}',
    // Both get it: the server, and from here the account's own connection.
    server: [name, ?through?.name].join(', '),
    serverHost: address,
    asked: asked,
    hasDocuments: !sendsDocuments && messages.any(_hasDeviceDocument),
    sendsDocuments: sendsDocuments,
    handsOver: true,
    connection: through == null ? null : connectionTold(through),
  );
}

/// The connection of the account's own that [binding]'s model is asked on: an
/// Open WebUI server before 0.13.4 hands the request, with the whole chat, back
/// to this device, which sends it there. Null for any other model.
DirectConnectionProfile? _throughAccount(
  dynamic ref,
  DirectModelBinding? binding,
) => binding?.source != DirectModelSource.openWebUi
    ? null
    : _connectionsHere(ref)
          .where((profile) => profile.id == binding!.profileId)
          .firstOrNull;

/// Whether [connection], one of the account's own, was asked last in [chat],
/// and so has had all of it.
bool _hasAllThroughAccount(
  dynamic ref,
  Conversation chat,
  DirectConnectionProfile connection,
) {
  final told = toldThroughAccount(chat);
  if (told == null || told.to != connectionTold(connection)) return false;
  final relayed =
      ref.read(openWebUiRelayedAnswersProvider) as Map<String, String>;
  return told.turn == null || relayed[told.turn] == told.to;
}

/// [earlierMessagesNotSent] for a turn on [asked], a model of [connection], one
/// of the account's own, in a chat the account's server has had.
EarlierMessages? _notToldThroughAccount(
  dynamic ref,
  DirectConnectionProfile connection,
  Model asked,
  Conversation chat,
  List<ChatMessage> messages,
) {
  if (messages.isEmpty) return null;
  _NamedPlace named(DirectConnectionProfile profile) =>
      (name: profile.name, url: profile.baseUrl);
  final (name, address) = _calledHere(
    named(connection),
    _connectionsHere(ref).map(named),
    asked,
  );
  final sendsDocuments = messages.any(_hasServerDocument);
  final destination = connectionTold(connection);
  return EarlierMessages._(
    chatId: chat.id,
    agreement:
        'account $destination ${chat.id} '
        '${_fingerprintOf(connection.baseUrl, messages)}',
    server: name,
    serverHost: address,
    asked: asked,
    hasDocuments: !sendsDocuments && messages.any(_hasDeviceDocument),
    sendsDocuments: sendsDocuments,
    connection: destination,
  );
}

bool _hasDeviceDocument(ChatMessage message) =>
    messageFileIds(message).any(isDeviceDocumentId);

/// Whether [message] was sent with something the account's server reads and
/// puts, as text, into each request of the chat it hands back.
bool _hasServerDocument(ChatMessage message) =>
    message.role == 'user' &&
    (message.files?.any(
          (file) =>
              !isFileOnNoServer(file) &&
              !const {'image', 'video'}.contains(file['type']) &&
              !isImageFileRecord(file),
        ) ??
        false);

/// Marks the open temporary chat, one of the account's, as asked next by the
/// answer [turn] on [route], a model of the account's own connection, or null
/// for one of its server's: what is said from here on is for that one alone.
void _markThroughAccount(
  dynamic ref,
  _ResolvedDirectRoute? route, {
  required String? turn,
}) {
  final chat = ref.read(activeConversationProvider) as Conversation?;
  if (chat == null ||
      !isUnstoredChat(chat) ||
      isHermesSessionConversation(chat)) {
    return;
  }
  final connection = route?.profile;
  if (connection == null
      ? toldThroughAccount(chat) == null
      : _hasAllThroughAccount(ref, chat, connection)) {
    return;
  }
  ref
      .read(activeConversationProvider.notifier)
      .set(
        asToldThroughAccount(
          chat.copyWith(
            messages: ref.read(chatMessagesProvider) as List<ChatMessage>,
          ),
          connection == null
              ? null
              : (to: connectionTold(connection), turn: turn),
        ),
      );
}

/// [earlierMessagesNotSent] for a turn on [asked], a model of this device's
/// connection [binding].
EarlierMessages? _notToldTo(
  dynamic ref,
  DirectModelBinding binding,
  Model asked,
  Conversation chat,
  List<ChatMessage> messages, {
  required String? told,
}) {
  if (binding.profileId == kAppleOnDeviceProfileId || messages.isEmpty) {
    return null;
  }
  final connections = _connectionsHere(ref);
  final connection = connections
      .where((profile) => profile.id == binding.profileId)
      .firstOrNull;
  // Without it the turn is refused as one with no connection.
  if (connection == null) return null;
  final destination = connectionTold(connection);
  if (told == destination) return null;
  _NamedPlace named(DirectConnectionProfile profile) =>
      (name: profile.name, url: profile.baseUrl);
  final (name, address) = _calledHere(
    named(connection),
    connections.map(named),
    asked,
  );
  return EarlierMessages._(
    chatId: chat.id,
    agreement: '$destination ${chat.id} ${_fingerprintOf(null, messages)}',
    server: name,
    serverHost: address,
    asked: asked,
    sendsDocuments: messages.any(_hasDirectDocument),
    connection: destination,
  );
}

bool _hasDirectDocument(ChatMessage message) =>
    message.files?.any(
      (file) => const {
        'direct_local',
        'direct_openrouter_pdf',
      }.contains(file['source']),
    ) ??
    false;

/// [earlierMessagesNotSent] for a turn on [asked], a model of the Hermes
/// connection in use.
EarlierMessages? _notToldToHermes(
  dynamic ref,
  Model asked,
  Conversation chat,
  List<ChatMessage> messages, {
  required String? told,
}) {
  if (messages.isEmpty || ref.read(hermesApiServiceProvider) == null) {
    return null;
  }
  final config = ref.read(hermesConfigProvider) as HermesConfig;
  final destination = hermesTold(hermesConnectionIdentity(config));
  // A new session of Hermes Desktop starts with the new message alone, unless
  // the chat goes on from another Hermes connection.
  final goAlong =
      config.mode != HermesBackendMode.desktopGateway ||
      _leavesHermesConnection(ref, chat);
  if (told == destination || !goAlong && keptByHermes(chat, destination)) {
    return null;
  }
  final (name, address) = _calledHere(
    (name: config.name ?? 'Hermes', url: config.baseUrl),
    [
      for (final connection in (ref.read(
        hermesConfigProvider.notifier,
      ) as HermesConfigController).connections)
        (name: connection.name, url: connection.baseUrl),
    ],
    asked,
  );
  final sendsDocuments =
      goAlong &&
      messages.any(
        (message) => _trustedHermesReplayDocumentPrompt(message) != null,
      );
  return EarlierMessages._(
    chatId: chat.id,
    agreement: '$goAlong ${chat.id} ${_fingerprintOf(destination, messages)}',
    server: name,
    serverHost: address,
    asked: asked,
    hasDocuments:
        goAlong && !sendsDocuments && messages.any(_hasDirectDocument),
    sendsDocuments: sendsDocuments,
    hermesKeeps: true,
    goAlong: goAlong,
    connection: destination,
  );
}

/// The open temporary chat, still [asked], for a mark that Hermes is asked in it.
Conversation? _openForHermes(dynamic ref, Conversation? asked) {
  final chat = ref.read(activeConversationProvider) as Conversation?;
  return chat != null &&
          chat.id == asked?.id &&
          isUnstoredChat(chat) &&
          !isHermesSessionConversation(chat)
      ? chat
      : null;
}

String _hermesToldNow(dynamic ref) => hermesTold(
  hermesConnectionIdentity(ref.read(hermesConfigProvider) as HermesConfig),
);

/// Marks [asked], the open temporary chat, as told to no one while a message to
/// Hermes is made ready in it, as [_ToldMark] does for a connection: its words
/// are for Hermes alone, should it never go out.
void _markHermesAskedNext(dynamic ref, Conversation? asked) {
  final chat = _openForHermes(ref, asked);
  if (chat == null || toldConnectionOf(chat) == _hermesToldNow(ref)) return;
  ref.read(activeConversationProvider.notifier).set(asHermesAskedNext(chat));
}

/// Marks [asked], the open temporary chat, as [told] to a Hermes connection,
/// which has the turn answered by [answerId], or may have it. Not once a later
/// turn is in the chat: that one went elsewhere, or makes its own mark.
void _markToldToHermes(
  dynamic ref,
  Conversation? asked,
  String answerId,
  String told,
) {
  final Conversation? chat;
  final List<ChatMessage> messages;
  try {
    chat = _openForHermes(ref, asked);
    messages = ref.read(chatMessagesProvider) as List<ChatMessage>;
  } catch (_) {
    // Gone with its window by the time Hermes answered.
    return;
  }
  if (chat == null || messages.lastOrNull?.id != answerId) return;
  ref
      .read(activeConversationProvider.notifier)
      .set(asToldToHermes(chat.copyWith(messages: messages), told));
}

/// [_markToldToHermes] of the turn of [owner].
void _tellsHermes(
  dynamic ref,
  _HermesConversationOwner owner,
  String answerId,
  String told,
) => _markToldToHermes(ref, owner._conversationSnapshot, answerId, told);

typedef _NamedPlace = ({String name, String url});

_NamedPlace _placeOf(ServerConfig server) =>
    (name: configServerDisplayName(server, null), url: server.url);

/// What the question calls [place], and its address where another one [here],
/// or the [model] asked there, has the same name. One called by its host has no
/// address beside it. An address is the host, with its port and path where the
/// host says no more than the name, or that other one is at the same one.
(String, String?) _calledHere(
  _NamedPlace place,
  Iterable<_NamedPlace> here,
  Model model,
) {
  String hostOf(_NamedPlace place) => Uri.tryParse(place.url)?.host ?? '';
  final (:name, :url) = place;
  final host = hostOf(place);
  final namesakes = here.where(
    (other) => other.url != url && other.name == name,
  );
  if (namesakes.isEmpty && model.name != name) return (name, null);
  final address =
      name == host || namesakes.any((other) => hostOf(other) == host)
      ? serverAddressInFull(url)
      : host;
  return name == host ? (address, null) : (name, address);
}

/// The person's yes to [agreed], for one send, batch, regenerate, edit or call.
/// What it was given for holds it and passes it on: nothing else can use it,
/// and it is gone with that, however that ends. It moves nothing by itself.
final class EarlierMessagesYes {
  EarlierMessagesYes(this.agreed, {this.requireWanted});

  final EarlierMessages agreed;

  /// Asked at the last moment ([takeAgreedEarlierMessages]): throws once what
  /// the yes is for is wanted no more.
  final void Function()? requireWanted;

  _HandoverReady? _ready;

  /// What the turn goes with, read once: what is picked later is for the next.
  _TurnChoices? _choices;
  bool _taken = false;

  /// The chat's id, once it went on as one of the account's.
  String? _handedTo;

  /// Whether it holds on to its end for [now], a turn on the same connection in
  /// the same chat, which an edit has cut since. The chat is marked as told once
  /// that turn's request leaves ([_ToldMark]).
  bool _stillFor(EarlierMessages now) {
    final (to, asked) = (now._connection, agreed._connection);
    return to != null &&
        to == asked &&
        now.chatId == (_handedTo ?? agreed.chatId);
  }

  /// The turn's own, where the chat was taken along for it: it has nothing left
  /// to be refused for. Null for any other turn.
  _TurnChoices? get _takenChoices =>
      _taken || !agreed._handsOver ? _choices : null;
  _TurnUserSettings? get _takenSettings => _taken ? _ready?.settings : null;
}

/// The composer's choices for a turn, but for its model ([turnModelNow]).
typedef _TurnChoices = ({
  List<String> toolIds,
  String? terminalId,
  bool webSearch,
  bool imageGeneration,
  bool codeInterpreter,
  List<String> filterIds,
  String? reasoningEffort,
});

/// A number for each connection a yes named, never given twice, as an object's
/// own hash can be once the object is gone.
final _connectionNumbers = Expando<int>('connections-agreed-to');
int _lastConnectionNumber = 0;

/// What an answer given again on [route] goes with: the [choices] agreed to,
/// else the composer's now, as the model that answers has them. That need not
/// be the composer's model.
({
  String? reasoningEffort,
  bool enableWebSearch,
  bool enableImageGeneration,
  List<String> toolIds,
})
_directSwitches(
  dynamic ref,
  _ResolvedDirectRoute route,
  _TurnChoices? choices,
) => (
  reasoningEffort: choices != null
      ? choices.reasoningEffort
      : _reasoningEffortOf(ref, route.model),
  enableWebSearch:
      choices?.webSearch ??
      ref.read(webSearchEnabledProvider) as bool &&
          webSearchAvailableFor(ref.read, route.model),
  enableImageGeneration:
      choices?.imageGeneration ??
      ref.read(imageGenerationEnabledProvider) as bool &&
          imageGenerationAvailableFor(ref.read, route.model),
  toolIds: [
    for (final id
        in choices?.toolIds ?? toolIdsInUseFor(ref.read, route.model))
      if (id.startsWith(kDirectMcpToolIdPrefix)) id,
  ],
);

/// What [readyToTakeEarlierMessages] waited for.
typedef _HandoverReady = ({
  Object api,
  Object? session,
  String? socket,
  _TurnUserSettings settings,
});

/// The model of a turn: the one the person said [yes] to, else [turn]'s own,
/// taken as it was asked for; one asked for now is on the one selected.
Model? turnModelNow(dynamic ref, [EarlierMessagesYes? yes, TurnModel? turn]) {
  if (yes == null) {
    return turn == null
        ? ref.read(selectedModelProvider) as Model?
        : turn.now(ref);
  }
  final asked = yes.agreed._asked;
  // As it is listed now, should the list be read again. With the chat taken
  // along, not on a connection pointed elsewhere since: nobody is asked then.
  final listed = TurnModel._listedNow(ref, asked.id);
  return listed == null ||
          yes._taken &&
              !identical(directBindingOf(listed), directBindingOf(asked))
      ? asked
      : listed;
}

/// A temporary chat a Direct or Apple model was asked in last, whose next turn
/// is on a model of an account that may not have temporary chats
/// ([mayStartTemporaryChat]): it would go on as a new one of the account's.
/// Thrown before the person is asked, and before anything is written or sent.
/// Saved, or with a model that is not the account's, the chat goes on.
final class TemporaryChatCannotGoOnException implements TemporaryChatRefused {
  const TemporaryChatCannotGoOnException();

  @override
  String toString() =>
      'TemporaryChatCannotGoOnException: this account may not have temporary '
      'chats; save the chat, or pick a model that is not the account\'s';
}

/// Refuses a turn on [model], else the one selected, that would take what was
/// said before where it has not been without a [yes] to just that. Nothing of
/// the turn is written before it. An account that may not have the chat is not
/// asked about ([TemporaryChatCannotGoOnException]).
void requireEarlierMessagesSent(
  dynamic ref, [
  EarlierMessagesYes? yes,
  Model? model,
]) {
  model ??= turnModelNow(ref, yes);
  final earlier = earlierMessagesNotSent(ref, model: model);
  if (earlier == null) return;
  if (!mayStartTemporaryChat(ref.read, model)) {
    throw const TemporaryChatCannotGoOnException();
  }
  if (yes == null ||
      (yes._taken
          ? !yes._stillFor(earlier)
          : yes.agreed.agreement != earlier.agreement)) {
    throw EarlierMessagesNotSent(earlier);
  }
}

/// The waits of a handover, before the last checks of what starts: null without
/// a [yes], or where they are done. Throws as a send does when the account
/// cannot take the turn, its server included: nothing moves for one that can't
/// be reached. What the turn goes with is read here, once ([toolIds] are its
/// tools, the picked ones when null), and goes with the [yes].
Future<void>? readyToTakeEarlierMessages(
  dynamic ref,
  EarlierMessagesYes? yes, {
  List<String>? toolIds,
}) {
  if (yes == null || yes._taken) return null;
  final asked = turnModelNow(ref, yes);
  if (earlierMessagesNotSent(ref, model: asked) == null) return null;
  final choices = yes._choices ??= (
    toolIds: List.unmodifiable(
      toolIds ?? toolIdsInUseFor(ref.read, asked),
    ),
    terminalId: selectedTerminalIdForChat(ref.read),
    webSearch:
        ref.read(webSearchEnabledProvider) == true &&
        webSearchAvailableFor(ref.read, asked),
    imageGeneration:
        ref.read(imageGenerationEnabledProvider) == true &&
        imageGenerationAvailableFor(ref.read, asked),
    codeInterpreter:
        ref.read(codeInterpreterEnabledProvider) == true &&
        asked != null &&
        _codeInterpreterBlockForModel(ref, asked) == null,
    filterIds: asked == null ? const [] : selectedFilterIdsForModel(ref, asked),
    reasoningEffort: asked == null
        ? null
        : directBindingOf(asked)?.source == DirectModelSource.device ||
              yes.agreed.hermesKeeps
        ? _reasoningEffortOf(ref, asked)
        : reasoningEffortForModel(ref.read, asked),
  );
  // A connection has nothing to wait for before its turn.
  if (!yes.agreed._handsOver) return null;
  if (yes._ready case final ready? when _isStillReady(ref, ready)) return null;
  return () async {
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
    final settings = await _TurnUserSettings.read(
      ref,
      first: () => api.getUserSettings(),
      toolIds: choices.toolIds,
      terminalId: terminalIdForModelRequest(
        asked,
        selectedTerminalId: choices.terminalId,
      ),
    );
    final socket = _readOpenWebUiSocketForApi(ref, api);
    final needsSocket = ref.read(temporaryChatNeedsSocketProvider) as bool;
    final socketSession = needsSocket
        ? await _ensureConnectedSocketSessionId(socket)
        : _connectedSocketSessionId(socket);
    if (needsSocket && socketSession == null) {
      throw await _withoutLiveUpdates(api);
    }
    yes._ready = (
      api: api,
      session: session,
      socket: socketSession,
      settings: settings,
    );
  }();
}

/// Whether the account is still the one [ready] waited for, and so is the
/// socket session where the new chat would hang on it: one that was not needed
/// then can be by now.
bool _isStillReady(dynamic ref, _HandoverReady ready) =>
    identical(_readApiServiceOrNull(ref), ready.api) &&
    identical(_readOpenWebUiAuthSessionEpoch(ref), ready.session) &&
    (ref.read(temporaryChatNeedsSocketProvider) != true ||
        ready.socket != null &&
            _connectedSocketSessionId(
                  _readOpenWebUiSocketForApi(ref, ready.api),
                ) ==
                ready.socket);

/// The last step of what starts, once nothing can refuse it any more. For a
/// connection nothing changes yet: the chat counts as told to it once the turn's
/// request leaves ([_ToldMark]). For the account it goes on as one of the
/// account's: a new one of the account's, with the same messages, takes the old
/// one's place. No chat changes its owner: what still comes for the old one finds
/// it gone. The queue and the draft ([draftFollowsChat]) follow by the old and
/// the new id ([activeConversationInPlaceRemapProvider]).
///
/// Whether it did: false where there was nothing to ask. There is no wait in
/// it. It throws, and leaves the chat as it was, when the person did not agree
/// to just this ([EarlierMessagesNotSent]), or the account or its connection
/// changed.
bool takeAgreedEarlierMessages(
  dynamic ref,
  EarlierMessagesYes? yes, [
  TurnModel? turn,
]) {
  final asked = turnModelNow(ref, yes, turn);
  final now = earlierMessagesNotSent(ref, model: asked);
  if (now == null) return false;
  requireEarlierMessagesSent(ref, yes, asked);
  final handsOver = now._handsOver;
  final ready = yes!._ready;
  if (handsOver && ready == null) throw EarlierMessagesNotSent(now);
  if (handsOver && !_isStillReady(ref, ready!)) {
    throw ChatSendNotSent('Not sent: the account or its connection changed.');
  }
  if (ref.read(isChatStreamingProvider) == true) {
    throw ChatSendNotSent('Not sent: the chat changed.');
  }
  // Any chat of an account not ready is cleared.
  if (handsOver && !openWebUiAccountStorageIsCertified(ref)) {
    throw ChatSendNotSent('Not sent: its account is not ready.');
  }
  yes.requireWanted?.call();
  if (!handsOver) {
    yes._taken = true;
    return false;
  }
  final chat = ref.read(activeConversationProvider) as Conversation;
  final next = asTheAccounts(
    chat.copyWith(
      id: newTemporaryChatId(ready!.socket),
      model: asked!.id,
      messages: ref.read(chatMessagesProvider) as List<ChatMessage>,
      updatedAt: DateTime.now(),
    ),
  );
  yes
    .._taken = true
    .._handedTo = next.id;
  ref
      .read(activeConversationInPlaceRemapProvider.notifier)
      .mark(fromId: chat.id, toId: next.id);
  (ref.read(temporaryHermesSessionsProvider) as TemporaryHermesSessions).moved(
    chat.id,
    next.id,
  );
  ref.read(activeConversationProvider.notifier).set(next);
  return true;
}

/// The handover ([takeAgreedEarlierMessages]) for a regenerate that cuts the
/// transcript first: before the cut, and once what [regenerateMessage] refuses
/// for the answer to [question] is known not to.
void takeEarlierMessagesToRegenerate(
  dynamic ref,
  ChatMessage question,
  EarlierMessagesYes? agreed,
  TurnModel turn,
) {
  final model = turnModelNow(ref, agreed, turn);
  final now = earlierMessagesNotSent(ref, model: model);
  if (now == null) return;
  // Hermes answers again only in its own chats: nothing to ask about.
  if (!modelCanRegenerateIn(
    ref.read(activeConversationProvider) as Conversation?,
    model!,
  )) {
    throw const ChatBackendNotReadyException(
      ChatBackendNotReady.modelCannotAnswer,
    );
  }
  if (now._handsOver) {
    _refuseRegeneratingDeviceDocuments(ref, question);
  }
  takeAgreedEarlierMessages(ref, agreed, turn);
}

/// Who a turn to a connection tells the chat, a message or an answer given
/// again alike. From its start the chat is the connection's to answer in; it
/// counts as told to it only once the request [left]. A turn that ends before,
/// however it ends, needs nothing undone for the next to be asked about.
final class _ToldMark {
  _ToldMark(this._ref, this._route, {this.isFirst = false});

  final dynamic _ref;
  final _ResolvedDirectRoute _route;

  /// Whether nothing was said in the chat before the turn: all of it is meant
  /// for the connection, then.
  final bool isFirst;

  final _turn = const Uuid().v4();

  bool _isNew(Conversation chat) =>
      isUnstoredChat(chat) &&
      toldConnectionOf(chat) != connectionTold(_route.profile);

  /// [chat] with a message for the connection in it.
  Conversation on(Conversation chat) => isFirst || !_isNew(chat)
      ? asToldTo(chat, _route.profile)
      : asAskedNext(chat, _route.profile, turn: _turn);

  /// [chat] as the one an answer is given again in: the same one where the
  /// connection has it. The chat's model goes with it, as one that changes owner
  /// shows its own in the picker.
  Conversation onAnswerAgain(Conversation chat) =>
      _isNew(chat) ? on(chat).copyWith(model: _route.model.id) : chat;

  Conversation? get _unsent {
    final open = _ref.read(activeConversationProvider) as Conversation?;
    return open != null && isAskedNext(open, turn: _turn) ? open : null;
  }

  bool _left = false;

  /// Whether the open chat still waits for this turn's request to leave. Of a
  /// turn that left, the chat is not read: its scope can close with the answer.
  bool get isUnsent => !_left && _unsent != null;

  /// The request leaves this device, or proved to have.
  void left() {
    if (_left) return;
    _left = true;
    if (_unsent case final open?) {
      _ref
          .read(activeConversationProvider.notifier)
          .set(asToldTo(open, _route.profile));
    }
  }
}

/// Opens [from] as [to], with its mark ([_ToldMark]), which is part of what
/// owns it: once the run is named under that owner, and with the answer begun in
/// it, as the transcript is read again from the chat. What it gives back undoes
/// that, for a run that ended before anything was sent, as nothing was said
/// either: the mark and the chat's model are what they were, and the model
/// picked stays.
void Function() _showAskedNext(
  dynamic ref, {
  required Conversation from,
  required Conversation to,
}) {
  final ActiveConversationNotifier open = ref.read(
    activeConversationProvider.notifier,
  );
  final IsManualModelSelection pick = ref.read(
    isManualModelSelectionProvider.notifier,
  );
  final picked = pick.pickIn(from) != null;
  void show(Conversation chat) => open.set(
    chat.copyWith(
      messages: ref.read(chatMessagesProvider) as List<ChatMessage>,
    ),
  );
  show(to);
  return () {
    final model = ref.read(selectedModelProvider) as Model?;
    final chat = ref.read(activeConversationProvider) as Conversation;
    show(asToldBefore(chat.copyWith(model: from.model), from));
    ref.read(selectedModelProvider.notifier).set(model);
    if (picked) pick.set(true);
  };
}

List<DirectConnectionProfile> _connectionsHere(dynamic ref) =>
    (ref.read(
      effectiveDirectConnectionProfilesProvider,
    ) as AsyncValue<List<DirectConnectionProfile>>).value ??
    const [];

/// Whether what the composer holds for the chat [previousId] goes along to
/// [nextId]: the open chat is the same one under another id, as when a Hermes
/// answer goes on in another session, or a temporary chat goes on as the
/// account's or, [saved], as a stored one.
bool draftFollowsChat(
  ChatModelRead read, {
  required String previousId,
  required String nextId,
  bool saved = false,
}) {
  final remap = read(activeConversationInPlaceRemapProvider);
  return remap != null &&
      remap.fromId == previousId &&
      remap.toId == nextId &&
      isTemporaryChat(previousId) &&
      (saved || isTemporaryChat(nextId));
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

/// Whether the server refused a request as one for a temporary chat that it doesn't
/// have. It keeps nothing of such a request.
bool _refusesTemporaryChat(Object error) =>
    error is ChatCompletionHttpException &&
    error.statusCode == 404 &&
    error.detail.trim() == TemporaryChatUnavailable.serverDetail;

/// [post]s from [session] for the temporary chat of [owner], and once more where the
/// server refuses it ([_refusesTemporaryChat]).
///
/// It does that not only for a chat it has forgotten, but also where it doesn't know
/// the session: one whose connection was replaced while the request was put together,
/// or that is not signed in there (any more). So the second goes from a session that
/// the server has just taken a sign-in of, and [owner] is the chat's id for it. A chat
/// with no answer yet ([isFirst]) has nothing that the server could have lost: what it
/// lacks, if that is refused too, is the connection.
///
/// [require] throws once the turn is not wanted any more. A Stop of the answer
/// [messageId] between the two holds: nothing more is sent.
Future<ChatCompletionSession> _postInTemporaryChat(
  dynamic ref, {
  required ApiService api,
  required SocketService? socket,
  required OpenWebUiCompletionOwner owner,
  required String? session,
  required String messageId,
  required bool isFirst,
  required void Function() require,
  required Future<ChatCompletionSession> Function(String? session) post,
}) async {
  try {
    return await post(session);
  } catch (error) {
    if (!_refusesTemporaryChat(error)) rethrow;
    // Under way once more, until [post] takes it over with any Stop.
    final sending = api.beginSend(messageId);
    void requireWanted() {
      sending.requireNotStopped();
      require();
    }

    try {
      final String? again;
      try {
        again = await _signedInSocketSessionId(socket);
        requireWanted();
        DebugLogger.log(
          'temporary-chat-refused',
          scope: 'chat/providers',
          data: {'sentAgain': again != null, 'sameSession': again == session},
        );
        if (again == null) rethrow;
        owner.chatId = await _temporaryChatIdForSession(
          ref,
          api: api,
          chatId: owner.chatId,
          sessionId: again,
          unknownToServer: isFirst,
        );
        requireWanted();
      } catch (_) {
        api.endSend(messageId, only: sending);
        rethrow;
      }
      return await post(again);
    } catch (error) {
      if (isFirst && _refusesTemporaryChat(error)) {
        throw const TemporaryChatNeedsConnectionException();
      }
      rethrow;
    }
  }
}

/// The session of [socket] once the server says that it is signed in; null where it
/// doesn't within [_signInAgainLasts]. A connection that gives no answer is gone, and
/// is made anew, once: unless this device is at work for the server on it, which would
/// be lost with one that is only slow.
Future<String?> _signedInSocketSessionId(SocketService? socket) async {
  if (socket == null) return null;
  final spent = clock.stopwatch()..start();
  Duration left() => _signInAgainLasts - spent.elapsed;
  Duration forAnswer(Duration most) => left() < _signInAnswerLeast
      ? _signInAnswerLeast
      : left() < most
      ? left()
      : most;
  final first = await _ensureConnectedSocketSessionId(socket, timeout: left());
  if (first == null) return null;
  final taken = await socket.confirmSignIn(
    timeout: forAnswer(const Duration(seconds: 3)),
  );
  final now = _connectedSocketSessionId(socket);
  if (taken == true && now == first) return first;
  if (taken == false || left() <= Duration.zero) return null;
  if (now == first) {
    if (socket.isAtWorkForServer) return null;
    await socket.connect(force: true);
  }
  final second = await _ensureConnectedSocketSessionId(
    socket,
    timeout: left(),
  );
  if (second == null) return null;
  final takenNow = await socket.confirmSignIn(
    timeout: forAnswer(_signInAgainLasts),
  );
  return takenNow == true && _connectedSocketSessionId(socket) == second
      ? second
      : null;
}

const _signInAgainLasts = Duration(milliseconds: 8400);

/// A connection that is there at the last moment is asked all the same.
const _signInAnswerLeast = Duration(seconds: 1);

/// Whether nothing was answered in a chat with [messages] yet.
bool _hasNoAnswer(Iterable<ChatMessage> messages) => !messages.any(
  (message) =>
      message.role == 'assistant' &&
      message.error == null &&
      message.content.trim().isNotEmpty,
);
