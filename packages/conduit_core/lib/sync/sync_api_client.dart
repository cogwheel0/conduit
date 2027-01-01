import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:riverpod_annotation/riverpod_annotation.dart';

import 'package:conduit_core/auth/api_auth_interceptor.dart'
    show ApiAuthSnapshot;
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/auth/sign_in_failure.dart' show isOpenWebUiError;
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/sync/sends_ahead.dart';
import 'package:conduit_core/sync/kept_replies.dart';

import 'package:conduit_core/utils/debug_logger.dart';

part 'sync_api_client.g.dart';

/// Non-retryable server error (CDT-RFC-001 §7.2 / B5).
///
/// Thrown by [SyncApiClient] write methods for HTTP 401/403 (not owner / no
/// permission). The drainer's `isTerminalServerError` checks
/// `e is SyncTerminalException` and parks the op rather than backing off.
/// 404 is NOT modeled as terminal here: for delete it means already-gone
/// (success), for update it is handled inline (Phase 2: log + done).
class SyncTerminalException implements Exception {
  const SyncTerminalException({
    this.statusCode,
    required this.message,
    this.mayRecover = false,
  });

  final int? statusCode;
  final String message;

  /// Whether the check behind the refusal could not tell, so the drainer asks
  /// about its parked op again, a few times with backoff.
  final bool mayRecover;

  @override
  String toString() => 'SyncTerminalException($statusCode): $message';
}

/// A chat is gone as far as the app could work it out behind a proxy that
/// hides Open WebUI's own word for it ([SyncApiClient.probeChatExists]).
/// Nothing unsent is given up for that.
final class ChatSeemsGone implements Exception {
  const ChatSeemsGone();
}

/// Open WebUI refused a chat's title, move, pin or archive, and has all else
/// that the update held.
final class ChatBodyTakenRefusal extends SyncTerminalException {
  ChatBodyTakenRefusal(SyncTerminalException refused)
    : super(statusCode: refused.statusCode, message: refused.message);
}

/// Open WebUI refused to create a chat in its folder (404): the folder is
/// gone, or no longer one the account may write to.
final class ChatFolderGoneException implements Exception {
  const ChatFolderGoneException(this.folderId);

  final String folderId;

  @override
  String toString() => 'ChatFolderGoneException($folderId)';
}

/// What the outbox keeps of a [StaleParentRefusal]: no words to show, as
/// `'offline'` is none. The queued answer shows only its notice.
const String kStaleParentError = 'staleParent';

/// Open WebUI refused a turn (409) because the message it follows is no
/// longer in the chat: deleted meanwhile, here or elsewhere.
final class StaleParentRefusal extends SyncTerminalException {
  const StaleParentRefusal()
    : super(statusCode: 409, message: kStaleParentError);

  @override
  String toString() => kStaleParentError;
}

/// The server refused a write's body as malformed (HTTP 400 or 422), or, for a
/// note, as made for a page that has changed since (409).
///
/// Unlike [SyncTerminalException] this is retried like any transient error,
/// since a 400 can also stand for a server fault. It lets a writer that knows
/// another accepted shape for the same change try that one, as a note save
/// does for an Open WebUI 0.12.5 server that no longer takes a file list.
class SyncRejectedException implements Exception {
  const SyncRejectedException({required this.statusCode, this.detail});

  final int statusCode;

  /// The server's `detail`, when it gave one.
  final String? detail;

  @override
  String toString() => 'SyncRejectedException($statusCode): ${detail ?? ''}';
}

/// What the server says about a session owning a chat.
enum ChatOwnership {
  /// It reads the chat as the session's own.
  owns,

  /// It says the chat is not the session's: it refuses the session or the
  /// chat, has no such chat, or names another owner.
  notOwner,

  /// It could not be asked, or did not answer in a way that tells.
  unknown,
}

/// A [SyncApiClient] that can tell whether its session still owns a chat.
abstract interface class ChatOwnershipProbe {
  /// Whether the session this client sends as still reads chat [chatId] as
  /// its owner, as Open WebUI's message delete requires.
  Future<ChatOwnership> chatOwnership(String chatId);
}

/// A [SyncApiClient] that can read one folder with its project `data`, which no
/// list carries.
abstract interface class FolderReads {
  /// The `data` of folder [id] as the server has it. Null when it doesn't give
  /// the folder to this account.
  Future<Map<String, dynamic>?> folderData(String id);
}

