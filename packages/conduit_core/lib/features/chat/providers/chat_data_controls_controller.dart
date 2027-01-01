part of 'chat_providers.dart';

/// Whether Settings offers the Chat data controls page: the Advanced
/// disclosure is on and an Open WebUI account is signed in. Flutter Settings and
/// the native iOS sheet both read this, so they cannot disagree about when the
/// entry exists. Turning Advanced off hides the entry only; a chat's own Export
/// and everything stored stay available.
final chatDataControlsEntryVisibleProvider = Provider<bool>((ref) {
  if (!ref.watch(
    appSettingsProvider.select((s) => s.advancedFeaturesEnabled),
  )) {
    return false;
  }
  return ref.watch(openWebUiAccountAvailableProvider) &&
      ref.watch(currentUserProvider2) != null;
});

/// Whether the signed-in account may use [action] (`import`, `export` or
/// `delete`) on its chats, following Open WebUI's `canManageChats`: an admin
/// always may, and anyone else may unless `chat.<action>` is explicitly off.
/// For what is about to be done: it waits for a read under way. Where that
/// fails, what the server said last counts, and nothing is off while it said
/// nothing. An answer for an earlier account or session is denied.
final openWebUiChatActionAllowedProvider = FutureProvider.family<bool, String>((
  ref,
  action,
) async {
  final api = ref.watch(apiServiceProvider);
  final user = ref.watch(currentUserProvider2);
  final epoch = ref.watch(openWebUiAuthSessionEpochProvider);
  if (api == null || user == null) return false;
  if (user.role == 'admin') return true;
  try {
    await ref.watch(userPermissionsProvider.future);
  } catch (_) {
    // Logged where it was read.
  }
  return ref.mounted &&
      identical(api, ref.read(apiServiceProvider)) &&
      identical(epoch, ref.read(openWebUiAuthSessionEpochProvider)) &&
      user.id == ref.read(currentUserProvider2)?.id &&
      openWebUiAccountMay(ref.read, action);
});

/// What [allowed] says for something the user asks for now: a no by an answer
/// that is no longer fresh, or that failed to be read again, is asked for once
/// more before it is told.
Future<bool> allowedNow(
  FeatureAvailabilityReader read,
  FutureProvider<bool> allowed,
) async {
  if (await read(allowed.future)) return true;
  await read(userPermissionsRereadsProvider).mayHaveChanged();
  return read(allowed.future);
}

/// [openWebUiChatActionAllowedProvider] for a menu, which waits for nothing.
final openWebUiChatActionOfferedProvider = Provider.family<bool, String>(
  (ref, action) =>
      ref.watch(apiServiceProvider) != null &&
      ref.watch(currentUserProvider2) != null &&
      openWebUiAccountMay(ref.watch, action),
);

/// Whether the open chat offers Export: a durable chat of the signed-in Open
/// WebUI account (not Direct, Hermes, on-device, temporary, or opened from a
/// share's link), and an account that may export. Independent of Advanced: exporting the chat you are reading
/// is an everyday action.
final chatExportAvailableProvider = Provider<bool>((ref) {
  if (ref.watch(apiServiceProvider) == null) return false;
  final conversation = ref.watch(activeConversationProvider);
  if (conversation == null ||
      isChatIdOnlyHere(conversation.id) ||
      chatMutationOwnerScopeForConversation(conversation) !=
          openWebUiChatMutationOwnerScope(conversation.id)) {
    return false;
  }
  return ref.watch(openWebUiChatActionOfferedProvider('export'));
});

/// What the open chat can be saved as.
enum ChatExportOffer {
  /// Nothing, and Export is not offered: no chat, a temporary one or a
  /// share's link, which are kept nowhere, or an account that may not.
  none,

  /// Open WebUI's: a backup, or a readable file.
  openWebUi,

  /// A readable file: a Direct or Apple model's chat, kept on this device,
  /// or a LibreChat one. A backup is a file for Open WebUI.
  readable,

  /// The file Hermes's Desktop Gateway makes of the session.
  hermesBackup,

  /// None from this Hermes server, which is said: only a gateway makes one.
  hermesNone,
}

/// The open chat's [ChatExportOffer].
final chatExportOfferProvider = Provider<ChatExportOffer>((ref) {
  if (ref.watch(chatExportAvailableProvider)) return ChatExportOffer.openWebUi;
  final conversation = ref.watch(activeConversationProvider);
  if (hasReadableExport(conversation)) return ChatExportOffer.readable;
  final session = isNativeHermesConversation(conversation)
      ? conversation!.metadata['hermesSessionId']?.toString() ?? ''
      : '';
  if (session.isEmpty) return ChatExportOffer.none;
  return switch (ref.watch(hermesApiServiceProvider)) {
    null => ChatExportOffer.none,
    HermesDesktopApiService() => ChatExportOffer.hermesBackup,
    _ => ChatExportOffer.hermesNone,
  };
});

