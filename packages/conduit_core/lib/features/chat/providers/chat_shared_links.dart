part of 'chat_providers.dart';

/// A link to a chat on an Open WebUI server: the server's address (with the
/// path it is served under, if any) and the chat's id. The cases are in
/// `test/fixtures/openwebui_chat_link.json`.
@immutable
sealed class ChatLink {
  const ChatLink({required this.server});

  /// The server's origin and base path, without a trailing slash.
  final Uri server;

  /// The id the chat is shown under.
  String get chatId;

  /// The link, as Open WebUI writes it.
  Uri get url;

  /// Whether this link is on the server at [serverUrl]: the same scheme,
  /// host and port, and the server's path.
  bool isOn(String serverUrl) {
    final other = Uri.tryParse(serverUrl.trim());
    return other != null &&
        sameServerOrigin(other, server) &&
        _isUnder(other.pathSegments.where((s) => s.isNotEmpty).join('/'));
  }

  /// Whether [path], a server's own, is the one in this link: [parseChatLink]
  /// drops empty segments (`/apps//webui`).
  bool _isUnder(String path) => server.pathSegments.join('/') == path;
}

/// One of an account's own chats (`https://server/c/{id}`), as the web shows
/// it in its address bar.
final class OwnChatLink extends ChatLink {
  const OwnChatLink({required super.server, required this.chatId});

  @override
  final String chatId;

  @override
  Uri get url => server.replace(path: '${server.path}/c/$chatId');
}

/// A shared chat (`https://server/s/{id}`).
final class SharedChatLink extends ChatLink {
  const SharedChatLink({required super.server, required this.shareId});

  final String shareId;

  /// [kSharedLinkChatIdPrefix] and the share's id.
  @override
  String get chatId => '$kSharedLinkChatIdPrefix$shareId';

  @override
  Uri get url =>
      server.replace(path: '${server.path}/s/${Uri.encodeComponent(shareId)}');

  /// Conduit wrote its links at the origin once, so one with no path is on a
  /// server under one too.
  @override
  bool _isUnder(String path) => server.path.isEmpty || super._isUnder(path);
}

final RegExp _linkedIdPattern = RegExp(r'^[A-Za-z0-9_-]{1,128}$');

/// Whether a server is asked for a chat of [id], one from a link.
bool isLinkedChatId(String id) => _linkedIdPattern.hasMatch(id);

