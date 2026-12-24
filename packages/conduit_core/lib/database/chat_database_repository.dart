import 'dart:async';
import 'dart:math';

import 'package:conduit_core/features/librechat/services/librechat_provenance.dart';
import 'package:conduit_core/models/conversation.dart';

import 'app_database.dart';
import 'daos/chats_dao.dart';
import 'daos/search_dao.dart';
import 'mappers/chat_blob_mapper.dart';
import 'mappers/conversation_assembler.dart';
import 'models/chat_transcript_window.dart';

import 'package:meta/meta.dart';

/// The database that owns a chat.
///
/// Keeping provenance beside list/search results is important because a
/// direct-local chat id can legally collide with an Open WebUI chat id.
///
/// [openWebUi] and [libreChat] are account databases. At most one of them is
/// open at a time -- the one of the account that owns the Chats tab -- and
/// each is kept in step with its own server. [directLocal] belongs to the
/// device.
enum ChatStorageKind { openWebUi, directLocal, libreChat }

/// A conversation selection that retains both its externally meaningful raw
/// id and, when known, the database that owns it.
///
/// [scopedId] is deliberately an app-internal transport value. It is safe to
/// use as a Riverpod family argument or widget key, but callers must use
/// [rawId] for database and network operations. Scoped values are transient:
/// they intentionally cannot be decoded by a later app runtime.
class ChatStorageIdentity {
  const ChatStorageIdentity({required this.rawId, this.storage});

  final String rawId;
  final ChatStorageKind? storage;

  // Only this runtime can mint a decodable scoped selection. A fixed marker
  // still lets a backend id imitate the transport envelope, so include a
  // versioned nonce in the prefix. It uses platform entropy when available and
  // a process-local uniqueness fallback on runtimes without a secure RNG.
  // Scoped ids never cross the database/API boundary and are not persisted;
  // after restart an old scoped-looking value safely remains a raw backend id.
  static const String _scopedVersionPrefix = 'conduit-chat://scoped/v1/';
  static final String _scopedPrefix =
      '$_scopedVersionPrefix${_createRuntimeNonce()}/';
  static int _fallbackNonceSequence = 0;

  static String _createRuntimeNonce({
    Random Function()? secureRandomFactory,
    Random Function(int seed)? fallbackRandomFactory,
  }) {
    try {
      return _nonceFromRandom((secureRandomFactory ?? Random.secure)());
    } on UnsupportedError {
      // Some embedded runtimes expose no OS entropy. Scoped ids remain local
      // to this runtime, so combine clock, object identity, and a monotonic
      // sequence to keep the fallback distinct without failing navigation.
      final seed =
          DateTime.now().microsecondsSinceEpoch ^
          identityHashCode(Object()) ^
          ++_fallbackNonceSequence;
      final fallback = fallbackRandomFactory ?? (seed) => Random(seed);
      return _nonceFromRandom(fallback(seed));
    }
  }

  static String _nonceFromRandom(Random random) {
    return List<int>.generate(
      16,
      (_) => random.nextInt(256),
      growable: false,
    ).map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();
  }

  @visibleForTesting
  static String debugCreateRuntimeNonce({
    required Random Function() secureRandomFactory,
    required Random Function(int seed) fallbackRandomFactory,
  }) => _createRuntimeNonce(
    secureRandomFactory: secureRandomFactory,
    fallbackRandomFactory: fallbackRandomFactory,
  );

  factory ChatStorageIdentity.parse(String value) {
    if (!value.startsWith(_scopedPrefix)) {
      return ChatStorageIdentity(rawId: value);
    }

    final remainder = value.substring(_scopedPrefix.length);
    final separator = remainder.indexOf('/');
    if (separator <= 0 || separator == remainder.length - 1) {
      return ChatStorageIdentity(rawId: value);
    }
    final storageName = remainder.substring(0, separator);
    ChatStorageKind? storage;
    for (final candidate in ChatStorageKind.values) {
      if (candidate.name == storageName) {
        storage = candidate;
        break;
      }
    }
    if (storage == null) {
      return ChatStorageIdentity(rawId: value);
    }

    try {
      return ChatStorageIdentity(
        rawId: Uri.decodeComponent(remainder.substring(separator + 1)),
        storage: storage,
      );
    } on FormatException {
      return ChatStorageIdentity(rawId: value);
    }
  }

