/// Instrumented [SyncApiClient] over [FakeOpenWebUiServer] for pull-sync
/// unit tests (CDT-RFC-001 Phase 1, §12.2).
library;

import 'dart:async';
import 'dart:math' as math;

import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/sync/kept_replies.dart';
import 'package:conduit_core/sync/sync_api_client.dart';

import 'fake_open_webui_server.dart';

/// A current server: it keeps what a save leaves out.
mixin KeepsLeftOut {
  Future<bool> keepsAnswersLeftOut({bool again = false}) async => true;

  Future<bool> mergesMessageFields() async => true;
}

class FakeSyncApiClient implements SyncApiClient {
  FakeSyncApiClient(this.server);

  final FakeOpenWebUiServer server;

  // ---- failure injection ----
  /// 1-based main-list page numbers that throw.
  final Set<int> failChatListPages = <int>{};

  /// 1-based archived-list page numbers that throw.
  final Set<int> failArchivedListPages = <int>{};

  /// Chat ids whose [getChatRaw] throws.
  final Set<String> failChatIds = <String>{};

  /// Chat ids whose [getChatRaw] returns null (emulates a chat deleted
  /// between the list fetch and the body fetch — a 404 in production).
  final Set<String> nullChatIds = <String>{};

  /// §7.5 reconcile probe: ids whose [probeChatExists] reports "gone" via the
  /// vendored normal-user 401 NOT_FOUND (rather than a 404). The reconcile
  /// treats both 404 and 401 as gone.
  final Set<String> probe401GoneIds = <String>{};

  /// §7.5 reconcile probe: ids whose [probeChatExists] throws a transient
  /// (network/5xx) error, so the reconcile must SKIP (not purge) them.
  final Set<String> probeThrowIds = <String>{};

  /// Ids whose [probeChatExists] throws [ChatSeemsGone].
  final seemsGoneIds = <String>{};

  int probeChatExistsCalls = 0;

  /// §7.5 reconcile: ids hidden from BOTH list enumerations (main + archived)
  /// to model a pagination gap/race — the chat is still on the server (probe
  /// finds it) but missing from the page set, so the reconcile must NOT purge.
  final Set<String> hideFromListIds = <String>{};

  List<Map<String, dynamic>> _hide(List<Map<String, dynamic>> items) {
    if (hideFromListIds.isEmpty) return items;
    return [
      for (final item in items)
        if (!hideFromListIds.contains(item['id'])) item,
    ];
  }

  /// When set, [getPinnedChatIds] throws.
  bool failPinnedList = false;

  /// When set, [getArchivedChatCount] throws, as on a server without the
  /// route.
  bool failArchivedCount = false;

  /// When set, [getPinnedChatIds] runs it after the server answers and
  /// before the caller sees the answer, like a change made meanwhile.
  Future<void> Function()? whilePinnedListLoads;

  /// [whilePinnedListLoads] for [getArchivedChatCount].
  Future<void> Function()? whileArchivedCountLoads;

  /// When set, [getFoldersRaw] throws.
  bool failFolders = false;

  /// Mirrors a server-side 403: ([], false).
  bool foldersFeatureEnabled = true;

  /// Artificial latency inside [getChatRaw] (lets the pool fill up).
  Duration chatFetchDelay = Duration.zero;

  /// When set, every [getChatRaw] awaits this future before returning —
  /// lets a test hold a pull cycle open at a deterministic point.
  Future<void>? chatFetchGate;

  // ---- instrumentation ----
  int chatListPageRequests = 0;
  int archivedListPageRequests = 0;
  int pinnedListRequests = 0;
  int archivedCountRequests = 0;
  int foldersRequests = 0;

  /// Ids in the order [getChatRaw] calls STARTED.
  final List<String> chatFetchStarts = <String>[];
  int _activeChatFetches = 0;
  int maxConcurrentChatFetches = 0;

  @override
  Future<List<Map<String, dynamic>>> getChatListPage(int page) async {
    chatListPageRequests++;
    if (failChatListPages.contains(page)) {
      throw StateError('injected main list failure (page $page)');
    }
    return _hide(
      server.getChatList(page: page, includePinned: true, includeFolders: true),
    );
  }

  @override
  bool pagesChatsAsKnown = true;