/// Whether [conversation] is saved as a readable file from its stored copy
/// ([exportReadableChat]).
bool hasReadableExport(Conversation? conversation) =>
    isDirectLocalConversation(conversation) ||
    isLibreChatConversation(conversation);

/// The account a data-controls surface was opened for.
///
/// The notifiers outlive account switches and the [ApiService] can stay the
/// same across them, so nothing held by a surface says whose chats a later
/// Export, Restore or Delete would touch. Capture this synchronously when the
/// surface opens, before any await, and run every operation against it.
@immutable
final class ChatDataControlsOwner {
  const ChatDataControlsOwner._({
    required this.api,
    required this.auth,
    required this.database,
    required this.accountId,
    required this.accountName,
    required this.authSessionEpoch,
  });

  final ApiService api;
  final ApiAuthSnapshot auth;
  final AppDatabase database;

  /// The signed-in account's server user id.
  final String? accountId;

  /// What the user sees as the target, with the server the account list
  /// names for [api]'s account.
  final String accountName;
  final Object? authSessionEpoch;
}

/// The signed-in Open WebUI account, or null when there is none to own chats.
ChatDataControlsOwner? captureChatDataControlsOwner(dynamic ref) {
  if (ref.read(openWebUiAccountAvailableProvider) != true) return null;
  final api = _readApiServiceOrNull(ref);
  final database = _readAppDatabaseOrNull(ref);
  final user = ref.read(currentUserProvider2) as User?;
  if (api is! ApiService || database == null || user == null) return null;
  if (!_openWebUiContextTupleIsCoherent(ref, database: database, api: api)) {
    return null;
  }
  final name = user.name?.trim() ?? '';
  final account = name.isNotEmpty
      ? name
      : (user.email.trim().isNotEmpty ? user.email.trim() : user.username);
  return ChatDataControlsOwner._(
    api: api,
    auth: api.captureAuthSnapshot(),
    database: database,
    accountId: user.id.trim().isEmpty ? null : user.id.trim(),
    accountName: account,
    authSessionEpoch: _readOpenWebUiAuthSessionEpoch(ref),
  );
}

bool chatDataControlsOwnerIsCurrent(dynamic ref, ChatDataControlsOwner owner) {
  final user = ref.read(currentUserProvider2) as User?;
  return ref.read(openWebUiAccountAvailableProvider) == true &&
      _openWebUiContextTupleIsCoherent(
        ref,
        database: owner.database,
        api: owner.api,
      ) &&
      identical(_readAppDatabaseOrNull(ref), owner.database) &&
      identical(_readApiServiceOrNull(ref), owner.api) &&
      identical(_readOpenWebUiAuthSessionEpoch(ref), owner.authSessionEpoch) &&
      user != null &&
      user.id.trim() == (owner.accountId ?? '');
}

ChatDataControlsService _chatDataControlsServiceFor(
  dynamic ref, {
  required AppDatabase database,
  required ApiService api,
  required ApiAuthSnapshot auth,
  required String? accountId,
  required bool Function() ownerIsCurrent,
}) {
  final workerManager = ref.read(workerManagerProvider) as WorkerManager;
  return ChatDataControlsService(
    database: database,
    locks: ref.read(chatLocksProvider) as ConversationLocks,
    api: ApiChatDataControls(api, auth),
    accountId: accountId,
    ownerIsCurrent: ownerIsCurrent,
    activeChatIds: () => ref.read(activeChatIdsProvider) as Set<String>,
    nowEpochSeconds: () => ref.read(syncClockProvider).nowEpochSeconds() as int,
    decodeOffload: (json) => workerManager.schedule<String, Object?>(
      decodeChatBackupJsonWorker,
      json,
      debugLabel: 'chat.backupDecode',
    ),
    rowsParseOffload: (response) => workerManager.schedule(
      parsePulledChatWorker,
      response,
      debugLabel: 'chat.dataControlsRows',
    ),
    graphOffload: (envelope) => workerManager.schedule(
      parseChatBranchGraphWorker,
      envelope,
      debugLabel: 'chat.dataControlsGraph',
    ),
    conversationOffload: (envelope) => workerManager.schedule(
      parseFullConversationModelWorker,
      envelope,
      debugLabel: 'chat.dataControlsTranscript',
    ),
  );
}

/// The service for [owner]'s library operations.
ChatDataControlsService chatDataControlsServiceForOwner(
  dynamic ref,
  ChatDataControlsOwner owner, {
  bool Function()? stillCurrent,
}) => _chatDataControlsServiceFor(
  ref,
  database: owner.database,
  api: owner.api,
  auth: owner.auth,
  accountId: owner.accountId,
  ownerIsCurrent: () =>
      (stillCurrent?.call() ?? true) &&
      chatDataControlsOwnerIsCurrent(ref, owner),
);