/// Thin client seam so `PullSync`/`PushSync` are unit-testable against
/// `FakeOpenWebUiServer` (CDT-RFC-001 Phase 1 + Phase 2).
abstract interface class SyncApiClient {
  /// GET `/api/v1/chats/?page=N&include_pinned=true&include_folders=true`
  ///
  /// Raw `ChatTitleIdResponse` maps:
  /// `{id, title, updated_at, created_at, last_read_at}`.
  Future<List<Map<String, dynamic>>> getChatListPage(int page);

  /// Whether the pages of [getChatListPage] are known to hold
  /// `kOpenWebUiChatListPageSize` chats each, by the version the server said
  /// last ([ServerVersionCompat.chatListReadVersion]).
  bool get pagesChatsAsKnown;

  /// GET `/api/v1/chats/archived?page=N&order_by=updated_at&direction=desc` —
  /// raw maps.
  ///
  /// (4th call beyond the planned three: required by Q-03 default "archived
  /// metadata only"; the main list ALWAYS excludes archived server-side.)
  Future<List<Map<String, dynamic>>> getArchivedChatListPage(int page);

  /// GET `/api/v1/chats/pinned` — the ids of every chat the account has
  /// pinned and not archived, all in one answer.
  Future<Set<String>> getPinnedChatIds();

  /// GET `/api/v1/chats/archived/count` — how many chats the account has
  /// archived, or null when the server does not say.
  Future<int?> getArchivedChatCount();

  /// GET `/api/v1/chats/{id}` — raw `ChatResponse` map; null on 404.
  Future<Map<String, dynamic>?> getChatRaw(String id);

  /// Reconcile-only existence probe (CDT-RFC-001 §7.5). Returns:
  ///   * `true`  — the chat still exists (it was merely absent from a
  ///     pagination page; do NOT purge).
  ///   * `false` — confirmed gone (HTTP 404 OR the vendored normal-user
  ///     not-ours 401 `ERROR_MESSAGES.NOT_FOUND`, `routers/chats.py`).
  ///   * throws [ChatSeemsGone] — gone as far as the app could work it out
  ///     behind a proxy; the caller keeps what was not sent.
  ///   * throws — any OTHER error (network/5xx); the caller skips this
  ///     candidate this run (best-effort, re-runs).
  ///
  /// BINDING: the 401-means-gone interpretation ([saysChatIsGone]) is never in
  /// the shared pull path (`getChatRaw` keeps 401 as an error so an expired
  /// token never reads as a mass delete on the pull side).
  Future<bool> probeChatExists(String id);

  /// GET `/api/v1/folders/` plus `/api/v1/folders/shared` (or, from Open
  /// WebUI 0.14.1, the one list holding both) — (raw folder maps,
  /// featureEnabled=false on 403). Shared entries carry `shared: true`,
  /// `owner_name` and `permission`; owned entries win on an id collision.
  /// Throws when either list cannot be fetched so the caller never replaces
  /// the folders table from a partial result.
  Future<(List<Map<String, dynamic>>, bool)> getFoldersRaw();

  /// This client bound to the session that owns [db]'s account as it is
  /// asked: every request it makes goes as that session, and one made
  /// once another session has replaced it is refused unsent. Null while no
  /// session owns [db].
  SyncApiClient? ownedBy(AppDatabase db);

  // ---- Phase 2 write extensions (CDT-RFC-001 §7.2/§7.4, B1) ----

  /// POST `/api/v1/chats/new` body `{chat: chatBlob, folder_id: folderId}`.
  ///
  /// [chatBlob] MUST be the COMPLETE `rowsToBlob` blob with `id` set to `''`
  /// (the server mints the row id and ignores any blob `id` —
  /// `routers/chats.py:create_new_chat`). Returns the full `ChatResponse`
  /// map (`id`, `created_at`, `updated_at`). Throws
  /// [ChatFolderGoneException] when the server refuses [folderId].
  Future<Map<String, dynamic>> createChat(
    Map<String, dynamic> chatBlob, {
    String? folderId,
  });

  /// POST `/api/v1/chats/{id}` body `{chat: fullBlob}`.
  ///
  /// Open WebUI merges history and retains omitted top-level keys, so
  /// [fullBlob] can leave unedited fields on the server. Returns null on
  /// 404. A refused session throws [SyncTerminalException].
  Future<Map<String, dynamic>?> updateChat(
    String id,
    Map<String, dynamic> fullBlob,
  );

