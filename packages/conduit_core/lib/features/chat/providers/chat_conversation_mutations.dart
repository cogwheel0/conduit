part of 'chat_providers.dart';

/// Reads [provider] through [ref] with its static type intact.
///
/// The mutations below are called with a widget's `ref`, which the core
/// cannot name, so [ref] is dynamic. Reading through it directly would make
/// every result dynamic too, and extension members (`asData`, drift's column
/// operators) and closure inference do not survive that.
T _readProvider<T>(dynamic ref, ProviderListenable<T> provider) =>
    ref.read<T>(provider) as T;

Conversation? _listedConversationForSelection(dynamic ref, String selectionId) {
  final identity = ChatStorageIdentity.parse(selectionId);
  final conversations = _readProvider(ref, conversationsProvider).asData?.value;
  if (conversations == null) return null;
  if (identity.storage != null) {
    return conversations
        .where(
          (conversation) =>
              conversationMatchesScopedId(conversation, selectionId),
        )
        .firstOrNull;
  }
  final candidates = conversations
      .where((conversation) => conversation.id == identity.rawId)
      .toList(growable: false);
  return candidates
          .where((conversation) => !isDirectLocalConversation(conversation))
          .firstOrNull ??
      candidates.firstOrNull;
}

bool _activeConversationMatchesSelection(
  Conversation? active,
  String selectionId,
) {
  if (active == null) return false;
  final identity = ChatStorageIdentity.parse(selectionId);
  if (identity.storage != null) {
    return conversationMatchesScopedId(active, selectionId);
  }
  return active.id == identity.rawId && !isDirectLocalConversation(active);
}

/// Refuses an Open WebUI-only action on a LibreChat chat, which must never
/// reach Open WebUI's API whatever its raw id.
void _requireNotLibreChat(String conversationId, {Conversation? listed}) {
  if (_isLibreChatSelection(conversationId, listed)) {
    throw StateError('This action is not available for LibreChat chats yet.');
  }
}

bool _isLibreChatSelection(String conversationId, Conversation? listed) =>
    ChatStorageIdentity.parse(conversationId).storage ==
        ChatStorageKind.libreChat ||
    isLibreChatConversation(listed);

/// The signed-in LibreChat account's database, for a write to one of its
/// chats.
AppDatabase _libreChatDatabaseFor(dynamic ref) =>
    _readProvider(
      ref,
      chatDatabaseRepositoryProvider,
    ).libreChatLocation?.database ??
    (throw StateError('The LibreChat account is not signed in.'));

/// Whether [db] is still the database of the LibreChat account that owns
/// the Chats tab. A write that waited for its chat while the account changed
/// still lands in the account it was made for, but must not touch the chats
/// the new one shows, which can share its ids (a copied server, say).
bool _libreChatDatabaseIsCurrent(dynamic ref, AppDatabase db) => identical(
  _readProvider(
    ref,
    chatDatabaseRepositoryProvider,
  ).libreChatLocation?.database,
  db,
);

/// Runs [write] on LibreChat database [db] under chat [rawId]'s lock,
/// keeping the database open until it is done: an account switch while the
/// write waits for the chat would otherwise close it underneath, and the
/// edit and its queued server change would be lost.
Future<T> _writeLibreChatChat<T>(
  dynamic ref,
  AppDatabase db,
  String rawId,
  Future<T> Function() write,
) async {
  final release = _readProvider(ref, libreChatDatabaseHoldProvider)(db);
  try {
    return await _readProvider(
      ref,
      libreChatChatLocksProvider,
    ).runExclusive<T>(rawId, write);
  } finally {
    await release?.call();
  }
}

/// Runs [work] with LibreChat database [db] held open, so that an account
/// switch meanwhile cannot close it before [work] writes to it: what a
/// server call did is still recorded in the account it was made for.
Future<T> _holdingLibreChatDatabase<T>(
  dynamic ref,
  AppDatabase db,
  Future<T> Function() work,
) async {
  final release = _readProvider(ref, libreChatDatabaseHoldProvider)(db);
  try {
    return await work();
  } finally {
    await release?.call();
  }
}

/// Writes a local envelope change of a LibreChat chat to its account's
/// database, queues it for the server and starts the outbox. The chats list
/// follows the database; the open chat is updated here.
Future<void> _writeLibreChatEnvelope(
  dynamic ref,
  String conversationId, {
  String? title,
  bool? pinned,
  bool? archived,
}) async {
  final rawId = ChatStorageIdentity.parse(conversationId).rawId;
  final db = _libreChatDatabaseFor(ref);
  final now = DateTime.now();
  await _writeLibreChatChat(
    ref,
    db,
    rawId,
    () => db.chatsDao.updateEnvelopeWithOutbox(
      rawId,
      title: title == null ? const Value.absent() : Value(title),
      pinned: pinned == null ? const Value.absent() : Value(pinned),
      archived: archived == null ? const Value.absent() : Value(archived),
      updatedAt: title == null
          ? const Value.absent()
          : Value(now.millisecondsSinceEpoch ~/ 1000),
      enqueue: true,
    ),
  );
  if (!_libreChatDatabaseIsCurrent(ref, db)) return;
  _readProvider(ref, conversationsProvider.notifier).updateConversation(
    conversationId,
    (conversation) {
      final read = conversation.lastReadAt;
      // Dated and read through as the database keeps it.
      final dated = title != null && now.isAfter(conversation.updatedAt)
          ? now
          : conversation.updatedAt;
      final readThrough =
          read != null &&
          !conversation.updatedAt.isAfter(read) &&
          read.isBefore(dated);
      return conversation.copyWith(
        title: title ?? conversation.title,
        pinned: pinned ?? conversation.pinned,
        archived: archived ?? conversation.archived,
        updatedAt: dated,
        lastReadAt: readThrough ? dated : read,
      );
    },
  );
  final active = _readProvider(ref, activeConversationProvider);
  if (_activeConversationMatchesSelection(active, conversationId)) {
    if (archived == true) {
      clearSelectedFiltersForConversationBoundary(ref);
      _readProvider(ref, activeConversationProvider.notifier).clear();
      _readProvider(ref, chatMessagesProvider.notifier).clearMessages();
    } else {
      // Only these fields change: the messages are the ones shown now, which
      // can be newer than the copy the chat opened with.
      _readProvider(ref, activeConversationProvider.notifier).set(
        active!.copyWith(
          title: title ?? active.title,
          pinned: pinned ?? active.pinned,
          archived: archived ?? active.archived,
          messages: _readProvider(ref, chatMessagesProvider),
        ),
      );
    }
  }
  _drainLibreChat(ref);
}