  String get scopedId {
    final owner = storage;
    if (owner == null) return rawId;
    return '$_scopedPrefix${owner.name}/${Uri.encodeComponent(rawId)}';
  }
}

/// Reserved [Conversation.metadata] key carrying storage provenance through
/// existing providers and widgets that traffic only in Conversation.
const String kChatStorageKindMetadataKey = 'conduit.chatStorageKind';

/// Returns a copy annotated with its owning chat store. Existing metadata is
/// preserved verbatim.
Conversation annotateConversationStorage(
  Conversation conversation,
  ChatStorageKind storage,
) {
  return conversation.copyWith(
    metadata: <String, dynamic>{
      ...conversation.metadata,
      kChatStorageKindMetadataKey: storage.name,
    },
  );
}

/// A full load from [storage], annotated with where it lives and, for a
/// LibreChat account's database, its trusted LibreChat provenance.
Conversation _withProvenance(
  Conversation conversation,
  ChatStorageKind storage,
) {
  final annotated = annotateConversationStorage(conversation, storage);
  return storage == ChatStorageKind.libreChat
      ? stampLibreChatProvenance(annotated)
      : annotated;
}

/// Reads storage provenance previously written by
/// [annotateConversationStorage]. Unknown values remain unclaimed so a caller
/// can safely fall back to [ChatDatabaseRepository.resolveChat].
ChatStorageKind? chatStorageFromConversation(Conversation conversation) {
  final value = conversation.metadata[kChatStorageKindMetadataKey];
  for (final storage in ChatStorageKind.values) {
    if (value == storage.name) return storage;
  }
  return null;
}

/// Where a newly-created direct-provider chat should be persisted.
enum DirectChatSyncPreference {
  /// The chat never enters the Open WebUI outbox.
  localOnly,

  /// Use the active Open WebUI database when one exists, otherwise fall back
  /// to the always-available direct-local database.
  syncWithOpenWebUiWhenAvailable,
}

/// A database together with the provenance callers must retain for later
/// reads and writes.
class ChatDatabaseLocation {
  const ChatDatabaseLocation({required this.storage, required this.database});

  final ChatStorageKind storage;
  final AppDatabase database;

  bool get isLocalOnly => storage == ChatStorageKind.directLocal;
}

/// Resolves the live chat that durably owns one exact message placeholder.
///
/// The source chat, remap proof, destination chat, and message row are read in
/// one database snapshot. A tombstone is never an owner, and a remap is usable
/// only when the expected message (including its role) moved with the chat.
/// This is shared by direct and Open WebUI completion paths so their recovery
/// rules cannot drift.
Future<String?> resolveDurableChatMessageOwner(
  AppDatabase database, {
  required String recordedChatId,
  required String messageId,
  required String expectedRole,
}) {
  return database.transaction(() async {
    final source = await database.chatsDao.getChat(recordedChatId);
    if (source != null) {
      if (source.deleted) return null;
      final recorded = await database.messagesDao.getMessage(
        recordedChatId,
        messageId,
      );
      return recorded?.role == expectedRole ? recordedChatId : null;
    }

    final target = await database.syncMetaDao.getChatRemapTarget(
      recordedChatId,
    );
    if (target == null || target.isEmpty || target == recordedChatId) {
      return null;
    }
    final destination = await database.chatsDao.getChat(target);
    if (destination == null || destination.deleted) return null;
    final moved = await database.messagesDao.getMessage(target, messageId);
    return moved?.role == expectedRole ? target : null;
  });
}

/// A narrow conversation-list row annotated with its owning database.
class LocatedChatListEntry {
  const LocatedChatListEntry({required this.storage, required this.entry});

  final ChatStorageKind storage;
  final ChatListEntry entry;

  /// Collision-free identity for UI keys and selections.
  String get scopedId =>
      ChatStorageIdentity(rawId: entry.id, storage: storage).scopedId;

  /// Maps the narrow row into the existing Conversation summary shape while
  /// retaining database provenance in metadata.
  Conversation toConversation() =>
      annotateConversationStorage(conversationFromListEntry(entry), storage);
}