  @override
  Future<List<Map<String, dynamic>>> getArchivedChatListPage(int page) async {
    archivedListPageRequests++;
    if (failArchivedListPages.contains(page)) {
      throw StateError('injected archived list failure (page $page)');
    }
    return _hide(server.getArchivedChatList(page: page));
  }

  @override
  SyncApiClient? ownedBy(AppDatabase db) => this;

  @override
  Future<Set<String>> getPinnedChatIds() async {
    pinnedListRequests++;
    if (failPinnedList) throw StateError('injected pinned list failure');
    final ids = server.getPinnedChatIds().toSet();
    final hook = whilePinnedListLoads;
    whilePinnedListLoads = null;
    await hook?.call();
    return ids;
  }

  @override
  Future<int?> getArchivedChatCount() async {
    archivedCountRequests++;
    if (failArchivedCount) throw StateError('injected archived count failure');
    final count = server.getArchivedChatCount();
    final hook = whileArchivedCountLoads;
    whileArchivedCountLoads = null;
    await hook?.call();
    return count;
  }

  @override
  Future<Map<String, dynamic>?> getChatRaw(String id) async {
    chatFetchStarts.add(id);
    _activeChatFetches++;
    maxConcurrentChatFetches = math.max(
      maxConcurrentChatFetches,
      _activeChatFetches,
    );
    try {
      if (chatFetchDelay > Duration.zero) {
        await Future<void>.delayed(chatFetchDelay);
      } else {
        // Yield so concurrent workers interleave like real I/O.
        await Future<void>.delayed(Duration.zero);
      }
      final gate = chatFetchGate;
      if (gate != null) {
        await gate;
      }
      if (failChatIds.contains(id)) {
        throw StateError('injected chat fetch failure ($id)');
      }
      if (nullChatIds.contains(id)) {
        return null;
      }
      return server.getChatById(id);
    } finally {
      _activeChatFetches--;
    }
  }

  @override
  Future<bool> probeChatExists(String id) async {
    probeChatExistsCalls++;
    await Future<void>.delayed(Duration.zero);
    if (probeThrowIds.contains(id)) {
      throw StateError('injected probe transient failure ($id)');
    }
    if (seemsGoneIds.contains(id)) throw const ChatSeemsGone();
    if (probe401GoneIds.contains(id)) {
      // Vendored normal-user not-ours 401 NOT_FOUND -> gone.
      return false;
    }
    // null (404) -> gone; a present record -> still exists.
    if (nullChatIds.contains(id)) return false;
    return server.getChatById(id) != null;
  }

  @override
  Future<(List<Map<String, dynamic>>, bool)> getFoldersRaw() async {
    foldersRequests++;
    if (failFolders) {
      throw StateError('injected folders failure');
    }
    if (!foldersFeatureEnabled) {
      return (const <Map<String, dynamic>>[], false);
    }
    return (server.getFolders(), true);
  }

  // ---- Phase 2 write extensions (thin pass-throughs over the fake server,
  //      mirroring the vendored toggle/merge/error truth) ----

  /// Set ids whose write throws a retryable transport error, to exercise the
  /// drainer's backoff path.
  final Set<String> failWriteIds = <String>{};

  /// Chat ids whose write throws a terminal [SyncTerminalException] (403),
  /// simulating a not-owner / no-permission server response.
  final Set<String> terminalWriteIds = <String>{};

  /// Called as a [deleteChat] is refused.
  void Function()? onDeleteRefused;

  int createChatCalls = 0;
  int updateChatCalls = 0;
  int deleteChatCalls = 0;

  /// When set, every [createChat] awaits this future before returning — lets a
  /// test hold a createChat op `inFlight` at a deterministic point (so a
  /// concurrent drain trigger can be exercised against a genuinely-in-flight
  /// op).
  Future<void>? createChatGate;

  /// Ids in the order [createChat] calls STARTED (records `__localId`).
  final List<String> createChatStarts = <String>[];

  void _maybeThrow(String id) {
    if (failWriteIds.contains(id)) {
      throw StateError('injected write failure ($id)');
    }
    if (terminalWriteIds.contains(id)) {
      throw const SyncTerminalException(statusCode: 403, message: 'forbidden');
    }
  }

  /// Called as each [createChat] starts.
  void Function()? onCreateChat;

