import 'package:conduit_core/database/account_storage_isolation.dart'
    show conversationUsesOpenWebUiStorage;
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/features/direct_connections/models/direct_connection_profile.dart'
    show DirectConnectionProfile;
import 'package:conduit_core/features/direct_connections/services/direct_chat_bridge.dart'
    show kDirectTransport;
import 'package:conduit_core/features/hermes/services/hermes_run_transport.dart'
    show kHermesTransport;
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart'
    show isHermesSessionConversation, kHermesSessionConversationIdPrefix;
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show chatStorageKindOf, isTemporaryChat;

/// Who a chat belongs to, which decides what an account change ends.
enum ChatOwner {
  /// Kept on this device and owned by no account: a Direct chat whose
  /// history stays here, an Apple model's, a Hermes session's.
  device,

  /// Stored in the Open WebUI account's database: its own chats, and a Direct
  /// chat whose history the account keeps.
  openWebUi,

  /// Stored in the LibreChat account's database.
  libreChat,
}

/// The owner of [conversation], or of the chat [chatId] names while its
/// conversation is not known. A chat known by neither is taken as Open
/// WebUI's, as a chat with no annotation always has been.
ChatOwner chatOwnerOf(Conversation? conversation, {String? chatId}) {
  final id = conversation?.id ?? chatId;
  final storage =
      chatStorageKindOf(conversation) ??
      (id == null ? null : ChatStorageIdentity.parse(id).storage);
  if (storage == ChatStorageKind.libreChat) return ChatOwner.libreChat;
  if (storage == ChatStorageKind.openWebUi) return ChatOwner.openWebUi;
  if (storage == ChatStorageKind.directLocal ||
      isHermesSessionConversation(conversation) ||
      (id != null &&
          (id.startsWith(kHermesSessionConversationIdPrefix) ||
              ChatStorageIdentity.parse(id).rawId
                  .startsWith('direct-local:')))) {
    return ChatOwner.device;
  }
  if (conversation == null) return ChatOwner.openWebUi;
  if (conversationUsesOpenWebUiStorage(conversation)) {
    return ChatOwner.openWebUi;
  }
  // Its mark says who answered last; an earlier answer can be the account's.
  return isTemporaryChat(conversation.id) && accountAnsweredIn(conversation)
      ? ChatOwner.openWebUi
      : ChatOwner.device;
}

/// Set on an open temporary chat once an account has answered in it.
const _kAccountAnswered = 'accountAnswered';

/// Whether an account answered in the temporary chat [conversation], in an
/// answer deleted since too ([keepAccountAnswered]).
bool accountAnsweredIn(Conversation conversation) =>
    conversation.metadata[_kAccountAnswered] == true ||
    conversation.messages.any((m) => m.role == 'assistant') &&
        !temporaryChatIsTheDevices(conversation.messages);

/// [next], which takes the place of [previous]. Once an account has answered in
/// a temporary chat, the chat is the account's for good, whichever answers are
/// deleted later: what was asked is still in it, and its settings may be the
/// account's too. Any other chat with a `local:` id, a Hermes session's say, is
/// given back as it is.
Conversation keepAccountAnswered(Conversation previous, Conversation next) =>
    previous.id == next.id &&
        isTemporaryChat(next.id) &&
        chatStorageKindOf(next) == null &&
        next.metadata[_kAccountAnswered] != true &&
        chatOwnerOf(previous) == ChatOwner.openWebUi &&
        accountAnsweredIn(previous)
    ? next.copyWith(metadata: {...next.metadata, _kAccountAnswered: true})
    : next;

/// The temporary chat [conversation] as the account's from here on, whoever
/// answered in it.
Conversation asTheAccounts(Conversation conversation) => conversation.copyWith(
  metadata: {...conversation.metadata, _kAccountAnswered: true}
    ..remove('backend')
    ..remove('directProfileId')
    ..remove(_kToldConnection)
    ..remove(_kToldThroughAccount),
);