/// A full conversation annotated with its owning database.
class LocatedConversation {
  const LocatedConversation({
    required this.location,
    required this.conversation,
  });

  final ChatDatabaseLocation location;
  final Conversation conversation;

  /// Ensures provenance is present even for wrappers constructed outside the
  /// repository.
  Conversation get withStorageMetadata =>
      annotateConversationStorage(conversation, location.storage);
}

/// A bounded active-branch conversation annotated with its durable owner.
class LocatedConversationWindow {
  const LocatedConversationWindow({
    required this.location,
    required this.conversation,
    required this.rowWindow,
  });

  final ChatDatabaseLocation location;
  final Conversation conversation;
  final MessageRowWindow rowWindow;
}

/// A full-text-search hit annotated with its owning database.
class LocatedSearchHit {
  const LocatedSearchHit({required this.storage, required this.hit});

  final ChatStorageKind storage;
  final SearchHit hit;

  String get scopedId =>
      ChatStorageIdentity(rawId: hit.chatId, storage: storage).scopedId;

  Conversation toConversation() =>
      annotateConversationStorage(conversationFromSearchHit(hit), storage);
}

/// Raised when an unscoped chat id exists in more than one database.
///
/// Callers navigating from [LocatedChatListEntry] should always pass its
/// [LocatedChatListEntry.storage], which makes resolution deterministic.
class AmbiguousChatStorageException implements Exception {
  const AmbiguousChatStorageException(this.chatId);

  final String chatId;

  @override
  String toString() =>
      'AmbiguousChatStorageException: "$chatId" exists in more than one chat '
      'store';
}

/// Resolves, loads, searches, and writes chats across the active account
/// database (Open WebUI or LibreChat) and the permanent direct-local database.
///
/// This repository deliberately does not own any database lifecycle. The
/// Riverpod providers in `database_provider.dart` supply the currently active
/// account database (which may be absent) and the independently-lived local
/// direct database.
class ChatDatabaseRepository {
  ChatDatabaseRepository({
    required AppDatabase? openWebUiDatabase,
    required AppDatabase directLocalDatabase,
    AppDatabase? libreChatDatabase,
  }) : _openWebUiDatabase = openWebUiDatabase,
       _directLocalDatabase = directLocalDatabase,
       _libreChatDatabase = libreChatDatabase;

  final AppDatabase? _openWebUiDatabase;
  final AppDatabase _directLocalDatabase;
  final AppDatabase? _libreChatDatabase;

  bool get hasOpenWebUiDatabase => _openWebUiDatabase != null;

  bool get hasLibreChatDatabase => _libreChatDatabase != null;

  ChatDatabaseLocation get directLocalLocation => ChatDatabaseLocation(
    storage: ChatStorageKind.directLocal,
    database: _directLocalDatabase,
  );

  ChatDatabaseLocation? get openWebUiLocation {
    final database = _openWebUiDatabase;
    if (database == null) return null;
    return ChatDatabaseLocation(
      storage: ChatStorageKind.openWebUi,
      database: database,
    );
  }

  ChatDatabaseLocation? get libreChatLocation {
    final database = _libreChatDatabase;
    if (database == null) return null;
    return ChatDatabaseLocation(
      storage: ChatStorageKind.libreChat,
      database: database,
    );
  }

  /// The open account database: Open WebUI's or LibreChat's. Only one
  /// account owns the Chats tab at a time; Open WebUI wins in the moment a
  /// switch could leave both open.
  ChatDatabaseLocation? get _accountLocation =>
      openWebUiLocation ?? libreChatLocation;

  /// Every open store, account databases first.
  List<ChatDatabaseLocation> get _openLocations => [
    ?openWebUiLocation,
    ?libreChatLocation,
    directLocalLocation,
  ];

  /// Returns the requested store, throwing only when an account store was
  /// explicitly requested while that account's database is not open.
  ChatDatabaseLocation locationFor(ChatStorageKind storage) {
    switch (storage) {
      case ChatStorageKind.directLocal:
        return directLocalLocation;
      case ChatStorageKind.openWebUi:
        return openWebUiLocation ??
            (throw StateError('No active Open WebUI chat database'));
      case ChatStorageKind.libreChat:
        return libreChatLocation ??
            (throw StateError('No active LibreChat chat database'));
    }
  }

