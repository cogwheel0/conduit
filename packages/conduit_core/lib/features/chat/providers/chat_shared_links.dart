part of 'chat_providers.dart';

/// A shared chat's link (`https://server/s/{id}`), as Open WebUI makes it:
/// the server's address (with the path it is served under, if any) and the
/// share's id.
@immutable
final class SharedChatLink {
  const SharedChatLink({required this.server, required this.shareId});

  /// The server's origin and base path, without a trailing slash.
  final Uri server;
  final String shareId;

  /// The id the shared chat is shown under ([kSharedLinkChatIdPrefix]).
  String get chatId => '$kSharedLinkChatIdPrefix$shareId';

  /// The link, as Open WebUI writes it.
  Uri get url =>
      server.replace(path: '${server.path}/s/${Uri.encodeComponent(shareId)}');

  /// Whether this link is on the server at [serverUrl]: the same scheme,
  /// host and port, and the server's path (Conduit wrote its links at the
  /// origin once, so a link with no path is on a server under one too).
  bool isOn(String serverUrl) {
    final other = Uri.tryParse(serverUrl.trim());
    if (other == null || !other.hasScheme || other.host.isEmpty) return false;
    if (other.scheme.toLowerCase() != server.scheme ||
        other.host.toLowerCase() != server.host ||
        other.port != server.port) {
      return false;
    }
    // [parseSharedChatLink] drops empty segments (`/apps//webui`).
    final base = other.pathSegments.where((s) => s.isNotEmpty).join('/');
    return server.path.isEmpty || server.pathSegments.join('/') == base;
  }
}

final RegExp _shareIdPattern = RegExp(r'^[A-Za-z0-9_-]{1,128}$');

/// The shared chat [text] links to, or null when it is not such a link: an
/// http(s) address whose path ends in `/s/{id}`.
SharedChatLink? parseSharedChatLink(String text) {
  final uri = Uri.tryParse(text.trim());
  if (uri == null ||
      !(uri.scheme == 'https' || uri.scheme == 'http') ||
      uri.host.isEmpty ||
      uri.userInfo.isNotEmpty) {
    return null;
  }
  final segments = uri.pathSegments.where((s) => s.isNotEmpty).toList();
  if (segments.length < 2 || segments[segments.length - 2] != 's') {
    return null;
  }
  final shareId = segments.last;
  if (!_shareIdPattern.hasMatch(shareId)) return null;
  final base = segments.sublist(0, segments.length - 2);
  return SharedChatLink(
    server: Uri(
      scheme: uri.scheme,
      host: uri.host.toLowerCase(),
      port: uri.port,
      path: base.isEmpty ? '' : '/${base.join('/')}',
    ),
    shareId: shareId,
  );
}

/// Which of the user's accounts is on a shared link's server
/// ([sharedChatLinkAccount]).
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
Future<SharedLinkAccount> sharedChatLinkAccount(
  dynamic ref,
  SharedChatLink link,
) async {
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

/// Why the server did not show a shared chat ([sharedChatRefusal]).
enum SharedChatRefusal {
  /// Deleted, or not shared with the account: one answer for both, as it
  /// says no more to the reader.
  unavailable,

  /// The account's session has ended, so the server took it for a stranger.
  signedOut,
}

/// Why [error] refused a shared chat, or null when it is no refusal (offline,
/// the server failed).
///
/// Open WebUI answers 401 for all of them and tells them apart in words, the
/// same from 0.11 to 0.14.3 (`routers/chats.py`, `ERROR_MESSAGES`): "Your
/// session has expired…" to a stranger, "You do not have permission…" and
/// "We could not find…" to an account. Only the first is acted on; any other
/// words, or none, read as unavailable. For a share that is gone the server
/// says "could not find" to a stranger too.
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
/// whose server it must be on ([sharedChatLinkAccount]): nothing is fetched
/// from any other. Failures are rethrown ([sharedChatRefusal]).
Future<SharedChatRead> readSharedChatLink(
  dynamic ref,
  SharedChatLink link,
) async {
  final account = await sharedChatLinkAccount(ref, link);
  final ApiService? api = ref.read(apiServiceProvider);
  if (api == null || account.kind != SharedLinkAccountKind.inCharge) {
    throw StateError('That link is not on the server in use.');
  }
  final raw = await api.getSharedChatRaw(
    link.shareId,
    authSnapshot: api.captureAuthSnapshot(),
  );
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
  if (await ref.read(openWebUiChatImportAllowedProvider.future) != true) {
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