/// The chat [text] links to, or null when it is no such link: an http(s)
/// address whose path ends in `/c/{id}` or `/s/{id}`.
///
/// A path alone names no server. With [onServer], the address of the one [text]
/// comes from ([chatLinkInMessage]), it is on that one; it never holds the path
/// that server is under ([joinServerAddress]).
ChatLink? parseChatLink(String text, {String? onServer}) {
  final link = text.trim();
  final uri = Uri.tryParse(link);
  if (onServer != null &&
      uri != null &&
      !uri.hasScheme &&
      !uri.hasAuthority &&
      uri.path.startsWith('/')) {
    final full = joinServerAddress(onServer, link);
    final alone = uri.pathSegments.where((s) => s.isNotEmpty).length == 2;
    return full == null || !alone ? null : parseChatLink(full);
  }
  if (uri == null ||
      !(uri.scheme == 'https' || uri.scheme == 'http') ||
      uri.host.isEmpty ||
      uri.userInfo.isNotEmpty ||
      link.contains(r'\')) {
    return null;
  }
  final segments = uri.pathSegments.where((s) => s.isNotEmpty).toList();
  if (segments.length < 2) return null;
  final id = segments.removeLast();
  final kind = segments.removeLast();
  if (!isLinkedChatId(id)) return null;
  final server = Uri(
    scheme: uri.scheme,
    host: uri.host.toLowerCase(),
    port: uri.port,
    path: segments.isEmpty ? '' : '/${segments.join('/')}',
  );
  return switch (kind) {
    'c' => OwnChatLink(server: server, chatId: id),
    's' => SharedChatLink(server: server, shareId: id),
    _ => null,
  };
}

/// [parseChatLink] for a link in words the server of the Open WebUI account in
/// charge holds (an answer, a channel, a note): there a path alone is on that
/// server, as the web opens it.
ChatLink? chatLinkInMessage(dynamic ref, String text) {
  if (parseChatLink(text) case final link?) return link;
  if (ref.read(primaryAccountKindProvider) == PrimaryAccountKind.libreChat) {
    return null;
  }
  final server = openWebUiServerInCharge(ref);
  return server == null ? null : parseChatLink(text, onServer: server.url);
}

/// The address of [chat]'s page on the Open WebUI server in charge, or null for
/// one that server has no page for.
String? chatPageAddress(dynamic ref, Conversation? chat) {
  if (chat == null || !isKeptInOpenWebUi(chat) || !isLinkedChatId(chat.id)) {
    return null;
  }
  final server = openWebUiServerInCharge(ref);
  return server == null ? null : joinServerAddress(server.url, '/c/${chat.id}');
}

/// [parseChatLink] for a shared chat's link alone.
SharedChatLink? parseSharedChatLink(String text) =>
    switch (parseChatLink(text)) {
      final SharedChatLink link => link,
      _ => null,
    };

/// Which of the user's accounts is on a link's server ([chatLinkAccount]).
enum SharedLinkAccountKind {
  /// The Open WebUI account in charge: the link is read through it.
  inCharge,

  /// Another saved Open WebUI account ([SharedLinkAccount.accountId]).
  other,

  /// None: nothing is fetched from that server.
  none,
}

typedef SharedLinkAccount = ({SharedLinkAccountKind kind, String? accountId});

/// Which saved Open WebUI account is on [link]'s server: by any of the
/// addresses saved for it, so a link written with its public address is
/// the server in use over its local one too. Asks no server anything.
Future<SharedLinkAccount> chatLinkAccount(dynamic ref, ChatLink link) async {
  if (ref.read(primaryAccountKindProvider) != PrimaryAccountKind.libreChat) {
    // Chat is ready before the server is read again after a sign-in, and
    // until then there is no client: the account would not seem in charge.
    try {
      await ref.read(activeServerProvider.future);
    } catch (_) {
      // Unread, it leaves no client either.
    }
  }
  final entries = await ref.read(
    openWebUiAccountsProvider.future,
  ) as List<OpenWebUiAccountEntry>;
  bool on(OpenWebUiAccountEntry entry) =>
      entry.server.endpoints.any((endpoint) => link.isOn(endpoint.url));
  final openWebUiInCharge =
      ref.read(primaryAccountKindProvider) != PrimaryAccountKind.libreChat &&
      ref.read(apiServiceProvider) != null;
  if (openWebUiInCharge && entries.any((e) => e.isActive && on(e))) {
    return (kind: SharedLinkAccountKind.inCharge, accountId: null);
  }
  // With LibreChat in charge, Open WebUI's last account is another one too.
  final others = entries
      .where((e) => !(openWebUiInCharge && e.isActive) && on(e))
      .toList();
  final other =
      others.where((e) => e.hasSession).firstOrNull ?? others.firstOrNull;
  if (other != null) {
    return (kind: SharedLinkAccountKind.other, accountId: other.id);
  }
  return (kind: SharedLinkAccountKind.none, accountId: null);
}

/// Why the server did not show a linked chat ([sharedChatRefusal]).
enum SharedChatRefusal {
  /// Deleted, or not open to the account: one answer for both, as it
  /// says no more to the reader.
  unavailable,

  /// The account's session has ended, so the server took it for a stranger.
  signedOut,
}

/// Why [error] refused a linked chat, or null when it is no refusal (offline,
/// the server failed).
///
/// Open WebUI answers 401 for all of them and tells them apart in words, the
/// same from 0.11 to 0.14.3 (`routers/chats.py`, `ERROR_MESSAGES`): "Your
/// session has expired…" to a stranger, "You do not have permission…" and
/// "We could not find…" to an account. Only the first is acted on; any other
/// words, or none, read as unavailable. For a share that is gone the server
/// says "could not find" to a stranger too: [readSharedChatLink] asks which
/// of the two its reader is.
SharedChatRefusal? sharedChatRefusal(DioException error) =>
    switch (error.response?.statusCode) {
      401 when ApiAuthInterceptor.refusesTheToken(error.response) =>
        SharedChatRefusal.signedOut,
      401 || 403 || 404 => SharedChatRefusal.unavailable,
      _ => null,
    };

/// Conversation metadata: the name of a shared chat's owner, where its
/// messages carry it (Open WebUI 0.12 and later).
const String _kSharedLinkOwnerKey = 'openwebui_shared_link_owner';

/// The name of who shared [conversation], opened from its link, or null.
String? sharedLinkOwnerName(Conversation? conversation) {
  final name = conversation?.metadata[_kSharedLinkOwnerKey];
  return name is String && name.isNotEmpty ? name : null;
}

/// The name on one of the owner's own questions in [raw].
String? _ownerNameIn(Map<String, dynamic> raw) {
  final owner = raw['user_id'];
  if (owner is! String) return null;
  for (final message in storedMessagesById(raw).values) {
    final author = message['user'];
    if (author is Map && author['id'] == owner) {
      final name = author['name'];
      if (name is String && name.trim().isNotEmpty) return name.trim();
    }
  }
  return null;
}

/// A shared chat read through the account in charge
/// ([readSharedChatLink]).
@immutable
final class SharedChatRead {
  const SharedChatRead.shared(
    this.conversation, {
    this.storedWords = const <String, String?>{},
  }) : ownChatId = null;
  const SharedChatRead.own(String this.ownChatId)
    : conversation = null,
      storedWords = const <String, String?>{};

  /// The shared chat, under [SharedChatLink.chatId], to show read-only.
  final Conversation? conversation;

  /// Each message's words as the share stores them, by id, as an edit or
  /// Save as Note reads a stored chat's ([editableAnswerText]): never as a
  /// window draws them. Null for an answer split around tool calls.
  final Map<String, String?> storedWords;

  /// The account's own chat, which the share continues and the account may
  /// write in: opened as any of its chats, as Open WebUI's page opens it.
  final String? ownChatId;
}

/// Reads [link]'s shared chat through the Open WebUI account in charge,
/// whose server it must be on ([chatLinkAccount]): nothing is fetched
/// from any other. Failures are rethrown ([sharedChatRefusal]).
Future<SharedChatRead> readSharedChatLink(
  dynamic ref,
  SharedChatLink link,
) async {
  final account = await chatLinkAccount(ref, link);
  final ApiService? api = ref.read(apiServiceProvider);
  if (api == null || account.kind != SharedLinkAccountKind.inCharge) {
    throw StateError('That link is not on the server in use.');
  }
  final session = api.captureAuthSnapshot();
  final Map<String, dynamic> raw;
  try {
    raw = await api.getSharedChatRaw(link.shareId, authSnapshot: session);
  } on DioException catch (error) {
    if (error.response?.statusCode == 401 &&
        sharedChatRefusal(error) == SharedChatRefusal.unavailable) {
      await _throwIfSignedOut(api, session);
    }
    rethrow;
  }
  final id = raw['id'];
  if (raw['write_access'] == true && id is String && id != link.shareId) {
    return SharedChatRead.own(id);
  }
  final parsed = parseFullConversationModel(raw);
  final owner = _ownerNameIn(raw);
  return SharedChatRead.shared(
    storedWords: _sharedStoredWords(raw),
    parsed.copyWith(
      id: link.chatId,
      // Shown as it was shared, never as a chat of the account's: no folder,
      // no pin, nothing archived.
      folderId: null,
      pinned: false,
      archived: false,
      metadata: {...parsed.metadata, _kSharedLinkOwnerKey: ?owner},
      messages: [
        for (final message in parsed.messages)
          message.copyWith(isStreaming: false),
      ],
    ),
  );
}

/// Throws the server's refusal of [session], if it refuses it: asked for what
/// only a session that counts gets. No other failure says anything of it.
Future<void> _throwIfSignedOut(ApiService api, ApiAuthSnapshot session) async {
  try {
    await api
        .getPinnedChatListRaw(authSnapshot: session)
        .timeout(const Duration(seconds: 5));
  } on DioException catch (error) {
    if (sharedChatRefusal(error) == SharedChatRefusal.signedOut) rethrow;
  } catch (_) {}
}

/// Clone Chat on a shared chat: a copy in the account's own chats on the
/// server, stored here; answers with the copy's id. Needs `chat.import`, as
/// Open WebUI's page offers it. Throws [ChatBranchException] as a fork does.
Future<String> cloneSharedChatOnServer(dynamic ref, String shareId) async {
  final token = captureChatMutationOwner(ref, null);
  final database = token.openWebUiDatabase;
  final api = token.openWebUiApi;
  if (database == null ||
      api is! ApiService ||
      ref.read(reviewerModeProvider) == true) {
    throw const ChatBranchException(ChatBranchFailure.unavailable);
  }
  if (ref.read(isOnlineProvider) == false) {
    throw const ChatBranchException(ChatBranchFailure.offline);
  }
  if (!await allowedNow(ref.read, openWebUiChatImportAllowedProvider)) {
    throw const ChatBranchException(ChatBranchFailure.forkForbidden);
  }
  if (!_branchMutationContextIsCurrent(ref, token)) {
    throw const ChatBranchException(ChatBranchFailure.ownerChanged);
  }
  final outcome = await _chatBranchServiceFor(ref, token, database).cloneShared(
    shareId: shareId,
    request: (id) =>
        api.cloneSharedChatRaw(id, authSnapshot: token.openWebUiAuthSnapshot),
  );
  return outcome.chatId;
}

/// [SharedChatRead.storedWords] from a share's raw chat, each message under
/// the id the parser gives it ([storedMessagesById]).
Map<String, String?> _sharedStoredWords(Map<String, dynamic> raw) => {
  for (final MapEntry(key: id, value: message) in storedMessagesById(
    raw,
  ).entries)
    id: message['role'] == 'assistant'
        ? editableAnswerText(message)
        : (message['content'] is String ? message['content'] as String : null),
};