  /// How many of the next [createChat] calls throw a retryable transport
  /// error.
  int failCreateChats = 0;

  @override
  Future<Map<String, dynamic>> createChat(
    Map<String, dynamic> chatBlob, {
    String? folderId,
  }) async {
    createChatCalls++;
    createChatStarts.add(chatBlob['__localId'] as String? ?? 'create');
    onCreateChat?.call();
    await Future<void>.delayed(Duration.zero);
    final gate = createChatGate;
    if (gate != null) {
      await gate;
    }
    if (failCreateChats > 0) {
      failCreateChats--;
      throw StateError('injected create failure');
    }
    try {
      return server.createChat(chatBlob, folderId: folderId);
    } on FakeOpenWebUiHttpException catch (e) {
      // As the real client: a refused folder is named.
      if (e.statusCode == 404 && folderId != null) {
        throw ChatFolderGoneException(folderId);
      }
      rethrow;
    }
  }

  /// Called with each [updateChat]'s blob as the push starts.
  void Function(String id, Map<String, dynamic> blob)? onUpdateChat;

  /// When set, every [updateChat] awaits this future before the server takes
  /// it — lets a test hold an updateChat op `inFlight`.
  Future<void>? updateChatGate;

  @override
  Future<Map<String, dynamic>?> updateChat(
    String id,
    Map<String, dynamic> fullBlob,
  ) async {
    updateChatCalls++;
    onUpdateChat?.call(id, fullBlob);
    await Future<void>.delayed(Duration.zero);
    final gate = updateChatGate;
    if (gate != null) {
      await gate;
    }
    _maybeThrow(id);
    return server.updateChat(id, fullBlob);
  }

  /// Chat ids whose stop fails, as when the connection drops.
  final Set<String> failChatStopIds = <String>{};

  /// Whether the server is one that keeps what a save leaves out.
  bool keepsLeftOut = true;

  /// What an earlier read of its version said, until it is asked again; null
  /// when that is still so.
  bool? rememberedAsKeeping;

  @override
  Future<bool> keepsAnswersLeftOut({bool again = false}) async {
    if (again) rememberedAsKeeping = null;
    return rememberedAsKeeping ?? keepsLeftOut;
  }

  /// Whether the server is one that also keeps the fields a message leaves out.
  bool mergesFields = true;

  @override
  Future<bool> mergesMessageFields() async {
    try {
      return mergesFields && await keepsAnswersLeftOut(again: true);
    } catch (_) {
      return false;
    }
  }

  @override
  Future<List<String>> getChatTaskIds(String chatId) async {
    await Future<void>.delayed(Duration.zero);
    return server.getTaskIdsByChat(chatId);
  }

  @override
  Future<String?> sessionUserId() async => FakeOpenWebUiServer.userId;

  @override
  Future<void> stopChatTasks(String chatId) async {
    await Future<void>.delayed(Duration.zero);
    if (failChatStopIds.contains(chatId)) {
      throw StateError('injected chat stop failure ($chatId)');
    }
    server.stopTasksByChat(chatId);
  }

  @override
  Future<bool> deleteChat(String id) async {
    deleteChatCalls++;
    await Future<void>.delayed(Duration.zero);
    try {
      _maybeThrow(id);
    } on SyncTerminalException {
      onDeleteRefused?.call();
      rethrow;
    }
    return server.deleteChat(id);
  }

  @override
  Future<void> deleteChatMessages(
    String chatId,
    List<String> messageIds,
  ) => deleteKeepingReplies(
    messageIds,
    read: () => getChatRaw(chatId),
    write: (chat) => updateChat(chatId, chat),
    delete: (id) => deleteEach(chatId, [id]),
    // One that doesn't keep them doesn't say its version either.
    keepsMessages: () async =>
        await keepsAnswersLeftOut(again: true) ? true : null,
    mergesFields: mergesMessageFields,
  );

  /// The server's own delete of each of [messageIds].
  Future<void> deleteEach(String chatId, List<String> messageIds) async {
    for (final messageId in messageIds) {
      await Future<void>.delayed(Duration.zero);
      _maybeThrow(chatId);
      server.deleteChatMessage(chatId, messageId);
    }
  }

