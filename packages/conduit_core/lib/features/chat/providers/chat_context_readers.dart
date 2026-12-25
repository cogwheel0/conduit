part of 'chat_providers.dart';

/// Whether [ref] is a widget's handle on providers: flutter_riverpod's
/// `WidgetRef`.
///
/// The core can name neither type, so it recognises one as the provider
/// reader that is not a [Ref] or a [ProviderContainer], and reaches the
/// members both share (`listenManual`, `context`) dynamically.
bool _isWidgetRef(Object? ref) =>
    ref != null && ref is! Ref && ref is! ProviderContainer;

AppDatabase? _readAppDatabaseOrNull(dynamic ref) {
  try {
    return ref.read(appDatabaseProvider);
  } catch (_) {
    return null;
  }
}

Object? _readApiServiceOrNull(dynamic ref) {
  try {
    return ref.read(apiServiceProvider);
  } catch (_) {
    return null;
  }
}

Object? _readChatDraft(dynamic ref) {
  try {
    return (ref.read(
      chatPicksSessionProvider.notifier,
    ) as ChatPicksSession).conversation;
  } catch (_) {
    return null;
  }
}

Object? _readOpenWebUiAuthSessionEpoch(dynamic ref) {
  try {
    return ref.read(openWebUiAuthSessionEpochProvider);
  } catch (_) {
    return null;
  }
}

/// Whose Open WebUI chats are on the page: the user, and the account the
/// client in use sends to.
typedef _OpenWebUiOwner = ({String? user, String? account});

/// Between two clients there is none: the account is still that of [last],
/// until a client says otherwise.
_OpenWebUiOwner _readOpenWebUiOwner(dynamic ref, _OpenWebUiOwner last) {
  String? user;
  try {
    user = (ref.read(currentUserProvider2) as User?)?.id;
  } catch (_) {}
  final api = _readApiServiceOrNull(ref);
  return (
    user: user,
    account: api is ApiService ? api.serverConfig.id : last.account,
  );
}

SocketService? _readSocketServiceOrNull(dynamic ref) {
  try {
    return ref.read(socketServiceProvider) as SocketService?;
  } catch (_) {
    return null;
  }
}

SocketService? _readOpenWebUiSocketForApi(dynamic ref, Object? api) =>
    _openWebUiSocketForApi(_readSocketServiceOrNull(ref), api);

SocketService? _openWebUiSocketForApi(SocketService? socket, Object? api) {
  if (socket == null || api is! ApiService) return null;
  return socket.serverConfig.id == api.serverConfig.id ? socket : null;
}

typedef _OpenWebUiContext = ({
  AppDatabase? database,
  Object? api,
  SocketService? socket,
  Object? authSessionEpoch,
});

/// What an open Open WebUI chat goes by, followed together: a listener hears
/// once all of it is new, and needs none of it read (see [afterRefresh]).
final _openWebUiContextProvider = Provider<_OpenWebUiContext>((ref) {
  T? orNull<T>(ProviderListenable<T?> provider) {
    try {
      return ref.watch(provider);
    } catch (_) {
      return null;
    }
  }

  return (
    database: orNull(appDatabaseProvider),
    api: orNull(apiServiceProvider),
    socket: orNull(socketServiceProvider),
    authSessionEpoch: orNull(openWebUiAuthSessionEpochProvider),
  );
});

bool _openWebUiContextTupleIsCoherent(
  dynamic ref, {
  required AppDatabase? database,
  required Object? api,
  SocketService? socket,
}) {
  // Reviewer mode and narrow provider tests deliberately omit the API/socket.
  // Object identity still scopes those contexts; only reject a tuple when two
  // available production identities positively disagree.
  if (api == null) return socket == null;
  if (api is! ApiService) return false;
  final serverId = api.serverConfig.id;
  if (socket != null && socket.serverConfig.id != serverId) return false;

  if (database != null) {
    try {
      final manager = ref.read(databaseManagerProvider) as DatabaseManager;
      final databaseServerId = manager.serverIdForDatabase(database);
      if (databaseServerId != null && databaseServerId != serverId) {
        return false;
      }
    } catch (_) {}
  }

  try {
    final activeServer = ref.read(activeServerProvider);
    if (activeServer is AsyncData<ServerConfig?>) {
      final activeServerId = activeServer.value?.id;
      if (activeServerId != null && activeServerId != serverId) return false;
    }
  } catch (_) {}
  return true;
}

bool _conversationUsesOpenWebUiContext(Conversation? conversation) {
  if (conversation == null || isSharedLinkChatId(conversation.id)) return false;
  final storage = chatStorageKindOf(conversation);
  // Explicit storage provenance is authoritative. The conversation-level
  // backend marker describes the transport used by a turn and may legitimately
  // be direct/Hermes inside an OpenWebUI-owned chat.
  if (storage == ChatStorageKind.openWebUi) return true;
  if (storage == ChatStorageKind.directLocal ||
      storage == ChatStorageKind.libreChat) {
    return false;
  }
  final backend = conversation.metadata['backend'];
  return backend != kDirectTransport &&
      !isNativeHermesConversation(conversation);
}

/// Whether chat content is owned by the account-scoped OpenWebUI database.
///
/// Transport and storage are independent: a direct/Hermes response can live in
/// OpenWebUI storage and must disappear at account isolation, while an app-owned
/// direct-local/runtime chat remains visible during OpenWebUI sign-out.
/// True while the active conversation belongs to another user (reached
/// through a shared folder). Every mutating affordance hides behind this.
final activeConversationReadOnlyProvider = Provider<bool>((ref) {
  return isReadOnlySharedConversation(
    ref.watch(activeConversationProvider),
    ref.watch(currentUserProvider2.select((user) => user?.id)),
  );
});
