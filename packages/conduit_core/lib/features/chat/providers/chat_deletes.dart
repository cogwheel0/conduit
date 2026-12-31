part of 'chat_providers.dart';

/// Deletes a chat from where it is kept: an on-device chat here, a LibreChat
/// chat through its outbox, and an Open WebUI chat on its server.
///
/// [conversation] is the chat as the caller shows it, when it has one;
/// otherwise it is found in the list or the open chat by [conversationId].
///
/// The chat on screen, when it is the one deleted, is closed and the next
/// chat starts on the default model, whoever asked: a native screen over
/// Flutter deletes through the protocol while Flutter keeps the chat open
/// underneath. Only while it is still the one shown, or nothing is after the
/// delete closed it: another chat opened meanwhile keeps its messages and
/// model, and so does one of another LibreChat account that took over.
///
/// Once it is deleted here, gives whether it is [gone] for good: an Open WebUI
/// server may still refuse, and the chat is back then with its drafts, which go
/// only with it.
Future<({Future<bool> gone})> deleteConversation(
  dynamic ref,
  String conversationId, {
  Conversation? conversation,
}) async {
  final identity = ChatStorageIdentity.parse(conversationId);
  final named =
      conversation ?? _listedConversationForSelection(ref, conversationId);
  // A bare id names an on-device chat where the delete below takes it for
  // one: the open chat is matched by the same rule, never a server chat that
  // shares the raw id.
  final onDevice =
      identity.storage == null &&
      (identity.rawId.startsWith('direct-local:') ||
          isDirectLocalConversation(named));
  bool isDeleted(Conversation? open) => onDevice
      ? open != null &&
            isDirectLocalConversation(open) &&
            open.id == identity.rawId
      : _activeConversationMatchesSelection(open, conversationId);
  final wasOpen = isDeleted(_readProvider(ref, activeConversationProvider));
  final libreChat = _isLibreChatSelection(conversationId, named);
  final libreChatAccount = _readProvider(ref, activeLibreChatAccountProvider);
  final session = _readProvider(ref, openWebUiAuthSessionEpochProvider);
  final stored = await _deleteStoredConversation(
    ref,
    conversationId,
    conversation: conversation,
  );
  final deletedAs = stored?.id;
  final answered = stored?.gone;
  final deleted = (gone: answered ?? Future.value(true));
  if (libreChat &&
      _readProvider(ref, activeLibreChatAccountProvider)?.id !=
          libreChatAccount?.id) {
    return deleted;
  }
  // Another Open WebUI account's chats, one of the same id too, are its own.
  if (deletedAs != null &&
      !identical(
        session,
        _readProvider(ref, openWebUiAuthSessionEpochProvider),
      )) {
    return deleted;
  }
  final active = _readProvider(ref, activeConversationProvider);
  final box = _readProvider(ref, draftBoxesProvider);
  final scopedIds = {
    if (active != null && isDeleted(active)) conversationScopedId(active),
    if (named != null) conversationScopedId(named),
  };
  void forgetDrafts() {
    scopedIds.forEach(box.forget);
    [conversationId, ?deletedAs].forEach(box.forgetSelection);
  }

  if (answered == null) {
    forgetDrafts();
  } else {
    // The app itself may be gone by then, and nothing is left to forget.
    answered.then((gone) {
      if (gone &&
          identical(
            session,
            _readProvider(ref, openWebUiAuthSessionEpochProvider),
          )) {
        forgetDrafts();
      }
    }).ignore();
  }
  final shown = deletedAs == null
      ? isDeleted(active)
      : openChatAskedFor(ref, session, asked: conversationId, now: deletedAs) !=
            null;
  if ((wasOpen && active == null) || shown) {
    clearSelectedFiltersForConversationBoundary(ref);
    _readProvider(ref, activeConversationProvider.notifier).clear();
    _readProvider(ref, chatMessagesProvider.notifier).clearMessages();
    // Reset to default model for new conversations (fixes #296). A chat
    // opened before the default resolves keeps its own model.
    unawaited(
      restoreNewChatModel(
        ref,
        isCurrent: () => _readProvider(ref, activeConversationProvider) == null,
      ).catchError((Object error, StackTrace stack) {
        DebugLogger.error(
          'restore-default-failed',
          scope: 'chat/delete',
          error: error,
          stackTrace: stack,
        );
      }),
    );
  }
  return deleted;
}