const _kToldConnection = 'toldConnection';

const _kKeptByHermes = 'keptByHermes';

const _kToldThroughAccount = 'toldThroughAccount';

/// The connection kept in the account ([connectionTold]) that is asked last in
/// [conversation], besides the account's server; null where the server alone is.
/// It has all of the chat once the request for [turn], the answer's message, has
/// left this device for it ([openWebUiRelayedAnswersProvider]), or at once
/// without one.
({String to, String? turn})? toldThroughAccount(Conversation conversation) =>
    switch (conversation.metadata[_kToldThroughAccount]) {
      {'to': final String to} && final Map mark => (
        to: to,
        turn: mark['turn'] as String?,
      ),
      _ => null,
    };

/// [conversation] with [told] for [toldThroughAccount].
Conversation asToldThroughAccount(
  Conversation conversation,
  ({String to, String? turn})? told,
) => conversation.copyWith(
  metadata: <String, dynamic>{
    for (final MapEntry(:key, :value) in conversation.metadata.entries)
      if (key != _kToldThroughAccount) key: value,
    if (told != null) _kToldThroughAccount: {'to': told.to, 'turn': told.turn},
  },
);

/// Which connection an open temporary chat was last sent to in full, by its id
/// and address, Hermes's included ([hermesTold]); null where that is the
/// account's server, or no one yet. While a turn is being made ready, and once
/// one that never left added its words, it is none ([asAskedNext]).
String? toldConnectionOf(Conversation conversation) {
  final told = conversation.metadata[_kToldConnection];
  return conversation.metadata['backend'] == kDirectTransport ||
          told is String &&
              (told.startsWith(_hermesPrefix) ||
                  told.startsWith(_onItsWayPrefix))
      ? '${told ?? ''}'
      : null;
}

const _hermesPrefix = 'hermes ';

/// The Hermes connection of [identity] as [toldConnectionOf] names it.
String hermesTold(String identity) => '$_hermesPrefix$identity';

/// [conversation], a chat whose turn goes to Hermes as [told] ([hermesTold]):
/// it keeps the turn, whatever of the chat went along. The chat stays whose it
/// is.
Conversation asToldToHermes(Conversation conversation, String told) =>
    conversation.copyWith(
      metadata: <String, dynamic>{
        ...conversation.metadata,
        _kToldConnection: told,
        _kKeptByHermes: {..._keptBy(conversation), told}.toList(),
      }..remove(_kToldThroughAccount),
    );

/// Whether a turn of [conversation] went to Hermes as [told] before.
bool keptByHermes(Conversation conversation, String told) =>
    _keptBy(conversation).contains(told);

Iterable<Object?> _keptBy(Conversation conversation) =>
    conversation.metadata[_kKeptByHermes] as List? ?? const [];

/// [conversation], a chat [profile] was told all of.
Conversation asToldTo(
  Conversation conversation,
  DirectConnectionProfile profile,
) => _askedOf(conversation, profile, connectionTold(profile));

/// [conversation] as one [profile] is asked in next, by the turn [turn], and
/// that it has not been told: no one has all of it.
Conversation asAskedNext(
  Conversation conversation,
  DirectConnectionProfile profile, {
  required String turn,
}) => _askedOf(conversation, profile, _onItsWay(turn));

/// [conversation] as one Hermes is asked in next: as [asAskedNext], but that it
/// stays whose it is.
Conversation asHermesAskedNext(Conversation conversation) =>
    conversation.copyWith(
      metadata: <String, dynamic>{
        ...conversation.metadata,
        _kToldConnection: _onItsWay('hermes'),
      }..remove(_kToldThroughAccount),
    );

/// Whether nothing has been sent of [conversation] since [turn] was marked in
/// it ([asAskedNext]), nor another turn begun.
bool isAskedNext(Conversation conversation, {required String turn}) =>
    toldConnectionOf(conversation) == _onItsWay(turn);