/// Top-level so a worker isolate can run it.
Object? decodeChatBackupJsonWorker(String json) => jsonDecode(json);

/// Validates [bytes] as a chat export off the UI isolate when it is large.
Future<ChatImportPreview> prepareChatImportFile(dynamic ref, Uint8List bytes) {
  if (bytes.lengthInBytes < 256 * 1024) {
    return Future<ChatImportPreview>.sync(() => prepareChatImport(bytes));
  }
  return (ref.read(workerManagerProvider) as WorkerManager)
      .schedule<Uint8List, ChatImportPreview>(
        prepareChatImport,
        bytes,
        debugLabel: 'chat.importPrepare',
      );
}

/// Sends what the device still holds for [owner] and reads what the server
/// has, so a backup taken right after counts as much as it can. Settings' Sync
/// Now, on the phones and the Mac: what the account may use is read again, too.
Future<void> syncChatDataControlsOwner(
  ProviderContainer ref,
  ChatDataControlsOwner owner, {
  bool Function()? stillCurrent,
}) async {
  bool current() =>
      (stillCurrent?.call() ?? true) &&
      chatDataControlsOwnerIsCurrent(ref, owner);
  if (!current()) {
    throw const ChatDataControlsException(ChatDataControlsFailure.ownerChanged);
  }
  readOffersAgain(ref);
  final engine = ref.read(syncEngineProvider.notifier);
  await engine.drainNowForDatabase(owner.database);
  if (!current()) {
    throw const ChatDataControlsException(ChatDataControlsFailure.ownerChanged);
  }
  await engine.requestPull(reason: 'data-controls');
  if (!current()) {
    throw const ChatDataControlsException(ChatDataControlsFailure.ownerChanged);
  }
}

/// Exports one Open WebUI chat: its complete stored graph as the upstream JSON.
///
/// Bound to the database and credentials captured with [owner] (or captured
/// now); a server, account or session change at any point throws
/// [ChatBranchException] without delivering anything.
Future<ChatExport> exportOpenWebUiChat(
  dynamic ref, {
  required Conversation conversation,
  ChatMutationOwnerToken? owner,
}) => _exportOpenWebUiChat(ref, conversation, owner, (service, id) {
  return service.exportChat(id);
});

/// Like [exportOpenWebUiChat], as a Markdown transcript of the active branch.
Future<String> exportOpenWebUiChatTranscript(
  dynamic ref, {
  required Conversation conversation,
  ChatMutationOwnerToken? owner,
  bool thinking = true,
}) => _exportOpenWebUiChat(ref, conversation, owner, (service, id) {
  return service.exportChatTranscript(id, thinking: thinking);
});

/// [conversation] as a person reads it ([writeChatTranscript]), from its
/// complete stored copy: a chat [hasReadableExport] names. Throws
/// [ChatBranchException] without one, and once the account it is kept for
/// is no longer the one in use.
Future<String> exportReadableChat(
  dynamic ref, {
  required Conversation conversation,
  bool thinking = true,
}) async {
  final requireOwner = captureChatExportOwner(ref, conversation);
  final stored = hasReadableExport(conversation)
      ? await readStoredConversation(
          ref,
          ChatStorageIdentity(
            rawId: conversation.id,
            storage: chatStorageKindOf(conversation),
          ).scopedId,
        )
      : null;
  requireOwner();
  if (stored == null) {
    throw const ChatBranchException(ChatBranchFailure.unavailable);
  }
  final models = (ref.read(modelsProvider) as AsyncValue<List<Model>>).value;
  final lookup = chatModelLookup(
    models,
    directModelRegistry:
        ref.read(directModelRegistryProvider) as DirectModelRegistry,
  );
  return writeChatTranscript(
    title: stored.title,
    messages: stored.messages,
    thinking: thinking,
    libreChat: isLibreChatConversation(conversation),
    modelName: (model, storedName) {
      // One no longer listed goes by its provider's name for it, never by the
      // id made here.
      final id = lookup?[model] == null
          ? DirectModelId.decode(model ?? '')?.remoteModelId ?? model
          : model;
      final made = id?.startsWith(kLibreChatModelIdPrefix) ?? false;
      return chatModelPresentation(
        rawModel: made && lookup?[id] == null ? null : id,
        fallbackModelName: storedName,
        models: models,
        modelLookup: lookup,
      ).displayName;
    },
  );
}