  /// Chooses storage for a new direct-provider chat. A missing backend never
  /// prevents chat creation: the sync preference degrades to local storage.
  ChatDatabaseLocation chooseForNewDirectChat(
    DirectChatSyncPreference preference,
  ) {
    return switch (preference) {
      DirectChatSyncPreference.localOnly => directLocalLocation,
      DirectChatSyncPreference.syncWithOpenWebUiWhenAvailable =>
        openWebUiLocation ?? directLocalLocation,
    };
  }

  /// Resolves a chat id to its owner. Supply [preferred] whenever provenance
  /// came from a list/search result. Without it, both stores are probed and a
  /// collision is reported rather than silently opening the wrong chat.
  Future<ChatDatabaseLocation?> resolveChat(
    String chatId, {
    ChatStorageKind? preferred,
  }) async {
    if (preferred != null) {
      final location = _locationForOrNull(preferred);
      if (location == null) return null;
      final row = await location.database.chatsDao.getChat(chatId);
      return row == null || row.deleted ? null : location;
    }

    final locations = _openLocations;
    final rows = await Future.wait([
      for (final location in locations)
        location.database.chatsDao.getChat(chatId),
    ]);
    ChatDatabaseLocation? owner;
    for (var index = 0; index < locations.length; index++) {
      final row = rows[index];
      if (row == null || row.deleted) continue;
      if (owner != null) throw AmbiguousChatStorageException(chatId);
      owner = locations[index];
    }
    return owner;
  }

  /// Whether [chatId] is stored here as deleted: a delete made on this
  /// device, which the server may not have heard of yet. In the store
  /// [within] alone when given: another store may hold a live chat of the
  /// same id.
  Future<bool> isDeletedHere(
    String chatId, {
    ChatDatabaseLocation? within,
  }) async {
    for (final location in within == null ? _openLocations : [within]) {
      final row = await location.database.chatsDao.getChat(chatId);
      if (row != null && row.deleted) return true;
    }
    return false;
  }

  /// Loads and assembles a full local conversation from the correct store.
  /// Returns null for a missing row or a server envelope whose body has not
  /// been materialized yet, allowing the caller to use its network fallback.
  Future<LocatedConversation?> loadConversation(
    String chatId, {
    ChatStorageKind? preferred,
    ConversationParseOffload? offload,
    bool Function(ChatDatabaseLocation location)? locationIsCurrent,
  }) async {
    final location = await resolveChat(chatId, preferred: preferred);
    if (location == null) return null;
    if (locationIsCurrent?.call(location) == false) return null;

    final chat = await location.database.chatsDao.getChat(chatId);
    if (locationIsCurrent?.call(location) == false) return null;
    if (chat == null || chat.deleted || !chat.bodySynced) return null;
    final messages = await location.database.messagesDao
        .getCompleteActiveBranchRows(chatId);
    if (locationIsCurrent?.call(location) == false) return null;
    final conversation = await assembleConversationGuarded(
      chat,
      messages,
      offload: offload,
    );
    if (locationIsCurrent?.call(location) == false) return null;
    return LocatedConversation(
      location: location,
      conversation: _withProvenance(conversation, location.storage),
    );
  }

  /// Loads only the latest active-branch window from the correct store.
  Future<LocatedConversationWindow?> loadConversationWindow(
    String chatId, {
    ChatStorageKind? preferred,
    int limit = kChatTranscriptPageSize,
    ConversationParseOffload? offload,
    bool Function(ChatDatabaseLocation location)? locationIsCurrent,
  }) async {
    final location = await resolveChat(chatId, preferred: preferred);
    if (location == null || locationIsCurrent?.call(location) == false) {
      return null;
    }
    final chat = await location.database.chatsDao.getChat(chatId);
    if (locationIsCurrent?.call(location) == false ||
        chat == null ||
        chat.deleted ||
        !chat.bodySynced) {
      return null;
    }
    final rowWindow = await location.database.messagesDao.getActiveBranchPage(
      chatId,
      limit: limit,
    );
    if (locationIsCurrent?.call(location) == false) return null;
    final conversation = await assembleConversationWindowGuarded(
      chat,
      rowWindow,
      offload: offload,
    );
    if (locationIsCurrent?.call(location) == false) return null;
    return LocatedConversationWindow(
      location: location,
      conversation: _withProvenance(conversation, location.storage),
      rowWindow: rowWindow,
    );
  }