void _drainLibreChat(dynamic ref) {
  final engine = _readProvider(ref, libreChatSyncEngineProvider);
  if (engine == null) return;
  unawaited(
    engine.drain().catchError((Object error, StackTrace stackTrace) {
      DebugLogger.error(
        'drain-failed',
        scope: 'librechat/mutations',
        error: error,
        stackTrace: stackTrace,
      );
    }),
  );
}

/// A change to an Open WebUI chat that waited for the chat while another
/// account (or another session of it) took charge: made for no account.
final class OpenWebUiAccountChangedException implements Exception {
  const OpenWebUiAccountChangedException();

  @override
  String toString() => 'The Open WebUI account changed';
}

/// Renames Open WebUI chat [conversationId] to [title] on its server, and
/// stores the title as the server's own.
///
/// In the chat's lock, as a save of the chat is: a save under way finishes
/// first, so it cannot land after the rename with the title it read before;
/// and a save queued for later reads the new title from the stored copy,
/// which it sends whole. Throws [OpenWebUiAccountChangedException] when the
/// account changed while it waited for the chat, and leaves the stored copy
/// alone when the server refuses the rename.
///
/// Returns whether the account renamed in is still the signed-in one. When
/// it changed during the request, the rename stands and is stored with that
/// account's chats, and the caller leaves the new account's alone. [ref] is
/// read after the request: pass one that outlives the caller's page.
Future<bool> renameOpenWebUiConversation(
  dynamic ref,
  String conversationId,
  String title,
) async {
  final rawId = ChatStorageIdentity.parse(conversationId).rawId;
  final api = _readProvider(ref, apiServiceProvider);
  if (api == null) throw StateError('No Open WebUI account is signed in.');
  final session = _readProvider(ref, openWebUiAuthSessionEpochProvider);
  final database = _readProvider(ref, appDatabaseProvider);
  final ChatLocks titleLocks = _readProvider(ref, chatTitleLocksProvider);
  final ChatLocks chatLocks = _readProvider(ref, chatLocksProvider);
  final Conversations chats = _readProvider(
    ref,
    conversationsProvider.notifier,
  );
  bool current() =>
      identical(api, _readProvider(ref, apiServiceProvider)) &&
      identical(session, _readProvider(ref, openWebUiAuthSessionEpochProvider));
  // The title is stored where the account keeps its chats, which a switch
  // to another server closes unless it is leased. One already closing is
  // another account's turn: the server is not asked.
  final DatabaseManager databases = _readProvider(ref, databaseManagerProvider);
  final lease = database == null ? null : databases.tryAcquireLease(database);
  if (database != null &&
      lease == null &&
      databases.serverIdForDatabase(database) != null) {
    throw const OpenWebUiAccountChangedException();
  }
  try {
    // A title being generated for this chat waits for the rename, and keeps
    // it.
    await titleLocks.runExclusive(
      rawId,
      () => chatLocks.runExclusive(rawId, () async {
        if (!current()) throw const OpenWebUiAccountChangedException();
        await api.updateConversation(rawId, title: title);
        database?.chatsDao.noteTitleWritten(rawId, title);
        await database?.chatsDao.updateServerGeneratedTitle(
          rawId,
          title,
          renamedHere: true,
        );
        // Shown as stored, in the same turn of the chat's lock: what writes
        // the chat next, a pull of another device's title, say, shows its
        // own.
        if (current()) chats.showTitle(rawId, title);
      }),
    );
  } finally {
    await lease?.release();
  }
  return current();
}

/// Renames a LibreChat chat: locally at once, on the server when the outbox
/// drains (now, or once back online).
Future<void> renameLibreChatConversation(
  dynamic ref,
  String conversationId,
  String title,
) => _writeLibreChatEnvelope(ref, conversationId, title: title);

/// Deletes a LibreChat chat: it leaves the list at once, and the server
/// deletes it when the outbox drains. The local row stays as a tombstone
/// until then, so a pull cannot bring it back.
Future<void> deleteLibreChatConversation(
  dynamic ref,
  String conversationId,
) async {
  final rawId = ChatStorageIdentity.parse(conversationId).rawId;
  final db = _libreChatDatabaseFor(ref);
  await _writeLibreChatChat(
    ref,
    db,
    rawId,
    () => db.chatsDao.tombstoneWithOutbox(rawId),
  );
  if (!_libreChatDatabaseIsCurrent(ref, db)) return;
  final active = _readProvider(ref, activeConversationProvider);
  if (_activeConversationMatchesSelection(active, conversationId)) {
    clearSelectedFiltersForConversationBoundary(ref);
    _readProvider(ref, activeConversationProvider.notifier).clear();
    _readProvider(ref, chatMessagesProvider.notifier).clearMessages();
  }
  _drainLibreChat(ref);
}

/// Whether [conversationId] names a LibreChat chat: by its scoped id, or by
/// the listed or open chat it names.
bool _libreChatSelection(dynamic ref, String conversationId) {
  if (_isLibreChatSelection(
    conversationId,
    _listedConversationForSelection(ref, conversationId),
  )) {
    return true;
  }
  final active = _readProvider(ref, activeConversationProvider);
  return _activeConversationMatchesSelection(active, conversationId) &&
      isLibreChatConversation(active);
}