const _onItsWayPrefix = 'on its way ';

String _onItsWay(String turn) => '$_onItsWayPrefix$turn';

Conversation _askedOf(
  Conversation conversation,
  DirectConnectionProfile profile,
  String told,
) => conversation.copyWith(
  metadata: <String, dynamic>{
    ...conversation.metadata,
    'backend': kDirectTransport,
    'directProfileId': profile.id,
    _kToldConnection: told,
  }..remove(_kToldThroughAccount),
);

/// [conversation] with the mark [before] has, or with none as that one: what it
/// was told since never went out.
Conversation asToldBefore(Conversation conversation, Conversation before) {
  const mark = [
    'backend',
    'directProfileId',
    _kToldConnection,
    _kToldThroughAccount,
  ];
  return conversation.copyWith(
    metadata: <String, dynamic>{
      for (final MapEntry(:key, :value) in conversation.metadata.entries)
        if (!mark.contains(key)) key: value,
      for (final key in mark) key: ?before.metadata[key],
    },
  );
}

/// [profile] as [toldConnectionOf] names it.
String connectionTold(DirectConnectionProfile profile) =>
    '${profile.id} ${profile.baseUrl}';

/// [conversation] for what belongs to its owner, as its settings do: a
/// temporary chat of an account's without the mark that a Direct connection
/// answered last.
Conversation asItsOwners(Conversation conversation) =>
    conversation.metadata['backend'] == kDirectTransport &&
        isTemporaryChat(conversation.id) &&
        chatOwnerOf(conversation) == ChatOwner.openWebUi
    ? conversation.copyWith(
        metadata: {...conversation.metadata}..remove('backend'),
      )
    : conversation;

/// Whether the temporary chat [messages] is this device's: every answer in it,
/// and every earlier version kept of one, has the mark this device gives an
/// answer it asks a Direct connection, an Apple model or Hermes for. Any other
/// makes the chat the account's, one with no mark included. So is a chat with
/// no answer yet.
///
/// A model's id proves nothing: a server may name its own as this device does.
/// A doubt costs a temporary chat at sign-out. It never leaves an account's
/// answer readable after it.
bool temporaryChatIsTheDevices(Iterable<ChatMessage> messages) {
  final answers = messages.where((message) => message.role == 'assistant');
  return answers.isNotEmpty &&
      answers.every(
        (answer) =>
            _isTheDevices(answer.metadata?['transport']) &&
            answer.versions.every(
              (version) => _isTheDevices(version.transport),
            ),
      );
}

bool _isTheDevices(Object? transport) =>
    transport == kDirectTransport || transport == kHermesTransport;

/// What changed about the accounts.
enum AccountChange {
  /// The Open WebUI session: a sign-in (the first, or again), a switch to
  /// another account, a sign-out.
  openWebUiSession,

  /// The Open WebUI client for the same session: its address changed, or it
  /// was built again.
  openWebUiClient,

  /// The account in charge of the chats: Open WebUI and LibreChat taking over
  /// from each other, or one LibreChat account from another.
  chatsAccount,
}

/// Whether [change] ends a chat [owner] owns: a chat belongs to the account
/// it is stored in, and a chat stored in none outlives every account change.
/// A new client for the same session ends only what reaches the server
/// through it, so not a chat whose running reply comes from elsewhere
/// ([replyBypassesOpenWebUi]: a Direct, Apple or Hermes reply).
bool accountChangeEndsChat(
  AccountChange change,
  ChatOwner owner, {
  bool replyBypassesOpenWebUi = false,
}) => switch (change) {
  AccountChange.openWebUiSession => owner == ChatOwner.openWebUi,
  AccountChange.openWebUiClient =>
    owner == ChatOwner.openWebUi && !replyBypassesOpenWebUi,
  AccountChange.chatsAccount => owner != ChatOwner.device,
};
