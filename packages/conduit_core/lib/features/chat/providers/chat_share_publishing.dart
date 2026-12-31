part of 'chat_providers.dart';

/// A shared chat's public link and its share id.
typedef ChatShareLink = ({String shareId, String url});

/// The account's permissions no longer let it share its chats.
final class ChatShareForbiddenException implements Exception {
  const ChatShareForbiddenException();

  @override
  String toString() => 'ChatShareForbiddenException';
}

/// Shares [conversationId] and returns its public link: a new share, or the
/// existing one re-snapshotted so the link shows the chat as it is now.
///
/// Open WebUI chats share at `/s/{id}` on their server; LibreChat chats at
/// `/share/{id}` under the base their web app is served from.
///
/// [unconfirmedShareId] is the share id the caller showed (empty for
/// none), for LibreChat or an unconfirmed Open WebUI lookup. The server
/// is asked first, and a link other than that one is
/// handed out as it is: snapshotting it again would show its recipients
/// newer messages unasked. For a LibreChat chat it stands in for the link
/// the chat's row holds, which another reader may have recorded since.
///
/// Throws [ChatShareForbiddenException] where Open WebUI refuses it for want
/// of `chat.share`, and LibreChat for want of the role's `SHARED_LINKS`; and
/// [RightsUnread], with nothing made, where LibreChat can't say what the role
/// may.
Future<ChatShareLink> shareConversationLink(
  dynamic ref,
  String conversationId, {
  String? unconfirmedShareId,
}) async {
  if (_libreChatSelection(ref, conversationId)) {
    return _shareLibreChatConversation(
      ref,
      conversationId,
      unconfirmedShareId: unconfirmedShareId,
    );
  }
  if (unconfirmedShareId != null) {
    Object? unanswered;
    final now = await lookUpOpenWebUiShareLink(
      ref,
      conversationId,
      onUnanswered: (error) => unanswered = error,
    );
    if (!now.confirmed) {
      throw unanswered ??
          StateError('The server could not say whether the chat has a link');
    }
    if (now.shareId.isNotEmpty && now.shareId != unconfirmedShareId) {
      final api = _readProvider(ref, apiServiceProvider);
      if (api == null) throw StateError('API service not available');
      return (
        shareId: now.shareId,
        url: buildChatShareUrl(serverUrl: api.baseUrl, shareId: now.shareId),
      );
    }
  }
  final account = _readProvider(ref, openWebUiAuthSessionEpochProvider);
  try {
    return await shareConversation(ref, conversationId);
  } on DioException catch (error) {
    if (!const {401, 403}.contains(error.response?.statusCode)) rethrow;
    // The same answer stands for a chat that is gone. The sheet offered to
    // share by permissions read earlier: those of now tell the two apart.
    await _readProvider(ref, userPermissionsRereadsProvider).changed();
    if (!identical(
          account,
          _readProvider(ref, openWebUiAuthSessionEpochProvider),
        ) ||
        openWebUiAccountMay(ref.read, 'share')) {
      rethrow;
    }
    throw const ChatShareForbiddenException();
  }
}

/// Throws unless the LibreChat [account]'s role may make links others can open.
///
/// LibreChat makes a link for a role that may not, too, and answers as for any
/// other: only its owner can open it, and nothing in the answer says so.
Future<void> _requireLibreChatSharing(
  dynamic ref,
  LibreChatAccount account,
) async {
  final ProviderContainer container = ref is ProviderContainer
      ? ref
      : ref.container;
  var rights = lastServerAnswerWhileRefreshed(
    container.read(libreChatCapabilitiesProvider),
  );
  if (rights == null) {
    forgetFailure(container, libreChatCapabilitiesProvider);
    try {
      rights = await readFirstAnswer(
        container,
        libreChatCapabilitiesProvider,
      ).timeout(kChatShareLinkLookupTimeout);
    } on TimeoutException {
      throw const RightsUnread(null);
    } catch (error) {
      throw RightsUnread(error);
    }
    if (container.read(activeLibreChatAccountProvider)?.id != account.id) {
      throw StateError('Another LibreChat account is in use by now.');
    }
  }
  if (!rights.sharedLinks) throw const ChatShareForbiddenException();
}

Future<ChatShareLink> _shareLibreChatConversation(
  dynamic ref,
  String conversationId, {
  String? unconfirmedShareId,
}) async {
  final api =
      _readProvider(ref, libreChatApiServiceProvider) ??
      (throw StateError('The LibreChat account is not signed in.'));
  final account =
      _readProvider(ref, activeLibreChatAccountProvider) ??
      (throw StateError('The LibreChat account is not signed in.'));
  final rawId = ChatStorageIdentity.parse(conversationId).rawId;
  final db = _libreChatDatabaseFor(ref);
  return _holdingLibreChatDatabase(ref, db, () async {
    final stored = await db.chatsDao.getChat(rawId);
    final existing = await api.sharedLink(rawId);
    final plan = libreChatPublish(
      shown: unconfirmedShareId ?? stored?.shareId,
      server: existing,
    );
    if (plan.action != LibreChatPublishAction.copy) {
      await _requireLibreChatSharing(ref, account);
    }
    final String shareId;
    try {
      shareId = switch (plan.action) {
        LibreChatPublishAction.create => await api.createSharedLink(rawId),
        LibreChatPublishAction.update => await api.refreshSharedLink(
          existing!.shareId,
          snapshotFiles: plan.snapshotFiles,
        ),
        LibreChatPublishAction.copy => existing!.shareId,
      };
    } on LibreChatApiException catch (error) {
      // A 403 of LibreChat's own is only ever that; a proxy's page is none.
      if (error.statusCode != 403 || !error.inItsJson) rethrow;
      // The role has changed: the sheet asks for it again.
      ref.invalidate(libreChatCapabilitiesProvider);
      throw const ChatShareForbiddenException();
    }
    await _setLibreChatShareId(ref, db, conversationId, shareId);
    return (
      shareId: shareId,
      url: buildLibreChatShareUrl(
        baseUrl: account.server.baseUrl,
        shareId: shareId,
      ),
    );
  });
}