/// Writes a share id the LibreChat server reported to its chat's row, and
/// to the listed and open chat. A server-side fact, so nothing is queued.
///
/// [onlyIf], when given, is asked with the share id the row holds, under the
/// chat's lock; nothing is written when it says no. Returns whether the
/// share id was written.
///
/// [db] is the database of the account that asked the server: the answer
/// is that account's, written there and shown only while it is in use.
Future<bool> _setLibreChatShareId(
  dynamic ref,
  AppDatabase db,
  String conversationId,
  String? shareId, {
  bool Function(String? stored)? onlyIf,
}) async {
  final rawId = ChatStorageIdentity.parse(conversationId).rawId;
  final written = await _writeLibreChatChat(ref, db, rawId, () async {
    if (onlyIf != null &&
        !onlyIf((await db.chatsDao.getChat(rawId))?.shareId)) {
      return false;
    }
    await (db.update(db.chats)..where((t) => t.id.equals(rawId))).write(
      ChatsCompanion(shareId: Value(shareId)),
    );
    return true;
  });
  if (!written || !_libreChatDatabaseIsCurrent(ref, db)) return written;
  _readProvider(
    ref,
    conversationsProvider.notifier,
  ).updateConversationFromRemote(
    conversationId,
    (Conversation conversation) => conversation.copyWith(shareId: shareId),
  );
  final active = _readProvider(ref, activeConversationProvider);
  if (_activeConversationMatchesSelection(active, conversationId)) {
    _readProvider(
      ref,
      activeConversationProvider.notifier,
    ).set(active!.copyWith(shareId: shareId));
  }
  return true;
}

/// A shared chat's public link and its share id.
typedef ChatShareLink = ({String shareId, String url});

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
  final api = _readProvider(ref, apiServiceProvider);
  if (api == null) throw StateError('API service not available');
  if (unconfirmedShareId != null) {
    final now = await lookUpOpenWebUiShareLink(ref, conversationId);
    if (!now.confirmed) {
      throw StateError('The server could not say whether the chat has a link');
    }
    if (now.shareId.isNotEmpty && now.shareId != unconfirmedShareId) {
      return (
        shareId: now.shareId,
        url: buildChatShareUrl(serverUrl: api.baseUrl, shareId: now.shareId),
      );
    }
  }
  final shareId = await shareConversation(ref, conversationId);
  if (shareId == null || shareId.isEmpty) {
    throw StateError('Server did not return a share ID');
  }
  return (
    shareId: shareId,
    url: buildChatShareUrl(serverUrl: api.baseUrl, shareId: shareId),
  );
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
    final shareId = switch (plan.action) {
      LibreChatPublishAction.create => await api.createSharedLink(rawId),
      LibreChatPublishAction.update => await api.refreshSharedLink(
        existing!.shareId,
        snapshotFiles: plan.snapshotFiles,
      ),
      LibreChatPublishAction.copy => existing!.shareId,
    };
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

/// Asks LibreChat whether chat [conversationId] has a share link, without
/// publishing anything, and records the answer on the chat. LibreChat's
/// conversation does not carry its link, so one made elsewhere is only known
/// once asked for. Returns the link's share id, or null when it has none.
///
/// With [timeout], it gives up on a server that has not answered by then,
/// and an answer that comes later is dropped: whoever asked has shown the
/// chat without it, and copying must not update a link it never showed.
Future<String?> lookUpLibreChatShareLink(
  dynamic ref,
  String conversationId, {
  Duration? timeout,
}) async {
  final api =
      _readProvider(ref, libreChatApiServiceProvider) ??
      (throw StateError('The LibreChat account is not signed in.'));
  final rawId = ChatStorageIdentity.parse(conversationId).rawId;
  final db = _libreChatDatabaseFor(ref);
  return _holdingLibreChatDatabase(ref, db, () async {
    final known = (await db.chatsDao.getChat(rawId))?.shareId;
    final request = api.sharedLinkId(rawId);
    final shareId = await (timeout == null
        ? request
        : request.timeout(timeout));
    // A link made or deleted while this asked is newer than its answer,
    // which is then dropped for what the chat has now.
    if (await _setLibreChatShareId(
      ref,
      db,
      conversationId,
      shareId,
      onlyIf: (stored) => stored == known,
    )) {
      return shareId;
    }
    return (await db.chatsDao.getChat(rawId))?.shareId;
  });
}

/// What a share sheet knows of an Open WebUI chat's link before it offers
/// anything: [shareId] is empty when the chat has none. [confirmed] is false
/// when the server could not say, and [shareId] is then the one the chat's
/// stored copy holds.
typedef OpenWebUiShareLinkLookup = ({String shareId, bool confirmed});

/// Asks Open WebUI whether chat [conversationId] has a share link, without
/// publishing or storing anything. The chat list's summary never carries the
/// link, and the stored copy can lag: making or deleting one leaves the
/// chat's `updated_at` as it was, so no pull reads the chat again for it.
/// Open WebUI answers only with the whole chat.
///
/// With [timeout], it gives up on a server that has not answered by then.
/// Throws when another account is in use by the time it has an answer.
Future<OpenWebUiShareLinkLookup> lookUpOpenWebUiShareLink(
  dynamic ref,
  String conversationId, {
  Duration? timeout,
}) async {
  final owner = captureOpenWebUiConversationRead(ref);
  if (owner == null) return (shareId: '', confirmed: false);
  final rawId = ChatStorageIdentity.parse(conversationId).rawId;
  final api = owner.api;
  String? shareId;
  var confirmed = false;
  if (api != null) {
    try {
      final request = api.getChatRaw(
        rawId,
        authSnapshot: api.captureAuthSnapshot(),
      );
      final chat = await (timeout == null ? request : request.timeout(timeout));
      if (chat != null) {
        final found = chat['share_id'];
        shareId = found is String ? found : null;
        confirmed = true;
      }
    } catch (error) {
      DebugLogger.log(
        'share-lookup-unanswered',
        scope: 'chat/share',
        data: {'error': error.runtimeType.toString()},
      );
    }
  }
  if (!confirmed) {
    try {
      shareId = (await owner.database?.chatsDao.getChat(rawId))?.shareId;
    } catch (error) {
      DebugLogger.log(
        'share-lookup-unstored',
        scope: 'chat/share',
        data: {'error': error.runtimeType.toString()},
      );
    }
  }
  if (!openWebUiConversationReadIsCurrent(ref, owner)) {
    throw OpenWebUiConversationOwnershipException(
      OpenWebUiConversationOwnershipFailureReason.changedWhileFetching,
    );
  }
  return (shareId: shareId ?? '', confirmed: confirmed);
}