  /// Whether an [updateChat] that leaves out an answer keeps it as the server
  /// holds it, and never takes one it holds as not done
  /// ([ServerVersionCompat.keepsAnswersLeftOut]), by the version it said last;
  /// false when it says none. With [again] it is asked now, as the session this
  /// client is bound to, and one that can't be asked throws.
  Future<bool> keepsAnswersLeftOut({bool again = false});

  /// Whether the server keeps the fields a message in an [updateChat] leaves
  /// out ([ServerVersionCompat.mergesMessageFields]). Asked now, as the session
  /// this client is bound to: an older one loses them. False when it can't be
  /// asked.
  Future<bool> mergesMessageFields();

  /// GET `/api/tasks/chat/{id}`: the tasks the session's account runs in
  /// chat [chatId]. Another device of the account answering there has one.
  Future<List<String>> getChatTaskIds(String chatId);

  /// The id of the user the session this client sends as signs in, as the
  /// server answers it; null when it does not say.
  Future<String?> sessionUserId();

  /// POST `/api/tasks/chat/{id}/stop`. It stops every task the account runs
  /// in chat [chatId]. With none running, Open WebUI marks each of the
  /// account's answers there that it holds as not done as done, keeping the
  /// text it stored, and only then takes an update of them ([updateChat]).
  /// 401/403 throws [SyncTerminalException].
  Future<void> stopChatTasks(String chatId);

  /// DELETE `/api/v1/chats/{id}`. `true` on success; 404 (already-gone) ->
  /// `false` WITHOUT throwing. 401/403 (no delete perm) throws
  /// [SyncTerminalException].
  Future<bool> deleteChat(String id);

  /// DELETE `/api/v1/chats/{id}/messages/{messageId}` for each of
  /// [messageIds] in turn (or, on a server older than that route, the same
  /// edit of its history), once nothing else would go with them
  /// ([deleteKeepingReplies]). All as the session the call starts in: once
  /// another replaces it, what is left is refused unsent. Completes when
  /// the messages are gone, a 404 included: the message or its chat is
  /// already gone. Throws [SyncTerminalException] for 401/403 once the
  /// session no longer owns the chat, and the error itself for anything
  /// worth trying again.
  Future<void> deleteChatMessages(String chatId, List<String> messageIds);

  /// GET `/api/v1/chats/{id}/pinned` -> bool. (Toggle-delta source for
  /// pin/archive; see [togglePin].)
  Future<bool> getChatPinned(String id);

  /// POST `/api/v1/chats/{id}/pin` — a stateless TOGGLE that IGNORES the
  /// request body (verified `routers/chats.py:pin_chat_by_id`). Returns the
  /// `ChatResponse` after the flip; null on 404.
  Future<Map<String, dynamic>?> togglePin(String id);

  /// POST `/api/v1/chats/{id}/archive` — a stateless TOGGLE that IGNORES the
  /// request body (verified `routers/chats.py:archive_chat_by_id`). Returns
  /// the `ChatResponse` after the flip; null on 404.
  Future<Map<String, dynamic>?> toggleArchive(String id);

  /// POST `/api/v1/chats/{id}/folder` body `{folder_id: folderId}`. The
  /// `update_chat` route IGNORES `folder_id`, so folder moves MUST go through
  /// this dedicated endpoint. Returns the `ChatResponse`; null on 404.
  Future<Map<String, dynamic>?> moveChatToFolder(String id, String? folderId);

  // ---- folder writes ----

  /// POST `/api/v1/folders/` — server mints the id; returns the folder map.
  Future<Map<String, dynamic>> createFolder({
    required String name,
    String? parentId,
    Map<String, dynamic>? data,
    Map<String, dynamic>? meta,
  });

  /// POST `/api/v1/folders/{id}/update`. Returns the updated folder map on
  /// success; null ONLY on a genuine HTTP 404 (folder gone — the caller may
  /// purge the local row). A 2xx response with a non-map/empty body is still a
  /// successful update and returns a (possibly empty) map, NEVER null, so the
  /// caller never mistakes a healthy server reply for a deletion.
  Future<Map<String, dynamic>?> updateFolder(
    String id, {
    String? name,
    Map<String, dynamic>? data,
    Map<String, dynamic>? meta,
  });