  /// Watches the account database's and the direct-local narrow chat-list
  /// projections and emits one globally sorted list. No message body is
  /// selected by this path.
  Stream<List<LocatedChatListEntry>> watchMergedChatList({
    int? regularLimit,
    int? archivedLimit,
  }) {
    final account = _accountLocation;
    if (account == null) {
      return watchDirectLocalChatList(
        regularLimit: regularLimit,
        archivedLimit: archivedLimit,
      );
    }
    final local = _directLocalDatabase.chatsDao.watchChatList(
      regularLimit: regularLimit,
      archivedLimit: archivedLimit,
    );

    return _combineChatLists(
      account.database.chatsDao.watchChatList(
        regularLimit: regularLimit,
        archivedLimit: archivedLimit,
      ),
      local,
      serverStorage: account.storage,
    ).map(
      (entries) => _applyMergedChatListLimits(
        entries,
        regularLimit: regularLimit,
        archivedLimit: archivedLimit,
      ),
    );
  }

  /// Watches the exact archived-row total across the account and
  /// direct-local stores.
  Stream<int> watchMergedArchivedChatCount() {
    final account = _accountLocation;
    if (account == null) {
      return watchDirectLocalArchivedChatCount();
    }
    return _combineIntSums(
      account.database.chatsDao.watchArchivedChatCount(),
      _directLocalDatabase.chatsDao.watchArchivedChatCount(),
    );
  }

  /// Watches only the app-owned direct-local chat list.
  ///
  /// Account isolation gates use this instead of subscribing to a closed or
  /// uncertified Open WebUI database and filtering its emissions afterward.
  Stream<List<LocatedChatListEntry>> watchDirectLocalChatList({
    int? regularLimit,
    int? archivedLimit,
  }) {
    return _directLocalDatabase.chatsDao
        .watchChatList(regularLimit: regularLimit, archivedLimit: archivedLimit)
        .map(
          (entries) => List.unmodifiable(
            _locatedList(ChatStorageKind.directLocal, entries),
          ),
        );
  }

  /// Watches the exact archived-row total in app-owned direct-local storage.
  Stream<int> watchDirectLocalArchivedChatCount() {
    return _directLocalDatabase.chatsDao.watchArchivedChatCount();
  }

  /// Searches both stores, merges by FTS relevance, then applies one global
  /// offset/limit. The local FTS index is built lazily because this database
  /// has no server-sync cycle to trigger the normal post-first-sync gate.
  Future<List<LocatedSearchHit>> searchMergedChats(
    String raw, {
    int limit = 50,
    int offset = 0,
    bool? archived,
  }) async {
    if (limit <= 0) return const [];
    final normalizedOffset = offset < 0 ? 0 : offset;
    final sourceLimit = normalizedOffset + limit;

    await _directLocalDatabase.buildFtsIfNeeded();
    final account = _accountLocation;
    final searches = <Future<List<SearchHit>>>[
      if (account != null)
        account.database.searchDao.search(
          raw,
          limit: sourceLimit,
          offset: 0,
          archived: archived,
        ),
      _directLocalDatabase.searchDao.search(
        raw,
        limit: sourceLimit,
        offset: 0,
        archived: archived,
      ),
    ];
    final results = await Future.wait(searches);
    final merged = <LocatedSearchHit>[];
    var resultIndex = 0;
    if (account != null) {
      merged.addAll(
        results[resultIndex++].map(
          (hit) => LocatedSearchHit(storage: account.storage, hit: hit),
        ),
      );
    }
    merged.addAll(
      results[resultIndex].map(
        (hit) =>
            LocatedSearchHit(storage: ChatStorageKind.directLocal, hit: hit),
      ),
    );
    merged.sort(compareSearchHits);
    return merged.skip(normalizedOffset).take(limit).toList(growable: false);
  }