/// How long a share sheet waits to learn whether a chat has a link before
/// it shows what the chat itself knows.
const Duration kChatShareLinkLookupTimeout = Duration(seconds: 5);

/// Why a chat has no link to share here.
enum ShareLinkUnavailable {
  /// A Direct or Apple chat kept on this device: no server holds it.
  onDevice,

  /// A temporary chat: never stored, so no server holds it either.
  temporary,

  /// A Hermes session's chat: Hermes makes no links.
  hermes,

  /// Another user's chat, reached through a shared folder: its server
  /// refuses every change to it.
  readOnly,
}

/// What a share sheet knows of a chat's link before it offers anything.
///
/// [unavailable] says why the chat cannot be shared here; the rest is then
/// empty. Otherwise [shareId] is the link's (empty for none), [confirmed]
/// whether the chat's server said so just now (false: it could not answer
/// in time, and [shareId] is what this device holds), [canPublish] whether
/// this account may make or update a link (Open WebUI's `chat.share`, a
/// LibreChat role's shared-link permission; a link there is can still be
/// copied as it is and deleted), and [audienceOffered] whether who may open the link
/// can be chosen (an Open WebUI link; a LibreChat link opens for whoever
/// has it).
typedef ChatShareLinkState = ({
  ShareLinkUnavailable? unavailable,
  String shareId,
  bool confirmed,
  bool canPublish,
  bool audienceOffered,
});

/// [ChatShareLinkState] for [conversation], as a share sheet learns it
/// before it shows: whether the chat can have a link here at all, the link
/// its server holds now ([askServer]; otherwise what this device holds,
/// unconfirmed), and whether this account may make one. [temporary] marks a
/// chat the server never stores (besides a `local:` id).
///
/// Throws [OpenWebUiConversationOwnershipException] when another Open WebUI
/// account is in use by the time the server answers.
Future<ChatShareLinkState> lookUpChatShareLink(
  dynamic ref,
  Conversation conversation, {
  bool temporary = false,
  bool askServer = true,
  Duration timeout = kChatShareLinkLookupTimeout,
}) async {
  ChatShareLinkState none(ShareLinkUnavailable why) => (
    unavailable: why,
    shareId: '',
    confirmed: false,
    canPublish: false,
    audienceOffered: false,
  );
  // The menus' rule for who may share (`chatMenuAvailability`), with the
  // reason kept.
  if (isHermesSessionConversation(conversation)) {
    return none(ShareLinkUnavailable.hermes);
  }
  if (isDirectLocalConversation(conversation)) {
    return none(ShareLinkUnavailable.onDevice);
  }
  if (temporary || isTemporaryChat(conversation.id)) {
    return none(ShareLinkUnavailable.temporary);
  }
  final userId = _readProvider(ref, currentUserProvider2)?.id;
  if (isReadOnlySharedConversation(conversation, userId)) {
    return none(ShareLinkUnavailable.readOnly);
  }
  final conversationId = conversationScopedId(conversation);
  final stored = conversation.shareId ?? '';
  if (isLibreChatConversation(conversation)) {
    // LibreChat asks its role's permission to make or update a link, not to
    // delete one. Asked beside the link, so both are given the one wait; it
    // never throws.
    final mayPublish = () async {
      try {
        final capabilities = await _readProvider(
          ref,
          libreChatCapabilitiesProvider.future,
        ).timeout(timeout);
        return capabilities.sharedLinks;
      } catch (_) {
        return false;
      }
    }();
    String? answer;
    if (askServer) {
      try {
        answer =
            await lookUpLibreChatShareLink(
              ref,
              conversationId,
              timeout: timeout,
            ) ??
            '';
      } catch (error) {
        DebugLogger.log(
          'share-lookup-unanswered',
          scope: 'chat/share',
          data: {'error': error.runtimeType.toString()},
        );
      }
    }
    final lookup = libreChatShareLookup(stored: stored, answer: answer);
    return (
      unavailable: null,
      shareId: lookup.shareId,
      confirmed: lookup.confirmed,
      canPublish: await mayPublish,
      // A LibreChat link opens for whoever has it.
      audienceOffered: false,
    );
  }
  // Open WebUI makes or updates a link only for an admin or an account with
  // `chat.share`, as for its other chat actions: one that cannot be read in
  // time, or at all, reads as not allowed. A link there is still shows.
  Future<bool> mayShare() async {
    try {
      return await _readProvider(
        ref,
        openWebUiChatActionAllowedProvider('share').future,
      ).timeout(timeout);
    } catch (_) {
      return false;
    }
  }

  if (!askServer) {
    return (
      unavailable: null,
      shareId: stored,
      confirmed: false,
      canPublish: await mayShare(),
      audienceOffered: true,
    );
  }
  // Asked beside the link; it never throws, so the link's own failure (an
  // account change) is the one that comes out.
  final allowed = mayShare();
  final found = await lookUpOpenWebUiShareLink(
    ref,
    conversationId,
    timeout: timeout,
  );
  final canPublish = await allowed;
  return (
    unavailable: null,
    // Unanswered, and nothing stored for the account: what the chat holds.
    shareId: found.confirmed || found.shareId.isNotEmpty
        ? found.shareId
        : stored,
    confirmed: found.confirmed,
    canPublish: canPublish,
    audienceOffered: true,
  );
}

/// The public link of [conversation]'s share [shareId], on the chat's own
/// server: LibreChat's under its web app, Open WebUI's at `/s/{id}`. For a
/// link copied as it is, where this account may not update it.
String chatShareLinkUrl(
  dynamic ref,
  Conversation conversation,
  String shareId,
) {
  if (isLibreChatConversation(conversation)) {
    final account =
        _readProvider(ref, activeLibreChatAccountProvider) ??
        (throw StateError('The LibreChat account is not signed in.'));
    return buildLibreChatShareUrl(
      baseUrl: account.server.baseUrl,
      shareId: shareId,
    );
  }
  final api =
      _readProvider(ref, apiServiceProvider) ??
      (throw StateError('API service not available'));
  return buildChatShareUrl(serverUrl: api.baseUrl, shareId: shareId);
}