  /// POST `/api/v1/folders/{id}/update/parent`; false on 404.
  Future<bool> updateFolderParent(String id, String? parentId);

  /// POST `/api/v1/folders/{id}/update/expanded` with `is_expanded`; false on
  /// 404. 401/403 throws [SyncTerminalException].
  Future<bool> updateFolderExpanded(String id, bool isExpanded);

  /// DELETE `/api/v1/folders/{id}?delete_contents=false`. `true` on success;
  /// 404 (already-gone) -> `false` WITHOUT throwing. 401/403 throws
  /// [SyncTerminalException].
  ///
  /// BINDING: sync-driven deletes pass `delete_contents=false` — the server
  /// default is `true`, which ALSO deletes every contained chat (verified
  /// `routers/folders.py:delete_folder_by_id`).
  Future<bool> deleteFolder(String id, {bool deleteContents = false});

  // ---- Phase 5 NOTES (CDT-RFC-001 D-11) ----
  //
  // All note timestamps in these payloads are server NANOSECONDS (R-09); this
  // seam copies them verbatim and never converts units.

  /// GET `/api/v1/notes/` — the note list ordered `updated_at` DESC (vendored
  /// `routers/notes.py:get_notes`). Raw `NoteUserResponse` maps
  /// `{id, title, data, is_pinned, updated_at, created_at, user}`.
  ///
  /// WARNING: the list endpoint TRUNCATES `data['content']['md']` to 1000 chars
  /// (`_truncate_note_data`), so list `data` is NOT authoritative — the pull
  /// uses the list only for `{id, updated_at}` and full-fetches each changed
  /// note via [getNoteRaw]. The bool is featureEnabled (false when the
  /// server has notes off, or the account may not have them).
  Future<(List<Map<String, dynamic>>, bool)> getNoteListRaw({int? page});

  /// GET `/api/v1/notes/pinned` — the ids of every note the account has pinned,
  /// all in one answer.
  Future<Set<String>> getPinnedNoteIds();

  /// GET `/api/v1/notes/{id}` — the FULL (untruncated) `NoteResponse` map;
  /// null on 404. 401/403 (not owner / no read) throws
  /// [SyncTerminalException], so callers do not collapse auth/permission
  /// failures into permanent absence.
  Future<Map<String, dynamic>?> getNoteRaw(String id);

  /// POST `/api/v1/notes/create` body `{title, data, meta?}`. The server mints
  /// the id + the ns timestamps. Returns the full `NoteModel` map. Own-notes
  /// sync NEVER sends `access_grants`/`access_control` (D-11). 401/403 throws
  /// [SyncTerminalException].
  Future<Map<String, dynamic>> createNote({
    required String title,
    required Map<String, dynamic> data,
    Map<String, dynamic>? meta,
  });

  /// POST `/api/v1/notes/{id}/update` body = the patch map ([patch] ALWAYS
  /// carries `title`; `data` and `page_id` only when the data axis changed —
  /// WARNING B). Returns the updated `NoteModel` map; null on 404 (gone).
  /// 401/403 throws [SyncTerminalException]; a body the server refuses
  /// (400/409/422) throws [SyncRejectedException].
  Future<Map<String, dynamic>?> updateNote(
    String id,
    Map<String, dynamic> patch,
  );

  /// DELETE `/api/v1/notes/{id}/delete` -> bool. `true` on success; 404
  /// (already-gone) -> `false` WITHOUT throwing. 401/403 throws
  /// [SyncTerminalException].
  Future<bool> deleteNote(String id);

  /// POST `/api/v1/notes/{id}/pin` — a stateless TOGGLE (vendored
  /// `pin_note_by_id` flips the per-user pinned state, IGNORING the body).
  /// Returns the `NoteModel` after the flip (`is_pinned` reflects the new
  /// state); null on 404. 401/403 throws [SyncTerminalException].
  Future<Map<String, dynamic>?> togglePinNote(String id);
}