  @override
  Future<bool> getChatPinned(String id) async {
    try {
      return server.getChatPinned(id);
    } on FakeOpenWebUiHttpException {
      return false;
    }
  }

  @override
  Future<Map<String, dynamic>?> togglePin(String id) async {
    return server.togglePin(id);
  }

  @override
  Future<Map<String, dynamic>?> toggleArchive(String id) async {
    return server.toggleArchive(id);
  }

  @override
  Future<Map<String, dynamic>?> moveChatToFolder(
    String id,
    String? folderId,
  ) async {
    try {
      return server.moveChatToFolder(id, folderId);
    } on FakeOpenWebUiHttpException catch (e) {
      // As the real client: a folder that is gone answers 404, read as null.
      if (e.statusCode == 404) return null;
      rethrow;
    }
  }

  @override
  Future<Map<String, dynamic>> createFolder({
    required String name,
    String? parentId,
    Map<String, dynamic>? data,
    Map<String, dynamic>? meta,
  }) async {
    await Future<void>.delayed(Duration.zero);
    return server.createFolder(
      name: name,
      parentId: parentId,
      data: data,
      meta: meta,
    );
  }

  @override
  Future<Map<String, dynamic>?> updateFolder(
    String id, {
    String? name,
    Map<String, dynamic>? data,
    Map<String, dynamic>? meta,
  }) async {
    final exists = server.getFolders().any((folder) => folder['id'] == id);
    if (!exists) return null;
    server.updateFolder(id, name: name, data: data, meta: meta);
    return server.getFolders().firstWhere((folder) => folder['id'] == id);
  }

  @override
  Future<bool> updateFolderParent(String id, String? parentId) async {
    final exists = server.getFolders().any((folder) => folder['id'] == id);
    if (!exists) return false;
    server.updateFolderParent(id, parentId);
    return true;
  }

  /// Ids in the order [updateFolderExpanded] calls STARTED.
  final List<String> updateFolderExpandedStarts = <String>[];

  /// When set, every [updateFolderExpanded] awaits this future before it
  /// reaches the server, holding its op in flight.
  Future<void>? updateFolderExpandedGate;

  @override
  Future<bool> updateFolderExpanded(String id, bool isExpanded) async {
    updateFolderExpandedStarts.add(id);
    await Future<void>.delayed(Duration.zero);
    final gate = updateFolderExpandedGate;
    if (gate != null) await gate;
    _maybeThrow(id);
    final exists = server.getFolders().any((folder) => folder['id'] == id);
    if (!exists) return false;
    server.updateFolderExpanded(id, isExpanded);
    return true;
  }

  @override
  Future<bool> deleteFolder(String id, {bool deleteContents = false}) async {
    return server.deleteFolder(id, deleteContents: deleteContents);
  }

  // ---- Phase 5 NOTES (CDT-RFC-001 D-11, R-09) ----
  //
  // Thin pass-throughs over the fake server's note endpoints. Every emitted
  // `updated_at`/`created_at` is a raw server NANOSECOND value (the fake's note
  // clock), so note sync tests exercise the real ns path end-to-end and never
  // touch the chat (seconds) clock.

  /// Mirrors a server-side 401/403: ([], false) — notes feature disabled / no
  /// permission.
  bool notesFeatureEnabled = true;

  /// When set, [getNoteListRaw] throws (transient list failure -> pull aborts,
  /// note watermark stays frozen).
  bool failNoteList = false;

  /// Before 0.9 the list names no pins, and there is no pinned list.
  bool noteListNamesPins = true;

  /// When set, [getPinnedNoteIds] throws.
  bool failPinnedNotes = false;
  int pinnedNoteRequests = 0;

  /// When set, every [getNoteListRaw] awaits this future before returning.
  Future<void>? noteListGate;

  /// Note ids whose [getNoteRaw] throws (transient fetch failure).
  final Set<String> failNoteIds = <String>{};

  /// Note ids whose [getNoteRaw] returns null (server-deleted / not-ours -> a
  /// 404 in production).
  final Set<String> nullNoteIds = <String>{};

  /// Note ids whose write (create/update/delete/pin) throws a retryable
  /// transport error.
  final Set<String> failNoteWriteIds = <String>{};

  /// Note ids whose write throws a terminal [SyncTerminalException] (403).
  final Set<String> terminalNoteWriteIds = <String>{};