/// Deletes [conversationId]'s share link, from Open WebUI or LibreChat.
Future<void> deleteConversationShareLink(
  dynamic ref,
  String conversationId,
) async {
  if (!_libreChatSelection(ref, conversationId)) {
    return deleteSharedConversation(ref, conversationId);
  }
  final api =
      _readProvider(ref, libreChatApiServiceProvider) ??
      (throw StateError('The LibreChat account is not signed in.'));
  final rawId = ChatStorageIdentity.parse(conversationId).rawId;
  final db = _libreChatDatabaseFor(ref);
  await _holdingLibreChatDatabase(ref, db, () async {
    final shareId = await api.sharedLinkId(rawId);
    if (shareId != null) await api.deleteSharedLink(shareId);
    await _setLibreChatShareId(ref, db, conversationId, null);
  });
}

/// Copies LibreChat chat [conversationId] into a new chat on the server --
/// up to [upToMessageId] (a branch) or whole (a duplicate) -- stores the
/// copy in the account's database and returns it, ready to open.
Future<Conversation> copyLibreChatConversation(
  dynamic ref,
  String conversationId, {
  String? upToMessageId,
}) async {
  final api =
      _readProvider(ref, libreChatApiServiceProvider) ??
      (throw StateError('The LibreChat account is not signed in.'));
  final engine =
      _readProvider(ref, libreChatSyncEngineProvider) ??
      (throw StateError('The LibreChat account is not signed in.'));
  final rawId = ChatStorageIdentity.parse(conversationId).rawId;
  final copy = await _holdingLibreChatDatabase(ref, engine.db, () async {
    final copy = upToMessageId == null
        ? await api.duplicate(rawId)
        : await api.fork(rawId, messageId: upToMessageId);
    await engine.storeFetched(copy.conversation, copy.messages);
    return copy;
  });
  final now = DateTime.now();
  return withChatStorageProvenance(
    stampLibreChatProvenance(
      Conversation(
        id: copy.conversation.conversationId,
        title: copy.conversation.title,
        createdAt: copy.conversation.createdAt?.toLocal() ?? now,
        updatedAt: copy.conversation.updatedAt?.toLocal() ?? now,
      ),
    ),
    ChatStorageKind.libreChat,
  );
}

String _directLocalSelectionId(ChatStorageIdentity identity) {
  if (identity.storage != null &&
      identity.storage != ChatStorageKind.directLocal) {
    throw StateError('The selected chat is not stored on this device.');
  }
  return identity.storage == ChatStorageKind.directLocal
      ? identity.scopedId
      : ChatStorageIdentity(
          rawId: identity.rawId,
          storage: ChatStorageKind.directLocal,
        ).scopedId;
}

Future<void> renameDirectLocalConversation(
  dynamic ref,
  String conversationId,
  String title,
) async {
  final identity = ChatStorageIdentity.parse(conversationId);
  final rawId = identity.rawId;
  final selectionId = _directLocalSelectionId(identity);
  final now = DateTime.now();
  final locks = _readProvider(ref, chatLocksProvider);
  final db = _readProvider(ref, directLocalDatabaseProvider);
  await locks.runExclusive(
    rawId,
    () => db.chatsDao.updateLocalOnlyEnvelope(
      rawId,
      title: Value(title),
      updatedAt: Value(now.millisecondsSinceEpoch ~/ 1000),
    ),
  );
  _readProvider(ref, conversationsProvider.notifier).updateConversation(
    selectionId,
    (conversation) => conversation.copyWith(title: title, updatedAt: now),
    alreadyStored: true,
  );
  final active = _readProvider(ref, activeConversationProvider);
  if (_activeConversationMatchesSelection(active, selectionId)) {
    _readProvider(
      ref,
      activeConversationProvider.notifier,
    ).set(active!.copyWith(title: title, updatedAt: now));
  }
}