/// Captures whose [conversation] is, for a file to be made of it. What it
/// gives throws [ChatBranchException] once another account is in use there:
/// run it right before the file is handed over. A chat kept on this device
/// is nobody else's.
void Function() captureChatExportOwner(dynamic ref, Conversation conversation) {
  if (isDirectLocalConversation(conversation)) return () {};
  if (isLibreChatConversation(conversation)) {
    String? account() =>
        (ref.read(activeLibreChatAccountProvider) as LibreChatAccount?)?.id;
    final owner = account();
    return () {
      if (owner == null || account() != owner) {
        throw const ChatBranchException(ChatBranchFailure.ownerChanged);
      }
    };
  }
  final owner = captureChatMutationOwner(ref, conversation);
  return () => requireOpenWebUiChatExportOwner(ref, owner);
}

Future<T> _exportOpenWebUiChat<T>(
  dynamic ref,
  Conversation conversation,
  ChatMutationOwnerToken? owner,
  Future<T> Function(ChatDataControlsService service, String chatId) run,
) async {
  final token = owner ?? captureChatMutationOwner(ref, conversation);
  final database = _requireBranchableChatForExport(ref, token, conversation);
  final api = token.openWebUiApi as ApiService;
  final service = _chatDataControlsServiceFor(
    ref,
    database: database,
    api: api,
    auth: token.openWebUiAuthSnapshot ?? api.captureAuthSnapshot(),
    accountId: (ref.read(currentUserProvider2) as User?)?.id,
    ownerIsCurrent: () => _branchMutationContextIsCurrent(ref, token),
  );
  try {
    return await run(service, conversation.id);
  } on ChatDataControlsException catch (error) {
    throw ChatBranchException(
      error.failure == ChatDataControlsFailure.ownerChanged
          ? ChatBranchFailure.ownerChanged
          : ChatBranchFailure.unavailable,
    );
  }
}

/// Throws [ChatBranchException] unless the server, account and session that
/// [owner] captured for an export are still the signed-in ones.
///
/// Which chat is open does not matter: a chat the user chose to export stays
/// theirs to export wherever they navigate. Run it right before an exported
/// file is handed over, since staging the file is asynchronous.
void requireOpenWebUiChatExportOwner(
  dynamic ref,
  ChatMutationOwnerToken owner,
) {
  if (!_branchMutationContextIsCurrent(ref, owner)) {
    throw const ChatBranchException(ChatBranchFailure.ownerChanged);
  }
}

AppDatabase _requireBranchableChatForExport(
  dynamic ref,
  ChatMutationOwnerToken token,
  Conversation conversation,
) {
  final database = token.openWebUiDatabase;
  if (!token.usesOpenWebUiContext ||
      database == null ||
      token.openWebUiApi is! ApiService ||
      ref.read(reviewerModeProvider) == true ||
      isTemporaryChat(conversation.id)) {
    throw const ChatBranchException(ChatBranchFailure.unavailable);
  }
  requireOpenWebUiChatExportOwner(ref, token);
  return database;
}

/// The account-wide change a surface just stored.
enum ChatBulkChange { archive, unarchive, unshare, delete }

/// Brings the visible state in line with a stored account-wide change, only
/// while [owner] is still signed in.
///
/// Delete all and archive all take the open chat off screen exactly as deleting
/// or archiving it by hand does, because it is gone or filed away; unarchive
/// and unshare only update its flags.
void applyChatBulkOutcome(
  dynamic ref,
  ChatDataControlsOwner owner,
  ChatBulkChange change,
  ChatBulkOutcome outcome,
) {
  if (!chatDataControlsOwnerIsCurrent(ref, owner)) return;
  outcome.removedChatIds.forEach(
    _readProvider(ref, draftBoxesProvider).forgetSelection,
  );
  final active = _readProvider(ref, activeConversationProvider);
  if (active != null &&
      !isDirectLocalConversation(active) &&
      !isTemporaryChat(active.id) &&
      !isReadOnlySharedConversation(active, owner.accountId)) {
    final leaves = switch (change) {
      ChatBulkChange.delete => outcome.removedChatIds.contains(active.id),
      ChatBulkChange.archive => true,
      ChatBulkChange.unarchive || ChatBulkChange.unshare => false,
    };
    if (leaves) {
      clearSelectedFiltersForConversationBoundary(ref);
      _readProvider(ref, activeConversationProvider.notifier).clear();
      _readProvider(ref, chatMessagesProvider.notifier).clearMessages();
    } else if (change == ChatBulkChange.unarchive) {
      _readProvider(
        ref,
        activeConversationProvider.notifier,
      ).set(active.copyWith(archived: false));
    } else if (change == ChatBulkChange.unshare) {
      _readProvider(
        ref,
        activeConversationProvider.notifier,
      ).set(active.copyWith(shareId: null));
    }
  }
  refreshConversationsCache(ref);
}