  /// Note ids whose detail read throws a 403 [SyncTerminalException], as the
  /// server answers once a recipient's read grant is revoked.
  final Set<String> forbiddenNoteReadIds = <String>{};

  int noteListRequests = 0;
  final List<int?> noteListPages = <int?>[];
  int createNoteCalls = 0;
  int updateNoteCalls = 0;
  int deleteNoteCalls = 0;
  int togglePinNoteCalls = 0;

  /// Note ids in the order [getNoteRaw] calls STARTED.
  final List<String> noteFetchStarts = <String>[];

  /// Patch maps passed to [updateNote], keyed by note id (last write wins).
  final Map<String, Map<String, dynamic>> lastNotePatch =
      <String, Map<String, dynamic>>{};

  /// Every patch passed to [updateNote], in order, including refused ones.
  final List<({String id, Map<String, dynamic> patch})> notePatches =
      <({String id, Map<String, dynamic> patch})>[];

  void _maybeThrowNote(String id) {
    if (failNoteWriteIds.contains(id)) {
      throw StateError('injected note write failure ($id)');
    }
    if (terminalNoteWriteIds.contains(id)) {
      throw const SyncTerminalException(statusCode: 403, message: 'forbidden');
    }
  }

  @override
  Future<(List<Map<String, dynamic>>, bool)> getNoteListRaw({int? page}) async {
    noteListRequests++;
    noteListPages.add(page);
    final gate = noteListGate;
    if (gate != null) {
      await gate;
    }
    if (failNoteList) {
      throw StateError('injected note list failure');
    }
    if (!notesFeatureEnabled) {
      return (const <Map<String, dynamic>>[], false);
    }
    final notes = server.getNotes(page: page);
    if (!noteListNamesPins) {
      return ([for (final note in notes) {...note}..remove('is_pinned')], true);
    }
    return (notes, true);
  }

  @override
  Future<Set<String>> getPinnedNoteIds() async {
    pinnedNoteRequests++;
    if (failPinnedNotes) throw StateError('injected pinned notes failure');
    return server.getPinnedNoteIds().toSet();
  }

  @override
  Future<Map<String, dynamic>?> getNoteRaw(String id) async {
    noteFetchStarts.add(id);
    await Future<void>.delayed(Duration.zero);
    if (failNoteIds.contains(id)) {
      throw StateError('injected note fetch failure ($id)');
    }
    if (forbiddenNoteReadIds.contains(id)) {
      throw const SyncTerminalException(statusCode: 403, message: 'forbidden');
    }
    if (nullNoteIds.contains(id)) {
      return null;
    }
    return server.getNoteById(id);
  }

  @override
  Future<Map<String, dynamic>> createNote({
    required String title,
    required Map<String, dynamic> data,
    Map<String, dynamic>? meta,
  }) async {
    createNoteCalls++;
    await Future<void>.delayed(Duration.zero);
    return server.createNote(title: title, data: data, meta: meta);
  }

  @override
  Future<Map<String, dynamic>?> updateNote(
    String id,
    Map<String, dynamic> patch,
  ) async {
    updateNoteCalls++;
    lastNotePatch[id] = Map<String, dynamic>.from(patch);
    notePatches.add((id: id, patch: Map<String, dynamic>.from(patch)));
    await Future<void>.delayed(Duration.zero);
    _maybeThrowNote(id);
    try {
      return server.updateNote(id, patch);
    } on FakeOpenWebUiHttpException catch (e) {
      // The production client turns a refused body into this, as ApiService
      // does for a 400/409/422 from the update route.
      if (const {400, 409, 422}.contains(e.statusCode)) {
        throw SyncRejectedException(statusCode: e.statusCode, detail: e.detail);
      }
      rethrow;
    }
  }

  @override
  Future<bool> deleteNote(String id) async {
    deleteNoteCalls++;
    await Future<void>.delayed(Duration.zero);
    _maybeThrowNote(id);
    return server.deleteNote(id);
  }

  @override
  Future<Map<String, dynamic>?> togglePinNote(String id) async {
    togglePinNoteCalls++;
    await Future<void>.delayed(Duration.zero);
    _maybeThrowNote(id);
    return server.togglePinNote(id);
  }
}