/// Production implementation over [ApiService].
class ApiSyncApiClient
    implements
        SyncApiClient,
        ChatOwnershipProbe,
        FolderReads,
        KnowsSends {
  /// [ownsDatabase] tells whether the session [api] sends as now owns the
  /// account of a database ([ownedBy]).
  ApiSyncApiClient(
    this.api, {
    required bool Function(AppDatabase db) ownsDatabase,
  }) : _ownsDatabase = ownsDatabase,
       _session = null,
       _afterSends = false;

  ApiSyncApiClient._owned(
    this.api,
    this._ownsDatabase,
    this._session, {
    this._afterSends = false,
  });

  final ApiService api;
  final bool Function(AppDatabase db) _ownsDatabase;

  /// The session this client's requests go as, once [ownedBy] bound it.
  final ApiAuthSnapshot? _session;

  /// Whether its reads let the messages going out pass.
  final bool _afterSends;

  @override
  SendsAhead get sendsAhead => api.sendsAhead;

  @override
  SyncApiClient afterSends() => ApiSyncApiClient._owned(
    api,
    _ownsDatabase,
    _session,
    afterSends: true,
  );

  @override
  Future<SyncApiClient> sendsPassed() async {
    await _sendsPassed();
    return ApiSyncApiClient._owned(api, _ownsDatabase, _session);
  }

  Future<void> _sendsPassed() =>
      _afterSends ? sendsAhead.letThemPass() : Future.value();

  @override
  SyncApiClient? ownedBy(AppDatabase db) => _ownsDatabase(db)
      ? ApiSyncApiClient._owned(
          api,
          _ownsDatabase,
          _session ?? api.captureAuthSnapshot(),
          afterSends: _afterSends,
        )
      : null;

  @override
  Future<List<Map<String, dynamic>>> getChatListPage(int page) async {
    await _sendsPassed();
    return api.getChatListPageRaw(
      page: page,
      includePinned: true,
      includeFolders: true,
      authSnapshot: _session,
    );
  }

  @override
  bool get pagesChatsAsKnown => api.pagesChatsAsKnown;

  @override
  Future<List<Map<String, dynamic>>> getArchivedChatListPage(int page) async {
    await _sendsPassed();
    return api.getArchivedChatListPageRaw(page: page, authSnapshot: _session);
  }

  @override
  Future<Set<String>> getPinnedChatIds() async {
    await _sendsPassed();
    return {
      for (final item in await api.getPinnedChatListRaw(authSnapshot: _session))
        if (item['id'] case final String id when id.isNotEmpty) id,
    };
  }

  @override
  Future<int?> getArchivedChatCount() async {
    await _sendsPassed();
    return api.getArchivedChatCountRaw(authSnapshot: _session);
  }

  @override
  Future<Map<String, dynamic>?> getChatRaw(String id) async {
    await _sendsPassed();
    return api.getChatRaw(id, authSnapshot: _session);
  }

  @override
  Future<bool> probeChatExists(String id) async {
    await _sendsPassed();
    // §7.5 reconcile-only: 404 AND the vendored normal-user 401 NOT_FOUND both
    // mean "gone". Any other failure rethrows so the reconcile loop skips
    // (does NOT purge) this candidate this run.
    try {
      await api.readChatRaw(id, authSnapshot: _session);
      return true;
    } on DioException catch (e) {
      final notFound =
          e.response?.statusCode == 404 && isOpenWebUiError(e.response);
      if (!notFound && !saysChatIsGone(e.response)) rethrow;
      if (onlySeemsGone(e.response)) throw const ChatSeemsGone();
      return false;
    }
  }

  @override
  Future<(List<Map<String, dynamic>>, bool)> getFoldersRaw() async {
    await _sendsPassed();
    final (owned, enabled) = await api.getFolders(authSnapshot: _session);
    if (!enabled) return (owned, false);
    // Open WebUI 0.14.1 lists the folders shared with the account among its
    // own, each with `write_access`, and serves no `/folders/shared`: a
    // folder of another user is shared. Unread, the account throws, as a
    // failed shared route does.
    if (owned.any((raw) => raw.containsKey('write_access'))) {
      await _sendsPassed();
      final me = await sessionUserId();
      if (me == null) throw StateError('The session names no user');
      return (
        [
          for (final raw in owned)
            if (raw['user_id'] == null || raw['user_id'] == me)
              raw
            else
              {
                ...raw,
                'shared': true,
                'permission': raw['write_access'] == true ? 'write' : 'read',
              },
        ],
        true,
      );
    }
    // Shared folders ride the same pull so they land in the folders table
    // tagged `shared: true` (kept verbatim in rawExtra). Owned wins on an id
    // collision. A shared-route failure propagates on purpose: the pull feeds
    // this list to `replaceServerFolders`, which purges clean rows absent from
    // it, so a partial (owned-only) list would drop cached shared folders.
    // Servers without the route answer 404, which `getSharedFolders` maps to
    // an empty list rather than an error.
    await _sendsPassed();
    final shared = await api.getSharedFolders(authSnapshot: _session);
    final ownedIds = {for (final raw in owned) raw['id']};
    return (
      [
        ...owned,
        for (final raw in shared)
          if (!ownedIds.contains(raw['id'])) {...raw, 'shared': true},
      ],
      true,
    );
  }

  @override
  Future<Map<String, dynamic>> createChat(
    Map<String, dynamic> chatBlob, {
    String? folderId,
  }) => api.createChatRaw(chatBlob, folderId: folderId, authSnapshot: _session);

  @override
  Future<Map<String, dynamic>?> updateChat(
    String id,
    Map<String, dynamic> fullBlob,
  ) => api.updateChatRaw(id, fullBlob, authSnapshot: _session);

  @override
  Future<bool> keepsAnswersLeftOut({bool again = false}) =>
      api.keepsAnswersLeftOut(authSnapshot: _session, again: again);

  @override
  Future<bool> mergesMessageFields() =>
      api.mergesMessageFields(authSnapshot: _session);

  @override
  Future<List<String>> getChatTaskIds(String chatId) =>
      api.getChatTaskIdsRaw(chatId, authSnapshot: _session);

  @override
  Future<void> stopChatTasks(String chatId) =>
      api.stopChatTasksRaw(chatId, authSnapshot: _session);

  @override
  Future<String?> sessionUserId() async {
    final user = await api.getCurrentUser(
      authSnapshot: _session ?? api.captureAuthSnapshot(),
      suppressAuthFailureNotification: true,
    );
    return user.id.isEmpty ? null : user.id;
  }

  @override
  Future<bool> deleteChat(String id) =>
      api.deleteChatRaw(id, authSnapshot: _session);

  @override
  Future<void> deleteChatMessages(
    String chatId,
    List<String> messageIds,
  ) async {
    final authSnapshot = _session ?? api.captureAuthSnapshot();
    int? refusal;
    try {
      return await deleteKeepingRepliesWith(
        api,
        chatId,
        messageIds,
        authSnapshot: authSnapshot,
        delete: (id) async {
          try {
            await api.writeOnce(
              () => api.deleteConversationMessage(
                chatId,
                id,
                authSnapshot: authSnapshot,
              ),
              isGone: () => _messageIsGone(chatId, id, authSnapshot),
            );
          } on DioException catch (e) {
            if (e.response?.statusCode != 404 ||
                !isOpenWebUiError(e.response)) {
              rethrow;
            }
          }
        },
      );
    } on DioException catch (e) {
      refusal = e.response?.statusCode;
      if (refusal != 401 && refusal != 403) rethrow;
    } on SyncTerminalException catch (e) {
      // A move the server refused.
      refusal = e.statusCode;
      if (refusal != 401 && refusal != 403) rethrow;
    }
    // Open WebUI 0.13.4 also answers 401 for a delete whose write
    // failed (routers/chats.py:1683-1687), so it is final only for a
    // session that does not own the chat. When nothing tells, it is
    // asked again aside, where it holds up nothing else of the chat.
    final ownership = await _chatOwnership(chatId, authSnapshot);
    if (ownership == ChatOwnership.owns) {
      final request = RequestOptions(path: '/api/v1/chats/$chatId');
      throw DioException.badResponse(
        statusCode: refusal!,
        requestOptions: request,
        response: Response<Object?>(
          requestOptions: request,
          statusCode: refusal,
        ),
      );
    }
    throw SyncTerminalException(
      statusCode: refusal,
      message: 'deleteChatMessages forbidden',
      mayRecover: ownership == ChatOwnership.unknown,
    );
  }

  /// Whether a read of the chat says that it, or its message, is gone.
  Future<bool> _messageIsGone(
    String chatId,
    String messageId,
    ApiAuthSnapshot authSnapshot,
  ) async {
    try {
      return switch (await api.getChatRaw(chatId, authSnapshot: authSnapshot)) {
        null => true,
        {'chat': {'history': {'messages': final Map<dynamic, dynamic> them}}} =>
          !them.containsKey(messageId),
        _ => false,
      };
    } on DioException catch (error) {
      return saysChatIsGone(error.response);
    }
  }

  @override
  Future<ChatOwnership> chatOwnership(String chatId) =>
      _chatOwnership(chatId, _session ?? api.captureAuthSnapshot());

  Future<ChatOwnership> _chatOwnership(
    String chatId,
    ApiAuthSnapshot authSnapshot,
  ) async {
    try {
      final user = await api.getCurrentUser(
        authSnapshot: authSnapshot,
        suppressAuthFailureNotification: true,
      );
      final chat = await api.getChatRaw(chatId, authSnapshot: authSnapshot);
      if (chat == null) return ChatOwnership.notOwner;
      final owner = chat['user_id'];
      if (user.id.isEmpty || owner is! String || owner.isEmpty) {
        return ChatOwnership.unknown;
      }
      return owner == user.id ? ChatOwnership.owns : ChatOwnership.notOwner;
    } on DioException catch (e) {
      // Open WebUI answers 401 for a chat the session may not read
      // (routers/chats.py:1477).
      return switch (e.response?.statusCode) {
        401 || 403 => ChatOwnership.notOwner,
        404 when isOpenWebUiError(e.response) => ChatOwnership.notOwner,
        _ => ChatOwnership.unknown,
      };
    } catch (_) {
      return ChatOwnership.unknown;
    }
  }

  @override
  Future<bool> getChatPinned(String id) =>
      api.getChatPinnedRaw(id, authSnapshot: _session);

  @override
  Future<Map<String, dynamic>?> togglePin(String id) =>
      api.togglePinRaw(id, authSnapshot: _session);

  @override
  Future<Map<String, dynamic>?> toggleArchive(String id) =>
      api.toggleArchiveRaw(id, authSnapshot: _session);

  @override
  Future<Map<String, dynamic>?> moveChatToFolder(String id, String? folderId) =>
      api.moveChatToFolderRaw(id, folderId, authSnapshot: _session);

  @override
  Future<Map<String, dynamic>> createFolder({
    required String name,
    String? parentId,
    Map<String, dynamic>? data,
    Map<String, dynamic>? meta,
  }) async {
    try {
      return await api.createFolder(
        authSnapshot: _session,
        name: name,
        parentId: parentId,
        data: data,
        meta: meta,
      );
    } on DioException catch (e) {
      final code = e.response?.statusCode;
      if (code == 401 || code == 403) {
        throw SyncTerminalException(
          statusCode: code,
          message: 'createFolder forbidden',
        );
      }
      rethrow;
    }
  }

  @override
  Future<Map<String, dynamic>?> updateFolder(
    String id, {
    String? name,
    Map<String, dynamic>? data,
    Map<String, dynamic>? meta,
  }) async {
    try {
      final resp = await api.writeOnce(
        () => api.updateFolderForSession(
          id,
          authSnapshot: _session,
          name: name,
          data: data,
          meta: meta,
        ),
        isGone: () => api.folderIsGone(id, _session),
      );
      // A genuine 404 throws a DioException (Dio rejects status >= 400), so it
      // is handled in the catch below. Reaching here means a 2xx success. When
      // `api.updateFolder` returns null on a 2xx it only means the body was not
      // a JSON map (unexpected shape / empty body) — the update DID succeed, so
      // surface a non-null map to keep the caller from purging the local folder.
      if (resp == null) {
        DebugLogger.warning(
          'update-folder-non-map-2xx',
          scope: 'sync/folders',
          data: {'folderId': id},
        );
        return const <String, dynamic>{};
      }
      return resp;
    } on DioException catch (e) {
      final code = e.response?.statusCode;
      if (code == 404 && isOpenWebUiError(e.response)) return null;
      if (code == 401 || code == 403) {
        throw SyncTerminalException(
          statusCode: code,
          message: 'updateFolder $id forbidden',
        );
      }
      rethrow;
    }
  }

  @override
  Future<Map<String, dynamic>?> folderData(String id) async {
    try {
      final folder = await api.getFolderById(id, authSnapshot: _session);
      if (folder == null) return null;
      final data = folder['data'];
      return data is Map ? Map<String, dynamic>.from(data) : {};
    } on DioException catch (error) {
      if (const {401, 403, 404}.contains(error.response?.statusCode)) {
        return null;
      }
      rethrow;
    }
  }

  @override
  Future<bool> updateFolderParent(String id, String? parentId) async {
    try {
      await api.writeOnce(
        () => api.updateFolderParent(id, parentId, authSnapshot: _session),
        isGone: () => api.folderIsGone(id, _session),
      );
      return true;
    } on DioException catch (e) {
      final code = e.response?.statusCode;
      if (code == 404 && isOpenWebUiError(e.response)) return false;
      if (code == 401 || code == 403) {
        throw SyncTerminalException(
          statusCode: code,
          message: 'updateFolderParent $id forbidden',
        );
      }
      rethrow;
    }
  }

  @override
  Future<bool> updateFolderExpanded(String id, bool isExpanded) async {
    try {
      await api.writeOnce(
        () => api.updateFolderExpanded(id, isExpanded, authSnapshot: _session),
        isGone: () => api.folderIsGone(id, _session),
      );
      return true;
    } on DioException catch (e) {
      final code = e.response?.statusCode;
      if (code == 404 && isOpenWebUiError(e.response)) return false;
      if (code == 401 || code == 403) {
        throw SyncTerminalException(
          statusCode: code,
          message: 'updateFolderExpanded $id forbidden',
        );
      }
      rethrow;
    }
  }

  @override
  Future<bool> deleteFolder(String id, {bool deleteContents = false}) =>
      api.deleteFolderRaw(
        id,
        deleteContents: deleteContents,
        authSnapshot: _session,
      );

  // ---- Phase 5 NOTES ----

  @override
  Future<(List<Map<String, dynamic>>, bool)> getNoteListRaw({int? page}) async {
    await _sendsPassed();
    return api.getNotes(page: page, authSnapshot: _session);
  }

  @override
  Future<Set<String>> getPinnedNoteIds() async {
    await _sendsPassed();
    return {
      for (final item in await api.getPinnedNoteListRaw(authSnapshot: _session))
        if (item['id'] case final String id when id.isNotEmpty) id,
    };
  }

  @override
  Future<Map<String, dynamic>?> getNoteRaw(String id) async {
    await _sendsPassed();
    return api.getNoteRaw(id, authSnapshot: _session);
  }

  @override
  Future<Map<String, dynamic>> createNote({
    required String title,
    required Map<String, dynamic> data,
    Map<String, dynamic>? meta,
  }) => api.createNoteRaw(
    title: title,
    data: data,
    meta: meta,
    authSnapshot: _session,
  );

  @override
  Future<Map<String, dynamic>?> updateNote(
    String id,
    Map<String, dynamic> patch,
  ) => api.updateNoteRaw(id, patch, authSnapshot: _session);

  @override
  Future<bool> deleteNote(String id) =>
      api.deleteNoteRaw(id, authSnapshot: _session);

  @override
  Future<Map<String, dynamic>?> togglePinNote(String id) =>
      api.togglePinNoteRaw(id, authSnapshot: _session);
}