Future<void> deleteDirectLocalConversation(
  dynamic ref,
  String conversationId,
) async {
  final identity = ChatStorageIdentity.parse(conversationId);
  final rawId = identity.rawId;
  final selectionId = _directLocalSelectionId(identity);
  final locks = _readProvider(ref, chatLocksProvider);
  final db = _readProvider(ref, directLocalDatabaseProvider);
  await locks.runExclusive(rawId, () => db.chatsDao.deleteLocalOnlyChat(rawId));
  _readProvider(
    ref,
    conversationsProvider.notifier,
  ).removeConversation(selectionId);
}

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
Future<void> deleteConversation(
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
  await _deleteStoredConversation(
    ref,
    conversationId,
    conversation: conversation,
  );
  if (libreChat &&
      _readProvider(ref, activeLibreChatAccountProvider)?.id !=
          libreChatAccount?.id) {
    return;
  }
  final active = _readProvider(ref, activeConversationProvider);
  if ((wasOpen && active == null) || isDeleted(active)) {
    clearSelectedFiltersForConversationBoundary(ref);
    _readProvider(ref, activeConversationProvider.notifier).clear();
    _readProvider(ref, chatMessagesProvider.notifier).clearMessages();
    // Reset to default model for new conversations (fixes #296). A chat
    // opened before the default resolves keeps its own model.
    unawaited(
      restoreDefaultModel(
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
}

Future<void> _deleteStoredConversation(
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
    return;
  }
  if (_isLibreChatSelection(conversationId, chat)) {
    await deleteLibreChatConversation(ref, conversationId);
    return;
  }
  final api = _readProvider(ref, apiServiceProvider);
  if (api == null) throw Exception('No API service available');
  // Revoke first: a thrown DELETE can still mean the server committed and
  // only its response was lost. A crash must not leave replayable proof for
  // a remotely deleted conversation. Do not restore proof based on an HTTP
  // status: 404 already means the chat is absent, while an auth-looking
  // response may come from an intermediary after an ambiguous upstream
  // outcome. Losing safe continuity is preferable to authorizing replay
  // against a deleted or later-reused conversation id.
  await forgetMixedHermesConversationProvenance(
    ref,
    conversation:
        chat ??
        withChatStorageProvenance(
          Conversation(
            id: identity.rawId,
            title: '',
            createdAt: DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
            updatedAt: DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
          ),
          ChatStorageKind.openWebUi,
        ),
  );
  await api.deleteConversation(identity.rawId);
  _readProvider(
    ref,
    conversationsProvider.notifier,
  ).removeConversation(conversationId);
}

Conversation? _openConversationFor(dynamic ref, String conversationId) {
  final active = _readProvider(ref, activeConversationProvider);
  return _activeConversationMatchesSelection(active, conversationId)
      ? active
      : null;
}

// Pin/Unpin conversation
Future<void> pinConversation(
  dynamic ref,
  String conversationId,
  bool pinned,
) async {
  final identity = ChatStorageIdentity.parse(conversationId);
  final rawId = identity.rawId;
  final localConversation = _listedConversationForSelection(
    ref,
    conversationId,
  );
  if (_isLibreChatSelection(conversationId, localConversation)) {
    await _writeLibreChatEnvelope(ref, conversationId, pinned: pinned);
    return;
  }
  if (identity.storage == ChatStorageKind.directLocal ||
      isDirectLocalConversation(localConversation)) {
    final locks = _readProvider(ref, chatLocksProvider);
    final db = _readProvider(ref, directLocalDatabaseProvider);
    await locks.runExclusive(
      rawId,
      () => db.chatsDao.updateLocalOnlyEnvelope(
        rawId,
        pinned: Value(pinned),
        updatedAt: Value(DateTime.now().millisecondsSinceEpoch ~/ 1000),
      ),
    );
    _readProvider(ref, conversationsProvider.notifier).updateConversation(
      conversationId,
      (conversation) =>
          conversation.copyWith(pinned: pinned, updatedAt: DateTime.now()),
      alreadyStored: true,
    );
    final active = _readProvider(ref, activeConversationProvider);
    if (_activeConversationMatchesSelection(active, conversationId)) {
      _readProvider(
        ref,
        activeConversationProvider.notifier,
      ).set(active!.copyWith(pinned: pinned));
    }
    return;
  }
  try {
    final api = _readProvider(ref, apiServiceProvider);
    if (api == null) throw Exception('No API service available');
    // The account's database as asked, whatever account is in charge once
    // the server answers.
    final db = _readProvider(ref, appDatabaseProvider);
    final locks = _readProvider(ref, chatLocksProvider);
    // The lease keeps that database open through an account switch until
    // the pin the server took is stored in it.
    final lease = db == null
        ? null
        : _readProvider(ref, databaseManagerProvider).tryAcquireLease(db);
    try {
      await api.pinConversation(rawId, pinned);
      // The pin a queued update would put back (after a folder move cleared
      // it) is the one the server took last, listed here or not.
      if (db != null) {
        await locks.runExclusive(
          rawId,
          () => db.chatsDao.updateEnvelope(rawId, pinned: Value(pinned)),
        );
      }
    } finally {
      await lease?.release();
    }

    _readProvider(
      ref,
      conversationsProvider.notifier,
    ).updateConversationFromRemote(
      conversationId,
      (conversation) =>
          conversation.copyWith(pinned: pinned, updatedAt: DateTime.now()),
    );

    // Refresh conversations list to reflect the change
    refreshConversationsCache(ref);

    // Update active conversation if it's the one being pinned
    final activeConversation = _readProvider(ref, activeConversationProvider);
    if (_activeConversationMatchesSelection(
      activeConversation,
      conversationId,
    )) {
      _readProvider(
        ref,
        activeConversationProvider.notifier,
      ).set(activeConversation!.copyWith(pinned: pinned));
    }
  } catch (e) {
    DebugLogger.log(
      'Error ${pinned ? 'pinning' : 'unpinning'} conversation: $e',
      scope: 'chat/providers',
    );
    rethrow;
  }
}

/// Marks an Open WebUI chat unread, as the web sidebar's "Mark as unread"
/// does. The dot shows at once; if the server refuses, the earlier read time
/// comes back unless the chat was read again meanwhile.
Future<void> markConversationUnread(dynamic ref, String conversationId) async {
  final identity = ChatStorageIdentity.parse(conversationId);
  final rawId = identity.rawId;
  final localConversation = _listedConversationForSelection(
    ref,
    conversationId,
  );
  if (identity.storage == ChatStorageKind.directLocal ||
      isDirectLocalConversation(localConversation)) {
    throw StateError('On-device chats have no server read state.');
  }
  final api = _readProvider(ref, apiServiceProvider);
  if (api == null) throw Exception('No API service available');
  // Held for the whole request: a late answer must settle the account the
  // chat was marked in, not whichever one is active by then. The lease keeps
  // that database open through an account switch until it has.
  final db = _readProvider(ref, appDatabaseProvider);
  if (db == null) throw StateError('No chat database for this account.');
  // Read before the first await: the caller's ref may be disposed by then.
  final conversations = _readProvider(ref, conversationsProvider.notifier);
  final lease = _readProvider(ref, databaseManagerProvider).tryAcquireLease(db);
  try {
    final previous = await db.chatsDao.markUnread(rawId);
    // Every stored mark reaches finishUnread, or later lists stay blocked
    // from this chat's read state.
    var refused = true;
    Object? shown;
    try {
      shown = conversations.showConversationUnread(conversationId);
      conversations.refreshFolderConversations();
      await _inReadStateOrder(
        ref,
        db,
        api,
        (client) => client.markConversationUnread(rawId),
      );
      refused = false;
    } catch (e) {
      DebugLogger.log(
        'Error marking conversation unread: $e',
        scope: 'chat/providers',
      );
      rethrow;
    } finally {
      try {
        await db.chatsDao.finishUnread(
          rawId,
          refused: refused,
          previous: previous,
        );
        if (refused) {
          conversations
            ..forgetConversationUnread(shown)
            ..refreshFolderConversations();
        }
      } catch (error, stackTrace) {
        DebugLogger.error(
          'unread-finish-failed',
          scope: 'chat/providers',
          error: error,
          stackTrace: stackTrace,
          data: {'id': rawId},
        );
      }
    }
  } finally {
    await lease?.release();
  }
}

/// Each account's read-state writes to its server (Mark All as Read, Mark
/// as Unread): each runs once the one before it has settled, whatever its
/// outcome, so the server takes them in the order they were pressed (an
/// unread mark sent after a bulk read can't land first and be read over).
/// Kept by the account's database, which stays the same while the account
/// is signed in; its client does not (a renewed token or a changed header
/// builds another).
final _readStateWrites = Expando<Future<void>>('readStateWrites');

Future<T> _inReadStateOrder<T>(
  dynamic ref,
  AppDatabase account,
  ApiService pressed,
  Future<T> Function(ApiService client) write,
) {
  final before = _readStateWrites[account] ?? Future<void>.value();
  final run = before.then(
    (_) => write(_readStateClient(ref, account, pressed)),
  );
  _readStateWrites[account] = run.then<void>((_) {}, onError: (_) {});
  return run;
}

/// The client a read-state write goes out on when its turn comes: the one
/// it was pressed on, or, once the provider has retired that one (it closes
/// a replaced client to new requests), the account's current one. With the
/// account gone by then, the write fails as a refused one does.
ApiService _readStateClient(
  dynamic ref,
  AppDatabase account,
  ApiService pressed,
) {
  if (!pressed.isDisposed) return pressed;
  final current = _readProvider(ref, apiServiceProvider);
  if (current == null ||
      !identical(_readProvider(ref, appDatabaseProvider), account)) {
    throw StateError('The account left before its read state was sent.');
  }
  return current;
}

/// Whether Mark All as Read can be done for the account in charge: a
/// LibreChat account's or on-device chats keep their read state here; an
/// Open WebUI server keeps it from 0.11.0, as for Mark as Unread
/// ([chatMarkUnreadSupportedProvider]).
bool markAllConversationsReadOffered(dynamic ref) {
  if (_libreChatInCharge(ref)) return true;
  if (_readProvider(ref, apiServiceProvider) == null) return true;
  return _readProvider(ref, chatMarkUnreadSupportedProvider);
}

bool _libreChatInCharge(dynamic ref) =>
    _readProvider(ref, primaryAccountKindProvider) ==
    PrimaryAccountKind.libreChat;

/// Mark All as Read for the account in charge, as Open WebUI's chat list
/// menu does: its active chats read, each through its own date. The
/// boundary is taken before the server is asked, so the device's own write
/// does not read news stored meanwhile (whether that news ends read follows
/// the server), and a mark of unread made meanwhile stays
/// ([ChatsDao.markAllRead]).
/// Open WebUI's server reads its own first (`POST /api/v1/chats/read`); a
/// refused one marks nothing here. A LibreChat account's chats and
/// on-device chats keep their read state here alone.
Future<void> markAllConversationsRead(dynamic ref) async {
  if (_libreChatInCharge(ref)) {
    final db = _readProvider(ref, libreChatDatabaseProvider);
    if (db == null) throw StateError('No chat database for this account.');
    await db.chatsDao.markAllRead(await db.chatsDao.allReadBoundary());
    return;
  }
  final api = _readProvider(ref, apiServiceProvider);
  if (api == null) {
    final db = _readProvider(ref, directLocalDatabaseProvider);
    await db.chatsDao.markAllRead(await db.chatsDao.allReadBoundary());
    return;
  }
  // Held for the whole request, as for a mark of unread: a late answer
  // settles the account it was asked for.
  final db = _readProvider(ref, appDatabaseProvider);
  if (db == null) throw StateError('No chat database for this account.');
  // The account's own chats only, as the server reads them: with no
  // signed-in user known yet (a session still loading), nothing is asked.
  final ownerId = _readProvider(ref, currentUserProvider2)?.id;
  if (ownerId == null) {
    throw StateError('No signed-in user for this account yet.');
  }
  final lease = _readProvider(ref, databaseManagerProvider).tryAcquireLease(db);
  try {
    final boundary = await db.chatsDao.allReadBoundary(ownerId: ownerId);
    await _inReadStateOrder(
      ref,
      db,
      api,
      (client) => client.markAllConversationsRead(),
    );
    await db.chatsDao.markAllRead(boundary);
  } finally {
    await lease?.release();
  }
}

/// Whether Mark All as Read's [error] may pass if asked again: the server
/// could not be reached, did not answer in time, or failed (5xx).
bool markAllConversationsReadRetryable(Object error) {
  if (error is! DioException) return false;
  final status = error.response?.statusCode;
  return status == null || status >= 500;
}

/// Archives (or unarchives) the Open WebUI chat [conversationId] by [send],
/// the server's write, and leaves the chat on screen once the server has
/// taken an archive: the open chat stays until then, so a refused one is left
/// as it was, picks and all, with nothing to put back and no blank composer
/// standing in for it meanwhile. Another chat opened or started meanwhile,
/// with picks of its own, is left alone, and so is the same chat opened under
/// another account or server. The sidebar's archive and a native screen's
/// (`chats.setArchived`) both go through it.
Future<void> archiveOpenWebUiConversation(
  dynamic ref,
  String conversationId,
  bool archived,
  Future<void> Function() send,
) async {
  final shown = _readProvider(ref, activeConversationProvider);
  final ChatMutationOwnerToken? owner =
      archived && _activeConversationMatchesSelection(shown, conversationId)
      ? captureChatMutationOwner(ref, shown)
      : null;
  await send();
  if (owner == null || !chatMutationTokenStillActive(ref, owner)) return;
  clearSelectedFiltersForConversationBoundary(ref);
  _readProvider(ref, activeConversationProvider.notifier).clear();
  _readProvider(ref, chatMessagesProvider.notifier).clearMessages();
}

// Archive/Unarchive conversation
Future<void> archiveConversation(
  dynamic ref,
  String conversationId,
  bool archived,
) async {
  final identity = ChatStorageIdentity.parse(conversationId);
  final rawId = identity.rawId;
  final api = _readProvider(ref, apiServiceProvider);
  final activeConversation = _readProvider(ref, activeConversationProvider);
  final listedConversation = _listedConversationForSelection(
    ref,
    conversationId,
  );
  if (_isLibreChatSelection(conversationId, listedConversation)) {
    await _writeLibreChatEnvelope(ref, conversationId, archived: archived);
    return;
  }
  if (identity.storage == ChatStorageKind.directLocal ||
      isDirectLocalConversation(listedConversation)) {
    final locks = _readProvider(ref, chatLocksProvider);
    final db = _readProvider(ref, directLocalDatabaseProvider);
    await locks.runExclusive(
      rawId,
      () => db.chatsDao.updateLocalOnlyEnvelope(
        rawId,
        archived: Value(archived),
        updatedAt: Value(DateTime.now().millisecondsSinceEpoch ~/ 1000),
      ),
    );
    _readProvider(ref, conversationsProvider.notifier).updateConversation(
      conversationId,
      (conversation) =>
          conversation.copyWith(archived: archived, updatedAt: DateTime.now()),
      alreadyStored: true,
    );
    if (_activeConversationMatchesSelection(
      activeConversation,
      conversationId,
    )) {
      if (archived) {
        clearSelectedFiltersForConversationBoundary(ref);
        _readProvider(ref, activeConversationProvider.notifier).clear();
        _readProvider(ref, chatMessagesProvider.notifier).clearMessages();
      } else {
        _readProvider(
          ref,
          activeConversationProvider.notifier,
        ).set(activeConversation!.copyWith(archived: false));
      }
    }
    return;
  }

  try {
    if (api == null) throw Exception('No API service available');

    await archiveOpenWebUiConversation(
      ref,
      conversationId,
      archived,
      () => api.archiveConversation(rawId, archived),
    );

    _readProvider(
      ref,
      conversationsProvider.notifier,
    ).updateConversationFromRemote(
      conversationId,
      (conversation) =>
          conversation.copyWith(archived: archived, updatedAt: DateTime.now()),
    );

    // Refresh conversations list to reflect the change
    refreshConversationsCache(ref);
  } catch (e) {
    DebugLogger.log(
      'Error ${archived ? 'archiving' : 'unarchiving'} conversation: $e',
      scope: 'chat/providers',
    );
    rethrow;
  }
}

// Share conversation
Future<String?> shareConversation(dynamic ref, String conversationId) async {
  _requireNotLibreChat(conversationId);
  try {
    final api = _readProvider(ref, apiServiceProvider);
    if (api == null) throw Exception('No API service available');
    final rawId = ChatStorageIdentity.parse(conversationId).rawId;

    final shareId = await api.shareConversation(rawId);
    if (!identical(_readProvider(ref, apiServiceProvider), api)) return shareId;

    _readProvider(
      ref,
      conversationsProvider.notifier,
    ).updateConversationFromRemote(
      conversationId,
      (Conversation conversation) =>
          conversation.copyWith(shareId: shareId, updatedAt: DateTime.now()),
    );

    // Refresh conversations list to reflect the change
    refreshConversationsCache(ref);

    final activeConversation = _readProvider(ref, activeConversationProvider);
    if (activeConversation != null &&
        conversationMatchesScopedId(activeConversation, conversationId)) {
      _readProvider(
        ref,
        activeConversationProvider.notifier,
      ).set(activeConversation.copyWith(shareId: shareId));
    }

    return shareId;
  } catch (e) {
    DebugLogger.log('Error sharing conversation: $e', scope: 'chat/providers');
    rethrow;
  }
}

Future<void> deleteSharedConversation(
  dynamic ref,
  String conversationId,
) async {
  _requireNotLibreChat(conversationId);
  try {
    final api = _readProvider(ref, apiServiceProvider);
    if (api == null) throw Exception('No API service available');
    final rawId = ChatStorageIdentity.parse(conversationId).rawId;

    await api.deleteSharedConversation(rawId);
    if (!identical(_readProvider(ref, apiServiceProvider), api)) return;

    _readProvider(
      ref,
      conversationsProvider.notifier,
    ).updateConversationFromRemote(
      conversationId,
      (Conversation conversation) =>
          conversation.copyWith(shareId: null, updatedAt: DateTime.now()),
    );

    refreshConversationsCache(ref);

    final activeConversation = _readProvider(ref, activeConversationProvider);
    if (activeConversation != null &&
        conversationMatchesScopedId(activeConversation, conversationId)) {
      _readProvider(
        ref,
        activeConversationProvider.notifier,
      ).set(activeConversation.copyWith(shareId: null));
    }
  } catch (e) {
    DebugLogger.log(
      'Error deleting shared conversation link: $e',
      scope: 'chat/providers',
    );
    rethrow;
  }
}

// Clone conversation
Future<void> cloneConversation(dynamic ref, String conversationId) async {
  _requireNotLibreChat(conversationId);
  try {
    final api = _readProvider(ref, apiServiceProvider);
    if (api == null) throw Exception('No API service available');

    final clonedConversation = await api.cloneConversation(conversationId);

    // Set the cloned conversation as active
    clearSelectedFiltersForConversationBoundary(ref);
    _readProvider(
      ref,
      activeConversationProvider.notifier,
    ).set(clonedConversation);
    // Load messages through the listener mechanism
    // The ChatMessagesNotifier will automatically load messages when activeConversation changes

    // Refresh conversations list to show the new conversation
    _readProvider(ref, conversationsProvider.notifier).upsertConversation(
      clonedConversation.copyWith(updatedAt: DateTime.now()),
      trustFolderConversation:
          clonedConversation.folderId != null &&
          clonedConversation.folderId!.isNotEmpty,
    );
    refreshConversationsCache(ref);
  } catch (e) {
    DebugLogger.log('Error cloning conversation: $e', scope: 'chat/providers');
    rethrow;
  }
}
