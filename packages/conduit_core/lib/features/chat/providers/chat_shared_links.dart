part of 'chat_providers.dart';

/// The id prefix of a shared chat opened from its link: never one of the
/// account's chats, never stored, never sent to.
const String kSharedLinkChatIdPrefix = 'shared:';

/// Whether [chatId] is a shared chat opened from its link.
bool isSharedLinkChatId(String? chatId) =>
    chatId != null && chatId.startsWith(kSharedLinkChatIdPrefix);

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
  /// host and port, and the server's path (Conduit writes its links at the
  /// origin, so a link with no path is on a server under one too).
  bool isOn(String serverUrl) {
    final other = Uri.tryParse(serverUrl.trim());
    if (other == null || !other.hasScheme || other.host.isEmpty) return false;
    if (other.scheme.toLowerCase() != server.scheme ||
        other.host.toLowerCase() != server.host ||
        other.port != server.port) {
      return false;
    }
    final base = other.path.replaceFirst(RegExp(r'/+$'), '');
    return server.path.isEmpty || server.path == base;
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
  final others = entries.where((e) => !e.isActive && on(e)).toList();
  final other =
      others.where((e) => e.hasSession).firstOrNull ?? others.firstOrNull;
  if (other != null) {
    return (kind: SharedLinkAccountKind.other, accountId: other.id);
  }
  return (kind: SharedLinkAccountKind.none, accountId: null);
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
/// from any other. Failures are rethrown (a 401: no such share, or one the
/// account may not read).
Future<SharedChatRead> readSharedChatLink(
  dynamic ref,
  SharedChatLink link,
) async {
  final ApiService? api = ref.read(apiServiceProvider);
  final account = await sharedChatLinkAccount(ref, link);
  if (api == null ||
      account.kind != SharedLinkAccountKind.inCharge ||
      !identical(api, ref.read(apiServiceProvider))) {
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
  return SharedChatRead.shared(
    storedWords: _sharedStoredWords(raw),
    parsed.copyWith(
      id: link.chatId,
      // Shown as it was shared, never as a chat of the account's: no folder,
      // no pin, nothing archived.
      folderId: null,
      pinned: false,
      archived: false,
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

/// [SharedChatRead.storedWords] from a share's raw chat, read as the
/// parser reads it: its history's messages, or the flat list only when the
/// chat has no history at all, its entries named as the parser names them
/// ([ChatBlobMapper.listEntryIds]).
Map<String, String?> _sharedStoredWords(Map<String, dynamic> raw) {
  String? words(Object? message) => message is! Map
      ? null
      : message['role'] == 'assistant'
      ? editableAnswerText(Map<String, dynamic>.from(message))
      : (message['content'] is String ? message['content'] as String : null);
  final chat = raw['chat'];
  final history = chat is Map ? chat['history'] : null;
  if (history != null) {
    final kept = history is Map ? history['messages'] : null;
    return <String, String?>{
      if (kept is Map)
        for (final message in kept.values)
          if (message is Map && message['id'] is String)
            message['id'] as String: words(message),
    };
  }
  final list = chat is Map && chat['messages'] is List
      ? chat['messages'] as List
      : const <Object?>[];
  final ids = ChatBlobMapper.listEntryIds((raw['id'] ?? '').toString(), list);
  return <String, String?>{
    for (final (index, entry) in list.indexed) ?ids[index]: words(entry),
  };
}