  /// Searches one explicitly selected store. Online search uses this for the
  /// direct-local store because Open WebUI already supplies its own ranked
  /// server results; applying a merged local top-N first could otherwise let
  /// cached server rows consume the entire budget before any on-device hit is
  /// considered.
  Future<List<LocatedSearchHit>> searchChatsInStorage(
    String raw, {
    required ChatStorageKind storage,
    int limit = 50,
    int offset = 0,
    bool unsentOnly = false,
    bool? archived,
  }) async {
    if (limit <= 0) return const [];
    final normalizedOffset = offset < 0 ? 0 : offset;
    final location = _locationForOrNull(storage);
    if (location == null) return const [];
    if (storage == ChatStorageKind.directLocal) {
      await _directLocalDatabase.buildFtsIfNeeded();
    }
    final hits = await location.database.searchDao.search(
      raw,
      limit: limit,
      offset: normalizedOffset,
      unsentOnly: unsentOnly,
      archived: archived,
    );
    return hits
        .map((hit) => LocatedSearchHit(storage: storage, hit: hit))
        .toList(growable: false);
  }

  /// Persists a newly-created direct-provider chat. Local-only storage stays
  /// clean and enqueue-free. Open WebUI storage queues only a `createChat`
  /// sync operation; it never queues `requestCompletion`, because the direct
  /// provider already performed the completion.
  Future<void> persistNewDirectChat(
    ChatDatabaseLocation location,
    ChatRows rows, {
    String? openWebUiContentHash,
  }) {
    switch (location.storage) {
      case ChatStorageKind.directLocal:
        return location.database.chatsDao.upsertLocalOnlyChat(rows: rows);
      case ChatStorageKind.openWebUi:
        if (openWebUiContentHash == null || openWebUiContentHash.isEmpty) {
          throw ArgumentError.value(
            openWebUiContentHash,
            'openWebUiContentHash',
            'is required when a new direct chat will sync to Open WebUI',
          );
        }
        return location.database.chatsDao.insertLocalChatWithCreateOp(
          chat: rows.chat,
          messages: rows.messages,
          blobRows: rows,
          contentHash: openWebUiContentHash,
        );
      case ChatStorageKind.libreChat:
        throw StateError(_noDirectChatsInLibreChat);
    }
  }

  /// Persists messages produced by a direct-provider request. The Open WebUI
  /// path queues an ordinary chat update but explicitly never queues a
  /// completion request; the local path creates no outbox work at all.
  Future<void> persistDirectMessages(
    ChatDatabaseLocation location, {
    required String chatId,
    required List<MessageRowData> messages,
    String? currentMessageId,
    int? updatedAt,
  }) {
    switch (location.storage) {
      case ChatStorageKind.directLocal:
        return location.database.chatsDao.appendLocalOnlyMessages(
          chatId: chatId,
          messages: messages,
          currentMessageId: currentMessageId,
          updatedAt: updatedAt,
        );
      case ChatStorageKind.openWebUi:
        return location.database.chatsDao.appendMessagesWithUpdateOp(
          chatId: chatId,
          messages: messages,
          currentMessageId: currentMessageId,
          updatedAt: updatedAt,
          enqueueUpdate: true,
          enqueueCompletion: false,
        );
      case ChatStorageKind.libreChat:
        throw StateError(_noDirectChatsInLibreChat);
    }
  }

  /// A LibreChat chat only ever talks to LibreChat; Direct turns never write
  /// into its store.
  static const String _noDirectChatsInLibreChat =
      'Direct chats are never stored in a LibreChat database.';

  /// Resolves the current owner of a direct assistant placeholder after a
  /// possible Open WebUI `local:` -> server-id remap. This durable lookup closes
  /// the event-subscription race: the message row is rewritten atomically with
  /// its chat even if the in-memory remap event was emitted before a listener
  /// attached. A missing placeholder is followed only through the explicit
  /// remap committed by the id remapper, never by searching other chats for a
  /// matching message id.
  Future<String?> resolveCurrentChatIdForMessage(
    ChatDatabaseLocation location, {
    required String recordedChatId,
    required String messageId,
    required String expectedRole,
  }) => resolveDurableChatMessageOwner(
    location.database,
    recordedChatId: recordedChatId,
    messageId: messageId,
    expectedRole: expectedRole,
  );