/// Gives the id an Open WebUI chat was deleted by, and what tells whether its
/// server took that, null when it has; null for a chat kept elsewhere.
Future<({String id, Future<bool>? gone})?> _deleteStoredConversation(
  dynamic ref,
  String conversationId, {
  Conversation? conversation,
}) async {
  final identity = ChatStorageIdentity.parse(conversationId);
  final chat =
      conversation ??
      _listedConversationForSelection(ref, conversationId) ??
      _openConversationFor(ref, conversationId);
  if (identity.storage == ChatStorageKind.directLocal ||
      (identity.storage == null &&
          identity.rawId.startsWith('direct-local:')) ||
      isDirectLocalConversation(chat)) {
    await deleteDirectLocalConversation(ref, conversationId);
    return null;
  }
  if (_isLibreChatSelection(conversationId, chat)) {
    await deleteLibreChatConversation(ref, conversationId);
    return null;
  }
  // The open temporary chat: closing it is the whole delete.
  final open = _readProvider(ref, activeConversationProvider);
  if (identity.storage == null &&
      open?.id == identity.rawId &&
      isUnstoredChat(open)) {
    _readProvider(ref, deletedTemporaryChatsProvider).add(open!.id);
    return null;
  }
  // Revoke first: a thrown DELETE can still mean the server committed and
  // only its response was lost. A crash must not leave replayable proof for
  // a remotely deleted conversation. Do not restore proof based on an HTTP
  // status: 404 already means the chat is absent, while an auth-looking
  // response may come from an intermediary after an ambiguous upstream
  // outcome. Losing safe continuity is preferable to authorizing replay
  // against a deleted or later-reused conversation id.
  Future<void> revoke(String rawId) => forgetMixedHermesConversationProvenance(
    ref,
    conversation: chat != null && chat.id == rawId
        ? chat
        : withChatStorageProvenance(
            Conversation(
              id: rawId,
              title: '',
              createdAt: DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
              updatedAt: DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
            ),
            ChatStorageKind.openWebUi,
          ),
  );
  if (await _deleteOpenWebUiChatHere(ref, conversationId, before: revoke)
      case final here?) {
    return here;
  }
  final (:id, answer: _) = await changeOpenWebUiChatOnServer(
    ref,
    conversationId,
    (api, rawId) => api.deleteConversation(rawId),
    before: revoke,
    unsent: (database, rawId) => database.chatsDao.dropLocalChat(rawId),
    store: (database, rawId, _) => database.chatsDao.hardDelete(rawId),
    show: (rawId, _) =>
        _readProvider(ref, conversationsProvider.notifier).removeConversation(
          ChatStorageIdentity(
            rawId: rawId,
            storage: ChatStorageKind.openWebUi,
          ).scopedId,
          alreadyDeleted: true,
        ),
  );
  return (id: id, gone: null);
}

/// Deletes Open WebUI chat [conversationId] here, at once, and has the outbox
/// tell the server. [before] runs first: nothing is deleted when it fails. What
/// waits in the chat stays until the server has taken the delete
/// ([KeptChatDeletes.tombstoneKeepingRest]), which its refusal undoes.
///
/// Gives the id the chat went by, and whether the server took it once it has
/// answered. Null, with nothing done, for a chat that its server doesn't have
/// yet, that is not on this device or that is somebody else's.
Future<({String id, Future<bool> gone})?> _deleteOpenWebUiChatHere(
  dynamic ref,
  String conversationId, {
  required Future<void> Function(String rawId) before,
}) {
  _requireNotLibreChat(conversationId);
  _requireNotOnDevice(conversationId);
  return _hereOrAsSameAccount(ref, (account, database) async {
    final asked = ChatStorageIdentity.parse(conversationId).rawId;
    final rawId = await committedChatRemapTarget(database, asked) ?? asked;
    Future<bool> isOwn() async =>
        _isOwnChat(ref, await database.chatsDao.getChat(rawId));
    if (rawId.startsWith('local:') || !await isOwn()) return null;
    account.require();
    await before(rawId);
    final deleted = await database.transaction(() async {
      account.require();
      if (!await isOwn()) return false;
      await database.chatsDao.tombstoneKeepingRest(rawId);
      return true;
    });
    if (!deleted) return null;
    final gone = database.outboxDao.deleteTaken(rawId);
    if (!account.isCurrent) return (id: rawId, gone: gone);
    _readProvider(ref, conversationsProvider.notifier).removeConversation(
      ChatStorageIdentity(
        rawId: rawId,
        storage: ChatStorageKind.openWebUi,
      ).scopedId,
      alreadyDeleted: true,
    );
    // The account may leave, and its database close, while this runs.
    _readProvider(
      ref,
      syncEngineProvider.notifier,
    ).drainNowForDatabase(database).ignore();
    return (id: rawId, gone: gone);
  });
}