/// Overridable seam for engine tests; null when no [ApiService] is available
/// (no active server / reviewer mode).
@Riverpod(keepAlive: true)
SyncApiClient? syncApiClient(Ref ref) {
  final api = ref.watch(apiServiceProvider);
  return api == null
      ? null
      : ApiSyncApiClient(
          api,
          // The session owns the database it is certified for, while this
          // API is still the account's.
          ownsDatabase: (db) =>
              captureOpenWebUiConversationRead(ref, database: db, api: api) !=
              null,
        );
}

/// Whether [response], to a read of one chat, is Open WebUI's 401 for a chat
/// that is gone or not the account's (`ERROR_MESSAGES.NOT_FOUND`), and not one
/// for want of a session.
bool saysChatIsGone(Response<dynamic>? response) =>
    response?.statusCode == 401 &&
    isOpenWebUiError(response) &&
    _responseErrorStrings(response!.data).any(_looksLikeNotFound);

Iterable<String> _responseErrorStrings(Object? data) sync* {
  if (data is Map) {
    for (final key in const ['detail', 'error', 'message']) {
      final value = data[key];
      if (value != null) yield value.toString();
    }
    return;
  }
  if (data is List<int>) {
    yield* _responseErrorStrings(utf8.decode(data, allowMalformed: true));
    return;
  }
  if (data is String) {
    try {
      yield* _responseErrorStrings(jsonDecode(data));
    } on FormatException {
      // Fall through and inspect the raw text below.
    }
    yield data;
  }
}

bool _looksLikeNotFound(String value) {
  final lower = value.toLowerCase();
  return lower.contains('not found') ||
      lower.contains("could not find what you're looking for");
}