  /// Returns the exact destination recorded by a committed chat remap.
  ///
  /// Both ends are validated against the owning database. A still-present
  /// source row means the remap has not committed for this entity (or the raw
  /// id has been reused), while a missing destination means recovery has no
  /// durable chat to mutate. This keeps the mapping from becoming an ABA-style
  /// redirect after deletion/recreation.
  Future<String?> resolveCommittedChatRemapTarget(
    ChatDatabaseLocation location, {
    required String recordedChatId,
  }) async {
    final database = location.database;
    return committedChatRemapTarget(database, recordedChatId);
  }

  ChatDatabaseLocation? _locationForOrNull(ChatStorageKind storage) {
    return switch (storage) {
      ChatStorageKind.openWebUi => openWebUiLocation,
      ChatStorageKind.directLocal => directLocalLocation,
      ChatStorageKind.libreChat => libreChatLocation,
    };
  }
}

/// The id [recordedChatId] has moved to in [database]: a live chat's, under
/// which its creation was committed. Null when it has not moved.
Future<String?> committedChatRemapTarget(
  AppDatabase database,
  String recordedChatId,
) => database.transaction(() async {
  final source = await database.chatsDao.getChat(recordedChatId);
  if (source != null) return null;

  final target = await database.syncMetaDao.getChatRemapTarget(recordedChatId);
  if (target == null || target.isEmpty || target == recordedChatId) {
    return null;
  }

  final destination = await database.chatsDao.getChat(target);
  return destination == null || destination.deleted ? null : target;
});

/// The id live chat [chatId] is stored under in [database] now: its own, or
/// the one it moved to. Null for one that is not stored, or [deleted] as far
/// as the store still tells. Read in one transaction, so a move committed
/// meanwhile hides the chat from neither read.
Future<({String? id, bool deleted})> storedChatIdNow(
  AppDatabase database,
  String chatId,
) => database.transaction(() async {
  final row = await database.chatsDao.getChat(chatId);
  if (row != null) {
    return (id: row.deleted ? null : chatId, deleted: row.deleted);
  }
  final id = await committedChatRemapTarget(database, chatId);
  final moved = await database.syncMetaDao.getChatRemapTarget(chatId) != null;
  return (id: id, deleted: id == null && moved);
});

List<LocatedChatListEntry> _locatedList(
  ChatStorageKind storage,
  List<ChatListEntry> entries,
) {
  return [
    for (final entry in entries)
      LocatedChatListEntry(storage: storage, entry: entry),
  ];
}

@visibleForTesting
Stream<List<LocatedChatListEntry>> debugCombineChatLists(
  Stream<List<ChatListEntry>> serverStream,
  Stream<List<ChatListEntry>> localStream, {
  ChatStorageKind serverStorage = ChatStorageKind.openWebUi,
}) => _combineChatLists(
  serverStream,
  localStream,
  serverStorage: serverStorage,
);

Stream<List<LocatedChatListEntry>> _combineChatLists(
  Stream<List<ChatListEntry>> serverStream,
  Stream<List<ChatListEntry>> localStream, {
  required ChatStorageKind serverStorage,
}) {
  late StreamController<List<LocatedChatListEntry>> controller;
  StreamSubscription<List<ChatListEntry>>? serverSubscription;
  StreamSubscription<List<ChatListEntry>>? localSubscription;
  List<ChatListEntry>? serverEntries;
  List<ChatListEntry>? localEntries;
  Timer? pendingEmission;
  var hasEmitted = false;

  void emitLatest() {
    if (controller.isClosed) return;
    final latestServer = serverEntries;
    final latestLocal = localEntries;
    if (latestServer == null || latestLocal == null) return;
    final merged = <LocatedChatListEntry>[
      ..._locatedList(serverStorage, latestServer),
      ..._locatedList(ChatStorageKind.directLocal, latestLocal),
    ]..sort(_compareListEntries);
    hasEmitted = true;
    controller.add(List.unmodifiable(merged));
  }

  void emitIfReady() {
    final currentServer = serverEntries;
    final currentLocal = localEntries;
    if (currentServer == null || currentLocal == null || controller.isClosed) {
      return;
    }
    if (!hasEmitted) {
      // The first complete pair is startup state, not a burst. Deliver it
      // without adding a frame of latency to the drawer's initial contents.
      emitLatest();
      return;
    }
    // Fixed-window trailing coalescing: retain the latest pair, but never
    // restart the timer. A conventional debounce can starve forever while a
    // sync continuously updates one of the stores.
    pendingEmission ??= Timer(const Duration(milliseconds: 16), () {
      pendingEmission = null;
      emitLatest();
    });
  }

  controller = StreamController<List<LocatedChatListEntry>>(
    onListen: () {
      serverSubscription = serverStream.listen((entries) {
        serverEntries = entries;
        emitIfReady();
      }, onError: controller.addError);
      localSubscription = localStream.listen((entries) {
        localEntries = entries;
        emitIfReady();
      }, onError: controller.addError);
    },
    onCancel: () async {
      pendingEmission?.cancel();
      await serverSubscription?.cancel();
      await localSubscription?.cancel();
    },
  );
  return controller.stream;
}

List<LocatedChatListEntry> _applyMergedChatListLimits(
  List<LocatedChatListEntry> entries, {
  required int? regularLimit,
  required int? archivedLimit,
}) {
  if (regularLimit == null && archivedLimit == null) return entries;

  final maxRegular = regularLimit == null ? null : max(0, regularLimit);
  final maxArchived = archivedLimit == null ? null : max(0, archivedLimit);
  var regularCount = 0;
  var archivedCount = 0;
  final limited = <LocatedChatListEntry>[];
  for (final located in entries) {
    final entry = located.entry;
    if (entry.pinned) {
      limited.add(located);
      continue;
    }
    if (entry.archived) {
      if (maxArchived == null || archivedCount < maxArchived) {
        limited.add(located);
        archivedCount++;
      }
      continue;
    }
    if (maxRegular == null || regularCount < maxRegular) {
      limited.add(located);
      regularCount++;
    }
  }
  return List.unmodifiable(limited);
}

Stream<int> _combineIntSums(Stream<int> first, Stream<int> second) {
  late StreamController<int> controller;
  StreamSubscription<int>? firstSubscription;
  StreamSubscription<int>? secondSubscription;
  int? firstValue;
  int? secondValue;
  var firstDone = false;
  var secondDone = false;

  void emitIfReady() {
    if (controller.isClosed || firstValue == null || secondValue == null) {
      return;
    }
    controller.add(firstValue! + secondValue!);
  }

  void closeIfBothDone() {
    if (!controller.isClosed && firstDone && secondDone) {
      unawaited(controller.close());
    }
  }

  controller = StreamController<int>(
    onListen: () {
      firstSubscription = first.listen(
        (value) {
          firstValue = value;
          emitIfReady();
        },
        onError: controller.addError,
        onDone: () {
          firstDone = true;
          closeIfBothDone();
        },
      );
      secondSubscription = second.listen(
        (value) {
          secondValue = value;
          emitIfReady();
        },
        onError: controller.addError,
        onDone: () {
          secondDone = true;
          closeIfBothDone();
        },
      );
    },
    onCancel: () async {
      await firstSubscription?.cancel();
      await secondSubscription?.cancel();
    },
  );
  return controller.stream;
}

int _compareListEntries(LocatedChatListEntry a, LocatedChatListEntry b) {
  final updated = b.entry.updatedAt.compareTo(a.entry.updatedAt);
  if (updated != 0) return updated;
  final id = a.entry.id.compareTo(b.entry.id);
  if (id != 0) return id;
  return a.storage.index.compareTo(b.storage.index);
}

/// The order [ChatDatabaseRepository.searchMergedChats] gives hits from
/// several stores: most relevant first.
int compareSearchHits(LocatedSearchHit a, LocatedSearchHit b) {
  final rank = a.hit.rank.compareTo(b.hit.rank);
  if (rank != 0) return rank;
  final updated = b.hit.updatedAt.compareTo(a.hit.updatedAt);
  if (updated != 0) return updated;
  final id = a.hit.chatId.compareTo(b.hit.chatId);
  if (id != 0) return id;
  return a.storage.index.compareTo(b.storage.index);
}
