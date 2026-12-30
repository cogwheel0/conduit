import 'dart:convert';
import 'dart:math' as math;

import 'package:collection/collection.dart' show DeepCollectionEquality;
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/chats_dao.dart';
import 'package:conduit_core/database/daos/missing_chats.dart';
import 'package:conduit_core/database/daos/outbox_completion_answers.dart';
import 'package:conduit_core/database/daos/server_prints.dart';
import 'package:conduit_core/database/daos/unsent_chat_deletes.dart';
import 'package:conduit_core/database/mappers/chat_blob_mapper.dart';
import 'package:conduit_core/database/mappers/conversation_assembler.dart';
import 'package:conduit_core/database/mappers/note_mapper.dart'
    show decodeJsonMap;
import 'package:conduit_core/models/chat_comparison.dart'
    show kMessageHeldByServerMetadataKey;
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/services/answer_landing.dart';
import 'package:conduit_core/services/conversation_parsing.dart';
import 'package:conduit_core/utils/debug_logger.dart';

import 'package:conduit_core/sync/others_chats.dart';
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/sync/chat_merger.dart' show answerAt;

import 'package:conduit_core/models/unlisted_chat.dart';
import 'package:conduit_core/sync/empty_answers.dart' show answerParts;
import 'package:conduit_core/sync/id_remapper.dart';
import 'package:conduit_core/sync/missing_chat_bodies.dart' show UnreadBodies;
import 'package:conduit_core/sync/sent_chat_lookup.dart';
import 'package:conduit_core/database/daos/outbox_sent_creates.dart';
import 'package:conduit_core/sync/pin_archive_sync.dart';
import 'package:conduit_core/sync/read_state_sync.dart';
import 'package:conduit_core/sync/chat_merger.dart' show MergeOutcome;
import 'package:conduit_core/sync/server_print.dart';
import 'package:meta/meta.dart';

import 'package:conduit_core/sync/sync_api_client.dart';

import 'package:conduit_core/sync/sync_entity_adapter.dart';

/// Overlap window in server epoch seconds: same-second edits + clock skew
/// between server processes (CDT-RFC-001 §7.1). Re-merges are idempotent,
/// never a correctness cost.
const int kPullOverlapSeconds = 5;

/// Worker pool size for changed-chat fetches (CDT-RFC-001 §10 REQ 4). Derived
/// from the generic [kAdapterPullFetchConcurrency] (single source of truth) so
/// chat and note pull concurrency can never silently diverge.
const int kPullFetchConcurrency = kAdapterPullFetchConcurrency;

/// Server page size for `/api/v1/chats/?page=N` and `/api/v1/chats/archived`
/// (verified: `routers/chats.py` `get_session_user_chat_list` /
/// `get_archived_session_user_chat_list`, `limit = 60` — NOT 50).
const int kOpenWebUiChatListPageSize = 60;

/// Worker-isolate seam for decomposing a full Open WebUI chat blob into
/// normalized rows before the database transaction begins.
typedef ChatRowsParseOffload = Future<ChatRows> Function(
  Map<String, dynamic> response,
);

/// Top-level callback used by [WorkerManager] through the injected
/// [ChatRowsParseOffload]. Keeping this pure also makes it directly testable.
ChatRows parseChatRowsWorker(Map<String, dynamic> response) =>
    _chatRowsFromResponse(response);

/// The server's copy of a chat as a pull takes it: its rows, and what each of
/// its messages says there ([messagePrint]), by id.
typedef PulledChat = ({ChatRows rows, Map<String, String> prints});

typedef PulledChatParseOffload =
    Future<PulledChat> Function(Map<String, dynamic> response);

/// [PulledChatParseOffload] for a worker: both take long for a long chat.
PulledChat parsePulledChatWorker(Map<String, dynamic> response) {
  final rows = _chatRowsFromResponse(response);
  return (
    rows: rows,
    prints: {
      for (final message in rows.messages)
        message.id: messagePrint(message.payload, message.parentId),
    },
  );
}

/// [response], a chat as the server returns it whose rows are [rows], without
/// the messages [ids], as a pull stores it ([ChatRows.withoutMessages]).
Map<String, dynamic> chatResponseWithoutMessages(
  Map<String, dynamic> response,
  ChatRows rows,
  Set<String> ids,
) => {
  ...response,
  'chat': ChatBlobMapper.rowsToBlob(rows.withoutMessages(ids)),
};

/// [conversation], parsed from [chatResponseWithoutMessages], with the
/// question it ends on waiting again when [ids] left out an answer to it in
/// [rows]: the server's copy read it as answered.
Conversation withQuestionHeldAgain(
  Conversation conversation,
  ChatRows rows,
  Set<String> ids,
) {
  final last = conversation.messages.lastOrNull;
  if (last == null ||
      last.role != 'user' ||
      !rows.messages.any((m) => m.parentId == last.id && ids.contains(m.id))) {
    return conversation;
  }
  return conversation.copyWith(
    messages: [
      ...conversation.messages.take(conversation.messages.length - 1),
      questionHeldAgain(last),
    ],
  );
}

ChatMessage questionHeldAgain(ChatMessage question) => question.copyWith(
  metadata: {...?question.metadata, kMessageHeldByServerMetadataKey: true},
);

ChatRows _chatRowsFromResponse(Map<String, dynamic> response) {
  final id = response['id'] as String;
  final createdAt = _parseServerEpochSeconds(response['created_at']) ?? 0;
  final updatedAt = _parseServerEpochSeconds(response['updated_at']) ?? 0;
  // A server's answer: a reason it claims to have is not this device's.
  final blob = withoutAnswerFailures(response['chat']);
  return ChatBlobMapper.blobToRows(
    chatId: id,
    blob: blob is Map<String, dynamic>
        ? blob
        : (blob is Map ? Map<String, dynamic>.from(blob) : <String, dynamic>{}),
    title: response['title'] is String ? response['title'] as String : '',
    folderId: response['folder_id'] is String
        ? response['folder_id'] as String
        : null,
    pinned: response['pinned'] == true,
    archived: response['archived'] == true,
    createdAt: createdAt,
    updatedAt: updatedAt,
  );
}

int _chatMessageCount(Map<String, dynamic> response) {
  final chat = response['chat'];
  if (chat is! Map) return 0;
  final history = chat['history'];
  if (history is! Map) return 0;
  final messages = history['messages'];
  return messages is Map ? messages.length : 0;
}

/// Whether the strings in a response's history messages total more than
/// [limit] characters. Counts without encoding and stops once past [limit],
/// so a few messages carrying inline image data are caught cheaply.
bool _chatMessageTextExceeds(Map<String, dynamic> response, int limit) {
  final chat = response['chat'];
  if (chat is! Map) return false;
  final history = chat['history'];
  if (history is! Map) return false;
  var total = 0;
  bool exceeds(Object? node) {
    if (node is String) {
      total += node.length;
      return total > limit;
    }
    if (node is Map) return node.values.any(exceeds);
    if (node is List) return node.any(exceeds);
    return false;
  }

  return exceeds(history['messages']);
}

int? _parseServerEpochSeconds(Object? value) {
  if (value is int) return value;
  if (value is num) return value.toInt();
  return null;
}

/// Cross-cycle memo of chats already fetched at an exact server stamp, so
/// overlap-window items stop being re-downloaded on every cycle.
///
/// Any chat whose `updatedAt` lies in `(watermark - overlap, watermark]` is
/// re-listed every cycle by design (same-second edits + clock skew, RFC
/// §7.1) — and since the newest chat always sits exactly at the watermark,
/// the most recently updated chat was full-fetched and re-merged on EVERY
/// pull until some other chat advanced the watermark (observed stuck for
/// 30+ hours on a quiet server).
///
/// Skip rule: an `(id, updatedAt)` pair must be fetched on first sight and
/// fetched ONCE MORE in a later cycle before it becomes skippable. The
/// confirming fetch closes the same-second race the overlap window guards
/// against — a second server write stamped in the same second is confined
/// to that second, so any later cycle's fetch observes the final state.
/// The memo is in-memory only (engine-session-scoped): every app start or
/// session rebind re-fetches once more, an additional self-heal. Callers
/// must still verify the LOCAL row is clean/synced at the stamp before
/// honoring a skip.
///
/// One memo is for one kind: chats' stamps are seconds, notes' nanoseconds.
class PullFetchMemo {
  PullFetchMemo({
    @visibleForTesting int Function()? elapsedMs,
    @visibleForTesting this.maxEntries = 32768,
  }) : _elapsedMs = elapsedMs ?? _monotonicElapsedMs();

  static int Function() _monotonicElapsedMs() {
    final stopwatch = Stopwatch()..start();
    return () => stopwatch.elapsedMilliseconds;
  }

  /// How many are remembered at most, about 6 MB. Between pulls it holds
  /// only what the next one lists again ([keepAfter]), so only a batch of more
  /// than this, written at one moment, fills it. Then those it has stay, and
  /// the rest of the batch is read in each cycle: making room for them would
  /// leave none of the batch confirmed.
  final int maxEntries;

  /// Minimum monotonic spacing between the first and the confirming fetch.
  ///
  /// Cycle boundaries alone are NOT enough: back-to-back triggers (e.g. a
  /// folders-warm request debounced right into a refresh) can run two full
  /// cycles inside the same server second, and updatedAt has one-second
  /// resolution — both fetches could then predate a third same-second write,
  /// and a "confirmed" skip would hide that write until the chat changed
  /// again. Requiring the overlap-window span of LOCAL monotonic time to
  /// pass guarantees (under the same skew bound the overlap window itself
  /// assumes, RFC §7.1) that the server's stamped second is over, so the
  /// confirming fetch observed the final state of that second.
  static const int _confirmSpacingMs = kPullOverlapSeconds * 1000;

  final int Function() _elapsedMs;

  // id -> (stamp, monotonic time of FIRST fetch at this stamp, confirmed).
  final Map<String, ({int updatedAt, int firstFetchedAtMs, bool confirmed})>
  _entries =
      <String, ({int updatedAt, int firstFetchedAtMs, bool confirmed})>{};

  /// Marks a cycle boundary; call once at the start of each pull cycle.
  /// (Retained as the API seam; confirmation is time-based, not cycle-based.)
  void beginCycle() {}

  /// True when [id]@[updatedAt] was re-fetched at least [_confirmSpacingMs]
  /// after its first fetch and can be skipped, assuming the local row still
  /// matches.
  bool isConfirmed(String id, int updatedAt) {
    final entry = _entries[id];
    return entry != null && entry.updatedAt == updatedAt && entry.confirmed;
  }

  /// Records a completed fetch+merge of [id]@[updatedAt]. A record made at
  /// least [_confirmSpacingMs] of monotonic time after the FIRST record for
  /// the same stamp confirms it.
  void recordFetched(String id, int updatedAt) {
    final now = _elapsedMs();
    final entry = _entries[id];
    if (entry == null && _entries.length >= maxEntries) return;
    final sameStamp = entry != null && entry.updatedAt == updatedAt;
    final confirmsPrior =
        sameStamp && now - entry.firstFetchedAtMs >= _confirmSpacingMs;
    _entries[id] = (
      updatedAt: updatedAt,
      firstFetchedAtMs: sameStamp ? entry.firstFetchedAtMs : now,
      confirmed: confirmsPrior || (sameStamp && entry.confirmed),
    );
  }

  /// Forgets what the next pull does not list: all that is not newer than its
  /// [threshold].
  void keepAfter(int threshold) =>
      _entries.removeWhere((_, entry) => entry.updatedAt <= threshold);

  /// The chats the last cycle got a 404 for, by their dates. Open WebUI
  /// answers 401 for a chat it does not have: a 404 can be a proxy's, for a
  /// moment, so each is asked for once more.
  Map<String, int> missing = const {};

  /// The same for notes ([runPullFor]).
  final Map<String, int> missingNotes = {};

  /// The listed chats `readMissingChatBodies` got no body for.
  final withoutBody = UnreadBodies();

  /// The listed notes the deletion reconcile got one 404 for.
  final Set<String> notesGoneOnce = {};

  final Map<String, int> _passes = {};

  /// Whether one of [ids], chats or notes the server lists and this device
  /// lacks, asks for a full pass. One that a pass left missing asks for no
  /// other, and one whose pass did not get through once more.
  bool asksForPass(Set<String> ids) => ids.any((id) => (_passes[id] ?? 0) < 2);

  void notePass(Set<String> ids, {required bool ran}) {
    for (final id in ids) {
      _passes[id] = ran ? 2 : (_passes[id] ?? 0) + 1;
    }
  }

  ({int server, int local})? _unsettledArchivedCounts;

  /// How many readings in a row left them so without knowing of each chat, and
  /// when the next is due; null once one knew.
  int _unsureArchivedReadings = 0;
  int? _nextArchivedReadingMs;

  /// Whether a complete reading of the archived list left the server's
  /// archived count at [server] and this device's at [local], and every
  /// cycle since saw the same: reading it again would find what it did, such
  /// as a chat deleted while archived, which only the deletion reconcile
  /// removes here. One that did not know of each chat holds until the next is
  /// due. Counts seen to differ, or not seen ([server] null), forget it, so
  /// each cycle asks.
  bool archivedCountsUnsettled(int? server, int local) {
    final same =
        server != null &&
        _unsettledArchivedCounts == (server: server, local: local);
    if (!same) {
      _unsettledArchivedCounts = null;
      _unsureArchivedReadings = 0;
      return false;
    }
    final next = _nextArchivedReadingMs;
    return next == null || _elapsedMs() < next;
  }

  /// Records counts a complete reading of the archived list could not bring
  /// together. An [unsure] one, which met a chat that only seems gone, is made
  /// again: in the next cycle, then after 5 minutes, and after twice as long
  /// each time, up to an hour.
  void noteArchivedCountsUnsettled(
    int server,
    int local, {
    bool unsure = false,
  }) {
    _unsettledArchivedCounts = (server: server, local: local);
    if (!unsure) {
      _unsureArchivedReadings = 0;
      _nextArchivedReadingMs = null;
      return;
    }
    const minute = 60 * 1000;
    final before = _unsureArchivedReadings++;
    final wait = before == 0 ? 0 : math.min(5 << math.min(before - 1, 4), 60);
    _nextArchivedReadingMs = _elapsedMs() + wait * minute;
  }
}

/// Thrown instead of storing a server read that began before an account-wide
/// barrier ([ChatLocks.runBarrier]) ended. The read may describe chats the
/// barrier deleted, so storing it could bring them back. It counts as a failed
/// fetch: the watermark stays put and the next cycle reads the account again.
class StaleServerReadException implements Exception {
  const StaleServerReadException();

  @override
  String toString() => 'StaleServerReadException: read predates a bulk change';
}

/// Outcome of one pull cycle.
class PullResult {
  const PullResult({
    required this.success,
    this.changedChats = 0,
    this.failedFetches = 0,
    this.listFailed = false,
    required this.watermarkAdvanced,
    this.foldersFeatureEnabled,
    this.notHeld = const {},
  });

  /// No fetch failures anywhere in the cycle.
  final bool success;
  final int changedChats;
  final int failedFetches;

  /// A list of chats, the archived one included, could not be read.
  final bool listFailed;
  final bool watermarkAdvanced;

  /// Null when the folders fetch errored (feature state unknown).
  final bool? foldersFeatureEnabled;

  /// The chats on the pages read that are neither newer than the last pull nor
  /// held here: this pull did not bring them.
  final Set<String> notHeld;
}

/// One changed list item (raw `ChatTitleIdResponse` projection) plus the
/// envelope fields the archived stub upsert needs.
class _ChangedItem {
  const _ChangedItem({
    required this.id,
    required this.updatedAt,
    this.lastReadAt,
    this.title,
    this.createdAt,
  });

  final String id;
  final int updatedAt;
  final int? lastReadAt;
  final String? title;
  final int? createdAt;
}

final Expando<Set<String>> _taken = Expando<Set<String>>();

/// Whether the read that returned [chat] from [PullSync.pullChat] stored what
/// the server says of message [id]. It did not when the server's copy was
/// older than what is stored, or lacks the message, or where the stored row
/// kept other words.
bool tookMessage(Conversation chat, String id) =>
    _taken[chat]?.contains(id) ?? true;

const Set<String> _tookNothing = {};

/// Whether the read that returned [chat] from [PullSync.pullChat] took the
/// server's copy at all: not one older than what is stored.
bool tookCopy(Conversation chat) => !identical(_taken[chat], _tookNothing);

/// The messages of a copy of a chat as the server gave it, by id: its history,
/// or the plain list of a chat kept without one. Null when it has neither.
Map<Object?, Object?>? savedMessages(Map<String, dynamic>? response) =>
    switch (response?['chat']) {
      {'history': {'messages': final Map messages}} => messages,
      {'messages': final List list} => {
        for (final entry in list.whereType<Map>()) entry['id']: entry,
      },
      _ => null,
    };

/// Notes for [tookMessage] what [response] gave the [stored] rows; with no
/// response, nothing.
@visibleForTesting
void noteTaken(
  Conversation chat, [
  Map<String, dynamic>? response,
  List<MessageRow> stored = const [],
]) {
  if (response == null) {
    _taken[chat] = _tookNothing;
    return;
  }
  final rows = {for (final row in stored) row.id: row};
  final given = savedMessages(response) ?? const {};
  _taken[chat] = {
    for (final MapEntry(key: id, value: message) in given.entries)
      if (id is String && _saysTheSame(rows[id], message)) id,
  };
}

/// Whether [row] says what the server's [message] does: its text, or where
/// there is none, the rest that makes an answer of it.
bool _saysTheSame(MessageRow? row, Object? message) {
  if (row == null || message is! Map) return true;
  final content = message['content'];
  if (content is! String) return true;
  if (content.isNotEmpty || row.content.isNotEmpty) {
    return content == row.content;
  }
  final payload = decodeJsonMap(row.payload);
  return answerParts.every(
    (part) =>
        const DeepCollectionEquality().equals(payload[part], message[part]),
  );
}

/// Watermark-delta pull (CDT-RFC-001 §7.1 + Q-03 archived sub-loop).
///
/// All timestamp comparisons are int-vs-int server epoch seconds;
/// `DateTime.now()` never participates in watermark or merge logic (REQ 5).
class PullSync {
  /// Constructor injection ONLY — no Riverpod here.
  ///
  /// [remapper] enables the §7.3 createChat crash-heal: when a pulled server
  /// chat matches the content hash of a still-pending local createChat op, the
  /// pull completes the remap (folding the `local:` row into the server row)
  /// instead of inserting a duplicate. When null (read-path-only tests) the
  /// heal is skipped and merges proceed verbatim.
  ///
  /// [parseOffload] enables worker-isolate offloading for large conversations
  /// (see [assembleConversationGuarded]). When null, assembly runs synchronously
  /// on the calling isolate — safe for tests, jank-risk for production pulls
  /// with large message counts.
  ///
  /// [readerAccountId] names the signed-in account, or null once the pull no
  /// longer reads for it. Without one a cycle leaves pins and archives to the
  /// chats it reads ([syncServerPinsAndArchives]).
  PullSync({
    required SyncApiClient client,
    required AppDatabase db,
    required ConversationLocks locks,
    IdRemapper? remapper,
    ConversationParseOffload? parseOffload,
    PulledChatParseOffload? rowsParseOffload,
    SyncItemProgressCallback? onProgress,
    void Function()? onAnswered,
    PullFetchMemo? fetchMemo,
    String? Function()? readerAccountId,
    void Function(Map<String, int> lastReadAts)? onListedReads,
  }) : _client = client,
       _db = db,
       _locks = locks,
       _remapper = remapper,
       _parseOffload = parseOffload,
       _rowsParseOffload = rowsParseOffload,
       _onProgress = onProgress,
       _onAnswered = onAnswered,
       _fetchMemo = fetchMemo,
       _readerAccountId = readerAccountId,
       _onListedReads = onListedReads;

  final SyncApiClient _client;
  final AppDatabase _db;
  final ConversationLocks _locks;
  final IdRemapper? _remapper;
  final ConversationParseOffload? _parseOffload;
  final PulledChatParseOffload? _rowsParseOffload;
  final SyncItemProgressCallback? _onProgress;

  /// Told when a stored copy ended a request in the outbox, which others may
  /// wait behind ([OutboxCompletionTries.settleAnswered]).
  final void Function()? _onAnswered;
  final PullFetchMemo? _fetchMemo;
  final String? Function()? _readerAccountId;

  /// Told when the server says each chat it listed was last read, by its id.
  final void Function(Map<String, int> lastReadAts)? _onListedReads;
  final _taskVersionsAtFetch = Expando<int>();

  /// [ChatsDao.modelListVersion] when each raw response was requested.
  final _modelListVersionsAtFetch = Expando<int>();

  /// [ChatLocks.generation] when each raw response was requested, so the merge
  /// can tell a read that a bulk barrier has since outdated.
  final _generationsAtFetch = Expando<int>();

  /// [ChatsDao.pushVersion] when each raw response was requested, so the
  /// merge can tell a copy read before a push of the chat landed.
  final _pushVersionsAtFetch = Expando<int>();

  /// [ChatsDao.localTurnVersion] when each raw response was requested, so
  /// the merge can tell a copy read before this device stored a turn.
  final _localTurnVersionsAtFetch = Expando<int>();

  /// [ChatsDao.localTitleClock] when each raw response was requested, so
  /// the merge can tell a copy read before this device wrote the title.
  final _titleClocksAtFetch = Expando<int>();

  /// [ChatsDao.localEnvelopeClock] when each raw response was requested, so
  /// the merge can tell a copy read before this device changed a chat it
  /// holds no row of.
  final _envelopeClocksAtFetch = Expando<int>();

  /// [ChatsDao.beginServerRead] as each raw response was requested.
  final _readsAt = Expando<int>();

  /// How many times a pull reads a chat whose copy comes back older than a
  /// push of it or a turn stored here, which stores none of it
  /// (`ChatMergeWriteResult.staleRead`). Past that the chat waits for the
  /// next cycle, and the cycle holds the watermark: a turn stored here doesn't
  /// stamp the server's copy as a push does, so a newer chat could otherwise
  /// carry the watermark past this one's changes.
  static const _readsWhenStale = 2;

  /// How many times [_parseWithoutDeletes] parses a copy off this isolate
  /// while deletes keep landing.
  static const _parsesWhileDeletesLand = 2;

  /// Whether the overlap-window fetch of [item] can be skipped this cycle:
  /// the same `(id, updatedAt)` was already fetched in two earlier cycles
  /// AND the local row is present, clean, body-synced, and stamped at that
  /// exact `updatedAt` — so a re-fetch could only reproduce the merge the
  /// database already holds. Any local divergence (dirty edit, remap,
  /// stub, the server's text a hold waits for) falls through to a normal
  /// fetch, as does a list envelope whose lastReadAt would change the local
  /// row's (read-state changes on the server do not bump updatedAt; the
  /// merge must still see them).
  Future<bool> _canSkipOverlapFetch(_ChangedItem item) async {
    final memo = _fetchMemo;
    if (memo == null || !memo.isConfirmed(item.id, item.updatedAt)) {
      return false;
    }
    final local = await _db.chatsDao.getChat(item.id);
    if (local == null ||
        local.dirty ||
        local.deleted ||
        !local.bodySynced ||
        local.heldTextAt != null ||
        local.serverUpdatedAt != item.updatedAt) {
      return false;
    }
    final merged = ChatsDao.mergeServerLastReadAt(
      local.lastReadAt,
      item.lastReadAt,
    );
    return merged == local.lastReadAt;
  }

  /// Runs one pull cycle. The watermark advances only when every list page
  /// and every chat fetch succeeded (REQ 5); on any failure it stays frozen
  /// and the idempotent merge makes the next run safe.
  Future<PullResult> run() async {
    _fetchMemo?.beginCycle();
    // The list pages below describe the account as of now; a bulk barrier that
    // ends before a stub is stored invalidates them.
    final cycleGeneration = _locks.generation;
    final watermark = await _db.syncMetaDao.getPullWatermark();
    final threshold = watermark - kPullOverlapSeconds;
    var maxSeen = watermark;
    // Before any list page is requested; see applyServerReadStates.
    final readStateSince = _db.chatsDao.localReadStateClock;

    // Keyed by chat id; first occurrence wins (list order is newest-first).
    final changed = <String, _ChangedItem>{};
    // Every row on the fetched pages, changed or not: a chat read or marked
    // unread elsewhere keeps its updatedAt, so only its list row says so.
    final listedReadStates = <String, int>{};
    // Those the watermark says are here already.
    final listedOlder = <String>{};
    final readAt = _db.chatsDao.beginServerRead();

    // 1+2. Main list loop. Any list-page fetch error aborts the whole cycle
    // before any chat fetch.
    try {
      var page = 1;
      var stop = false;
      while (!stop) {
        final items = await _client.getChatListPage(page);
        final changedBefore = changed.length;
        final maxSeenBefore = maxSeen;
        for (final item in items) {
          final parsed = _parseListItem(item);
          if (parsed == null) continue;
          if (parsed.lastReadAt case final lastReadAt?) {
            listedReadStates.putIfAbsent(parsed.id, () => lastReadAt);
          }
          if (parsed.updatedAt <= threshold) listedOlder.add(parsed.id);
          if (stop) continue;
          if (parsed.updatedAt > threshold) {
            changed.putIfAbsent(parsed.id, () => parsed);
            maxSeen = math.max(maxSeen, parsed.updatedAt);
          } else {
            stop = true;
          }
        }
        if (stop || items.length < kOpenWebUiChatListPageSize) break;
        if (changed.length == changedBefore && maxSeen == maxSeenBefore) break;
        page++;
      }
    } catch (error, stackTrace) {
      DebugLogger.error(
        'list-page-failed',
        scope: 'sync/pull',
        error: error,
        stackTrace: stackTrace,
      );
      return const PullResult(
        success: false,
        listFailed: true,
        watermarkAdvanced: false,
      );
    }

    // 3. Archived loop (Q-03 default: metadata only). A list-page error here
    // keeps the cycle going for already-collected chats, but success=false
    // freezes the watermark.
    var archivedListFailed = false;
    // A chat renamed here while the list is read keeps its new title.
    final titleSince = _db.chatsDao.localTitleClock;
    final envelopeSince = _db.chatsDao.localEnvelopeClock;
    final archivedChanged = <_ChangedItem>[];
    final archivedChangedIds = <String>{};
    try {
      var page = 1;
      var stop = false;
      while (!stop) {
        final items = await _client.getArchivedChatListPage(page);
        final archivedChangedBefore = archivedChanged.length;
        final maxSeenBefore = maxSeen;
        for (final item in items) {
          final parsed = _parseListItem(item);
          if (parsed == null) continue;
          if (parsed.updatedAt > threshold) {
            if (!changed.containsKey(parsed.id) &&
                archivedChangedIds.add(parsed.id)) {
              archivedChanged.add(parsed);
            }
            maxSeen = math.max(maxSeen, parsed.updatedAt);
          } else {
            stop = true;
            break;
          }
        }
        if (stop || items.length < kOpenWebUiChatListPageSize) break;
        if (archivedChanged.length == archivedChangedBefore &&
            maxSeen == maxSeenBefore) {
          break;
        }
        page++;
      }
    } catch (error, stackTrace) {
      archivedListFailed = true;
      DebugLogger.error(
        'archived-page-failed',
        scope: 'sync/pull',
        error: error,
        stackTrace: stackTrace,
      );
    }

    var failedFetches = 0;
    var staleFetches = 0;
    var foldedArchivedCount = 0;

    // Archived items: full-fetch when a synced body would otherwise go
    // stale; envelope-only stub otherwise.
    for (final item in archivedChanged) {
      try {
        final local = await _db.chatsDao.getChat(item.id);
        if (local != null && local.bodySynced) {
          changed.putIfAbsent(item.id, () => item);
          foldedArchivedCount++;
        } else {
          await _locks.runInBackground(item.id, () async {
            if (_locks.generation != cycleGeneration) {
              throw const StaleServerReadException();
            }
            // Deleted or unarchived here since the list was read, say: the
            // next cycle reads the list again.
            if (_db.chatsDao.envelopeChangedSince(item.id, envelopeSince)) {
              staleFetches++;
              return;
            }
            await _db.chatsDao.upsertEnvelopeStub(
              id: item.id,
              title: item.title ?? '',
              createdAt: item.createdAt ?? item.updatedAt,
              updatedAt: item.updatedAt,
              archived: true,
              lastReadAt: item.lastReadAt,
              readStateSince: readStateSince,
              titleSince: titleSince,
            );
          });
        }
      } catch (error, stackTrace) {
        failedFetches++;
        DebugLogger.error(
          'archived-stub-failed',
          scope: 'sync/pull',
          error: error,
          stackTrace: stackTrace,
          data: {'chatId': item.id},
        );
      }
    }

    final listed = {...changed.keys};
    final missing = <String, int>{};

    // 3a. A chat whose copy on the server was never stored here is fetched
    // whatever its date: the watermark may be past it already.
    for (final chat in await _db.chatsDao.chatsAwaitingRead()) {
      changed.putIfAbsent(
        chat.id,
        () => _ChangedItem(
          id: chat.id,
          updatedAt: chat.serverUpdatedAt,
          lastReadAt: listedReadStates[chat.id],
        ),
      );
    }

    // 3b. Pins and archives, which Open WebUI 0.13.4 makes without moving a
    // chat's updated_at, so the lists above never show them. Before the
    // fetches, whose copies are newer. Never holds the watermark.
    final accountId = _readerAccountId?.call();
    if (accountId != null && accountId.isNotEmpty) {
      await _db.dropOthers(_locks, accountId);
      await syncServerPinsAndArchives(
        client: _client,
        db: _db,
        locks: _locks,
        accountId: accountId,
        generation: cycleGeneration,
        memo: _fetchMemo,
      );
    }

    // 4. Folders (RFC §7.6, fast-forward LWW). Folder failure NEVER blocks
    // the chat watermark.
    bool? foldersFeatureEnabled;
    try {
      final before = await _db.foldersDao.beforePull();
      final (rawFolders, enabled) = await _client.getFoldersRaw();
      foldersFeatureEnabled = enabled;
      if (enabled) {
        await _db.foldersDao.replaceServerFolders(rawFolders, before: before);
      }
    } catch (error, stackTrace) {
      DebugLogger.error(
        'folders-failed',
        scope: 'sync/pull',
        error: error,
        stackTrace: stackTrace,
      );
    }

    // 5. Chat fetches: newest-first (list order already is), worker pool of
    // exactly kPullFetchConcurrency sharing one queue index.
    final toFetch = changed.values.toList(growable: false);
    _onProgress?.call(0, toFetch.length);
    final hasPendingCreateHashes = _remapper == null
        ? false
        : await _db.outboxDao.hasPendingCreateContentHashes();
    var nextIndex = 0;
    var completedFetches = 0;
    Future<void> worker() async {
      while (true) {
        if (nextIndex >= toFetch.length) return;
        final item = toFetch[nextIndex++];
        try {
          if (await _canSkipOverlapFetch(item)) {
            // Skips count as success for the watermark rule: the local row
            // provably holds this exact server state already.
            continue;
          }
          // A chat that is gone counts as success; no local change in Phase 1
          // (deletion reconcile is Phase 3). Neither it nor a chat whose
          // every copy predated a push of it is recorded as fetched: nothing
          // of it was stored.
          final fetched = await _fetchAndMerge(
            item.id,
            listLastReadAt: item.lastReadAt,
            readStateSince: readStateSince,
            hasPendingCreateHashes: hasPendingCreateHashes,
          );
          switch (fetched) {
            case _ChatFetch.stored:
              _fetchMemo?.recordFetched(item.id, item.updatedAt);
            case _ChatFetch.stale:
              if (listed.contains(item.id)) staleFetches++;
            case _ChatFetch.missing || _ChatFetch.gone:
              final memo = _fetchMemo;
              if (fetched == _ChatFetch.missing) {
                missing[item.id] = item.updatedAt;
                if (memo != null && memo.missing[item.id] != item.updatedAt) {
                  // Once: a date held for good would have every cycle read all
                  // since. Not for one asked for in every cycle anyway.
                  if (listed.contains(item.id)) staleFetches++;
                  continue;
                }
              }
              // Or every cycle would ask for it again.
              await _db.chatsDao.forgetHeldText(item.id);
          }
        } catch (error, stackTrace) {
          // One read whatever its date is asked for in every cycle anyway.
          if (listed.contains(item.id)) failedFetches++;
          DebugLogger.error(
            'chat-fetch-failed',
            scope: 'sync/pull',
            error: error,
            stackTrace: stackTrace,
            data: {'chatId': item.id},
          );
        } finally {
          completedFetches++;
          _onProgress?.call(completedFetches, toFetch.length);
        }
      }
    }

    await Future.wait([
      for (var i = 0; i < kPullFetchConcurrency; i++) worker(),
    ]);

    _fetchMemo?.missing = missing;

    // Merged chats already hold their list read state and are skipped; a
    // chat whose download failed still gets it. Best effort: a failure here
    // never holds the watermark back.
    await applyServerReadStates(
      db: _db,
      locks: _locks,
      serverLastReadAts: listedReadStates,
      since: readStateSince,
      scope: 'sync/pull',
    );
    if (_onListedReads case final told?) {
      // As this device ends up with them: a chat marked unread here is not
      // read, though the server still lists the read before that.
      final stored = await _db.chatsDao.serverChatLastReadAts();
      told({
        for (final MapEntry(key: id, value: listed) in listedReadStates.entries)
          if (stored[id] case final read?) id: math.min(listed, read),
      });
    }

    // 6. Watermark advance rule (REQ 5).
    final success = !archivedListFailed && failedFetches == 0;
    final advances = success && staleFetches == 0;
    final watermarkAdvanced = advances && maxSeen > watermark;
    if (advances) {
      await _db.syncMetaDao.setPullWatermark(maxSeen);
      _fetchMemo?.keepAfter(maxSeen - kPullOverlapSeconds);
    }

    final changedCount =
        toFetch.length + (archivedChanged.length - foldedArchivedCount);
    DebugLogger.log(
      'cycle-done',
      scope: 'sync/pull',
      data: {
        'changed': changedCount,
        'failed': failedFetches,
        'stale': staleFetches,
        'watermark': maxSeen,
        'advanced': watermarkAdvanced,
        'folders': foldersFeatureEnabled,
      },
    );
    return PullResult(
      success: success,
      changedChats: changedCount,
      failedFetches: failedFetches,
      listFailed: archivedListFailed,
      watermarkAdvanced: watermarkAdvanced,
      foldersFeatureEnabled: foldersFeatureEnabled,
      notHeld: await _db.chatsDao.notHeld(listedOlder, readAt: readAt),
    );
  }

  // ---- SyncEntityAdapter seam (CDT-RFC-001 Phase 5) ----
  //
  // These expose the GENUINELY-shared chat pull surface to [ChatAdapter] so the
  // drainer/seam can treat chats and notes uniformly. The chat-only axes — the
  // Q-03 archived sub-loop, §7.6 folders, and the §7.3 createChat crash-heal —
  // are NOT here: they stay in the concrete [run] orchestrator above (the
  // archived loop folds into the SAME watermark/worker-pool as the main list, a
  // coupling that the generic `runPullFor` driver deliberately does not model —
  // see the seam's anti-over-abstraction caveat). So `runPullFor` drives NOTES
  // and the chat-only [run] keeps its integrated orchestration; both share the
  // merge/list/fetch primitives below.

  /// One MAIN-list page as generic [SyncListItem]s (epoch SECONDS), newest
  /// first. Excludes the archived list (a chat-only axis kept inside [run]).
  Future<List<SyncListItem>> mainListPage(int page) async {
    final items = await _client.getChatListPage(page);
    return [
      for (final item in items)
        if (_parseListItem(item) case final p?)
          SyncListItem(id: p.id, updatedAt: p.updatedAt, envelope: item),
    ];
  }

  /// Reads chat [chatId] when it was joined with no copy of the server's read
  /// since, to merge what other devices did in it. Whether it did. Throws when
  /// no copy was stored: a 404 may come from a proxy, as Open WebUI answers 401
  /// for a chat it doesn't have.
  Future<bool> readIfUnread(String chatId) async {
    Future<bool> unread() async =>
        (await _db.chatsDao.getChat(chatId))?.lacksServerCopy ?? false;
    if (!await unread()) return false;
    await pullChat(chatId);
    if (await unread()) throw StateError('no copy of $chatId was stored');
    return true;
  }

  /// Full `ChatResponse` fetch; null on 404. Adapter seam.
  Future<Map<String, dynamic>?> fetchChatRaw(String id) async {
    final taskVersion = _db.chatsDao.taskEventVersion(id);
    final modelListVersion = _db.chatsDao.modelListVersion(id);
    final pushVersion = _db.chatsDao.pushVersion(id);
    final localTurnVersion = _db.chatsDao.localTurnVersion(id);
    final titleClock = _db.chatsDao.localTitleClock;
    final envelopeClock = _db.chatsDao.localEnvelopeClock;
    final readAt = _db.chatsDao.beginServerRead();
    final generation = _locks.generation;
    final response = await _client.getChatRaw(id);
    if (response != null) {
      _taskVersionsAtFetch[response] = taskVersion;
      _modelListVersionsAtFetch[response] = modelListVersion;
      _pushVersionsAtFetch[response] = pushVersion;
      _localTurnVersionsAtFetch[response] = localTurnVersion;
      _titleClocksAtFetch[response] = titleClock;
      _envelopeClocksAtFetch[response] = envelopeClock;
      _readsAt[response] = readAt;
      _generationsAtFetch[response] = generation;
    }
    return response;
  }

  /// Lock + one-tx merge of a raw `ChatResponse` map with `listLastReadAt: null`
  /// (the max() rule preserves the local value). Returns `mustPush`. Adapter
  /// seam — the archived path inside [run] supplies a real lastReadAt and is NOT
  /// routed here.
  Future<bool> mergeChatResponseForAdapter(Map<String, dynamic> resp) async =>
      (await _mergeChatResponse(resp, listLastReadAt: null)).mustPush;

  /// Single-chat pull. `getChatRaw` null (404) -> returns null, no local
  /// change (deletion reconcile is Phase 3). Otherwise lock + upsert
  /// (`listLastReadAt: null` — the max() rule preserves the local value) and
  /// return the assembled [Conversation].
  ///
  /// When [storeIf] rejects the response, nothing is stored and the
  /// conversation is parsed straight from that same response, so a caller
  /// that may not keep the chat still downloads it only once. A read that a
  /// bulk change has since outdated comes back as null, as when storing.
  ///
  /// A copy read before a push of the chat landed stores nothing, so the
  /// chat is read again (see [_readsWhenStale]); past that the stored chat,
  /// as pushed, is returned. A chat whose body was never stored has none to
  /// return: the last copy read is returned, unstored, without the messages
  /// whose delete waits or has landed here, which it may still hold.
  Future<Conversation?> pullChat(
    String chatId, {
    bool Function(Map<String, dynamic> response)? storeIf,
  }) async {
    final reader = _readerAccountId?.call();
    for (var read = 1; ; read++) {
      final resp = await fetchChatRaw(chatId);
      if (resp == null || _db.isClosing) return null;
      if ((storeIf != null && !storeIf(resp)) ||
          isUnlistedChatResponse(resp) ||
          _readerAccountId != null &&
              await _db.keepsOut(_locks, resp, reader: reader)) {
        final fetchedGeneration = _generationsAtFetch[resp];
        bool outdated() =>
            fetchedGeneration != null && fetchedGeneration != _locks.generation;
        if (outdated()) return null;
        final parseOffload = _parseOffload;
        final parsed = parseOffload != null
            ? await parseOffload(resp)
            : parseFullConversationModel(resp);
        // Parsed off the lock: an account-wide change may have ended since.
        return outdated() ? null : parsed;
      }
      final id = resp['id'] is String ? resp['id'] as String : chatId;
      final ({bool readAgain, Conversation? conversation}) pulled;
      try {
        pulled = await _locks.runInBackground(id, () async {
          // Asked for by name, so what the server says now wins over a same-
          // second copy stored a moment ago (see `refreshWhenClean`).
          final merged = await _upsertServerChatUnlocked(
            resp,
            listLastReadAt: null,
            refreshWhenClean: true,
            untilLeft: true,
          );
          if (merged.staleRead && read < _readsWhenStale) {
            return (readAgain: true, conversation: null);
          }
          final chat = await _db.chatsDao.getChat(id);
          if (chat == null) return (readAgain: false, conversation: null);
          // Parsed under the lock, as the stored chat is assembled: an
          // account-wide change waits for it.
          if (merged.staleRead && !chat.bodySynced) {
            final parsed = await _parseWithoutDeletes(id, resp);
            noteTaken(parsed);
            return (readAgain: false, conversation: parsed);
          }
          final messages = await _db.messagesDao.getForChat(id);
          final stored = await assembleConversationGuarded(
            chat,
            messages,
            offload: _parseOffload,
          );
          noteTaken(stored, merged.staleRead ? null : resp, messages);
          return (readAgain: false, conversation: stored);
        });
      } on StaleServerReadException {
        // A bulk change ended while this was in flight: nothing is stored, as
        // for a chat the server no longer has.
        return null;
      }
      if (!pulled.readAgain) return pulled.conversation;
    }
  }

  /// Lets chat [id] go if it is somebody else's, stored as the account's once.
  Future<OthersChat> dropIfOthers(String id) =>
      _db.dropIfOthers(_locks, id, reader: _readerAccountId?.call());

  /// [resp], a copy of chat [id], parsed without the messages whose delete
  /// waits or has landed here, as `readChatWithoutUnsentDeletes` reads a chat
  /// whose pushes keep landing.
  ///
  /// A delete can land while the copy is parsed, since noting it takes no
  /// chat lock. The copy is then parsed again without it: off this isolate
  /// [_parsesWhileDeletesLand] times at most, then on it, where nothing can
  /// land between the last look at the deletes and the return.
  Future<Conversation> _parseWithoutDeletes(
    String id,
    Map<String, dynamic> resp,
  ) async {
    final ids = await _db.chatsDao.messagesDeletedHere(id);
    final (:rows, prints: _) = await _rowsOf(resp);
    for (var parses = 0; ; parses++) {
      final without = chatResponseWithoutMessages(resp, rows, ids);
      final parseOffload = parses < _parsesWhileDeletesLand
          ? _parseOffload
          : null;
      final conversation = parseOffload != null
          ? await parseOffload(without)
          : parseFullConversationModel(without);
      final landed = _db.chatsDao.landedMessageDeletes(id);
      if (ids.containsAll(landed)) {
        return withQuestionHeldAgain(conversation, rows, ids);
      }
      ids.addAll(landed);
    }
  }

  Future<PulledChat> _rowsOf(Map<String, dynamic> resp) async {
    final rowsParser = _rowsParseOffload;
    return rowsParser != null &&
            (_chatMessageCount(resp) > kLocalConversationWorkerThreshold ||
                _chatMessageTextExceeds(
                  resp,
                  kLocalConversationWorkerPayloadThreshold,
                ))
        ? await rowsParser(resp)
        : parsePulledChatWorker(resp);
  }

  /// Reads chat [id] and merges the copy under its lock, reading it again
  /// while the copy predates a push of the chat or a turn stored here (see
  /// [_readsWhenStale]).
  Future<_ChatFetch> _fetchAndMerge(
    String id, {
    required int? listLastReadAt,
    int? readStateSince,
    bool? hasPendingCreateHashes,
  }) async {
    for (var read = 1; read <= _readsWhenStale; read++) {
      final resp = await fetchChatRaw(id);
      if (resp == null) return _ChatFetch.missing;
      final merged = await _mergeChatResponse(
        resp,
        listLastReadAt: listLastReadAt,
        readStateSince: readStateSince,
        hasPendingCreateHashes: hasPendingCreateHashes,
      );
      if (merged.deletedHere) return _ChatFetch.gone;
      if (!merged.staleRead) return _ChatFetch.stored;
      DebugLogger.log(
        'read-before-push',
        scope: 'sync/pull',
        data: {'chatId': id, 'read': read},
      );
    }
    return _ChatFetch.stale;
  }

  /// Lock + one-transaction merge of a raw `ChatResponse` map (REQ 1/3).
  /// Returns the upsert's result (see [_upsertServerChatUnlocked]).
  Future<_ChatMerge> _mergeChatResponse(
    Map<String, dynamic> resp, {
    required int? listLastReadAt,
    int? readStateSince,
    bool? hasPendingCreateHashes,
  }) async {
    final id = resp['id'] is String ? resp['id'] as String : '';
    if (id.isEmpty) {
      throw const FormatException('ChatResponse without a string id');
    }
    // Not known yet, the account is the one whose lists named the chat.
    if (_readerAccountId?.call() case final reader?
        when await _db.keepsOut(_locks, resp, reader: reader)) {
      return (mustPush: false, staleRead: false, deletedHere: true);
    }
    return _locks.runInBackground(id, () {
      return _upsertServerChatUnlocked(
        resp,
        listLastReadAt: listLastReadAt,
        readStateSince: readStateSince,
        hasPendingCreateHashes: hasPendingCreateHashes,
      );
    });
  }

  /// Caller must hold the chat lock. ONE drift transaction per chat inside the
  /// DAO (REQ 1), so the list stream emits once per chat merge. Returns whether
  /// the merge owed a push (REQ 4) — used by the [ChatAdapter] seam's
  /// `mergeServer` — and whether the copy predated a push of the chat, so
  /// nothing of it was stored (`ChatMergeWriteResult.staleRead`): the pull
  /// paths read the chat again then -- or whether the chat was deleted here
  /// since the copy was read, so there is nothing to store or read.
  Future<_ChatMerge> _upsertServerChatUnlocked(
    Map<String, dynamic> resp, {
    required int? listLastReadAt,
    int? readStateSince,
    bool? hasPendingCreateHashes,
    bool refreshWhenClean = false,
    bool untilLeft = false,
  }) async {
    final fetchedGeneration = _generationsAtFetch[resp];
    if (fetchedGeneration != null && fetchedGeneration != _locks.generation) {
      throw const StaleServerReadException();
    }
    final id = resp['id'] as String;
    // A model picked here since this copy was read stays: the copy holds the
    // list from before, and the server keeps the chat's date on a model
    // change, so its age shows nowhere else.
    final modelsFetchedAt = _modelListVersionsAtFetch[resp];
    final chatBody = resp['chat'];
    final readBeforeWrite =
        modelsFetchedAt != null &&
        modelsFetchedAt != _db.chatsDao.modelListVersion(id);
    final unconfirmed = _db.chatsDao.hasUnconfirmedModelList(id);
    if (chatBody is Map && (readBeforeWrite || unconfirmed)) {
      final picked = await _db.chatsDao.storedChatModels(id);
      if (picked != null) {
        if (!readBeforeWrite &&
            const DeepCollectionEquality().equals(chatBody['models'], picked)) {
          // A copy read after the list was written carries it: the server
          // has it.
          _db.chatsDao.confirmModelList(id);
        } else {
          chatBody['models'] = picked;
        }
      }
    }
    final createdAt = _asEpochSeconds(resp['created_at']) ?? 0;
    final updatedAt = _asEpochSeconds(resp['updated_at']) ?? 0;
    final stored = await _db.chatsDao.getChat(id);
    final envelopesAtFetch = _envelopeClocksAtFetch[resp];
    if (stored == null) {
      // Deleted here since: dropped before anything below can store it, the
      // crash-heal included. It is not asked for again, as Open WebUI answers
      // 401 for a chat it does not have.
      if (_db.chatsDao.deletedAfterRead(id, _readsAt[resp])) {
        return (mustPush: false, staleRead: false, deletedHere: true);
      }
      // Changed here with no row to take it: only the server has the change.
      if (envelopesAtFetch != null &&
          _db.chatsDao.envelopeChangedSince(id, envelopesAtFetch)) {
        return (mustPush: false, staleRead: true, deletedHere: false);
      }
    }
    Map<String, dynamic> previous = const {};
    if (stored != null) {
      try {
        final decoded = jsonDecode(stored.meta);
        if (decoded is Map) previous = Map<String, dynamic>.from(decoded);
      } on FormatException {
        /* Treat malformed stored metadata as absent. */
      }
    }
    final rawMeta = resp['meta'];
    // Server metadata is authoritative when supplied, even when empty. Only
    // the reserved checklist field survives a response that omits tasks.
    final meta = rawMeta is Map
        ? Map<String, dynamic>.from(rawMeta)
        : Map<String, dynamic>.from(previous);
    meta.remove('_conduit_tasks');
    // Open WebUI 0.14.0 stores the checklist as `todos`.
    final tasks = resp['todos'] ?? resp['tasks'];
    final fetchedAt = _taskVersionsAtFetch[resp];
    final hasNewerTaskEvent =
        fetchedAt != null && fetchedAt != _db.chatsDao.taskEventVersion(id);
    if (tasks is List && !hasNewerTaskEvent) {
      meta['_conduit_tasks'] = tasks;
    } else {
      final retainedTasks =
          _db.chatsDao.pendingServerTasks(id) ?? previous['_conduit_tasks'];
      if (retainedTasks != null) meta['_conduit_tasks'] = retainedTasks;
    }
    final (:rows, :prints) = await _rowsOf(resp);
    final readAt = _readsAt[resp];
    final shareId = resp['share_id'] is String
        ? resp['share_id'] as String
        : null;

    // §7.3: this may be the chat a creation here made, whose reply was lost or
    // is still on its way. Then the chat here takes its id, and the copy is
    // merged into it below as into any other, rather than stored beside it.
    await _tryHealCreate(
      rows: rows,
      serverId: id,
      serverCreatedAt: createdAt,
      serverUpdatedAt: updatedAt,
      hasPendingCreateHashes: hasPendingCreateHashes,
    );

    // §7.4 three-way merge runs inside ONE drift transaction in the DAO
    // (REQ §10.1); the dirty read + decision + write are atomic under the chat
    // lock we already hold.
    final pushedAtFetch = _pushVersionsAtFetch[resp];
    final turnsAtFetch = _localTurnVersionsAtFetch[resp];
    final titlesAtFetch = _titleClocksAtFetch[resp];
    final answers = savedMessages(resp);
    if (untilLeft && _db.isClosing) throw const StaleServerReadException();
    final (write, settled) = await _db.transaction(() async {
      final write = await _db.chatsDao.mergeServerChat(
        server: rows,
        readAt: readAt,
        shareId: shareId,
        userId: resp['user_id']?.toString(),
        meta: meta,
        listLastReadAt: listLastReadAt,
        readStateSince: readStateSince,
        refreshWhenClean: refreshWhenClean,
        readBeforeLocalWrite:
            (pushedAtFetch != null &&
                pushedAtFetch != _db.chatsDao.pushVersion(id)) ||
            (turnsAtFetch != null &&
                turnsAtFetch != _db.chatsDao.localTurnVersion(id)) ||
            (titlesAtFetch != null &&
                _db.chatsDao.titleWrittenSince(id, titlesAtFetch)),
      );
      if (write.stored) {
        await _db.messagesDao.notePulledCopy(
          id,
          prints,
          rowsKept: write.outcome == MergeOutcome.noRemoteChange,
        );
      }
      // The answer and the end of its request show together.
      final settled =
          write.stored &&
          answers != null &&
          await _db.outboxDao.settleAnswered(
            id,
            (answerId) => _storesFinished(id, answerId, answers, rows.messages),
          );
      return (write, settled);
    });

    // A stored copy stored the checklist events kept for the chat, or a
    // task list newer than them. A copy that stored nothing stored neither:
    // the events wait for one that does.
    if (!write.staleRead) _db.chatsDao.clearPendingServerTasks(id);
    if (settled) _onAnswered?.call();

    // REQ 4: a merge that retained local-dirty content diverges from the
    // server, so it must be pushed. ChatsDao reasserts the updateChat op inside
    // the merge transaction so dirty rows and outbox state stay atomic.
    return (
      mustPush: write.mustPush,
      staleRead: write.staleRead,
      deletedHere: write.deletedHere,
    );
  }

  /// Whether the server's copy of chat [chatId], just merged, has answer
  /// [answerId] finished and it is stored so. The merge leaves the row as it is
  /// where the copy is dated as the last one (whole seconds), so one that says
  /// less takes the answer here; one edited here since keeps its words.
  Future<bool> _storesFinished(
    String chatId,
    String answerId,
    Map<Object?, Object?> answers,
    List<MessageRowData> given,
  ) async {
    final answer = answers[answerId];
    if (answer is! Map || !savedAnswerFinished(answer)) return false;
    final chat = await _db.chatsDao.getChat(chatId);
    final row = await _db.messagesDao.getMessage(chatId, answerId);
    if (chat == null || row == null) return false;
    if (decodeJsonMap(row.payload)['done'] == true &&
        _saysTheSame(row, answer)) {
      return true;
    }
    final copy = given.where((message) => message.id == answerId).firstOrNull;
    if (copy == null || row.dirty && row.content.isNotEmpty) return false;
    final place = chatRowsFromDb(chat, [row]).messages.single;
    return _db.messagesDao.upsertLocalEcho(answerAt(copy, place));
  }

  /// Joins the chat here whose creation made [rows], if one waits
  /// ([isSentChat]), and ends that creation. Not one the drainer has: that one
  /// joins with the server's reply.
  Future<void> _tryHealCreate({
    required ChatRows rows,
    required String serverId,
    required int serverCreatedAt,
    required int serverUpdatedAt,
    bool? hasPendingCreateHashes,
  }) async {
    final remapper = _remapper;
    // Every empty chat reads the same: it names no create.
    if (remapper == null || rows.messages.isEmpty) return;
    if (!(hasPendingCreateHashes ??
        await _db.outboxDao.hasPendingCreateContentHashes())) {
      return;
    }
    OutboxOp? claimed;
    for (final create in await _db.outboxDao.waitingCreations()) {
      final local = await chatOfCreation(_db, create);
      if (isSentChat(rows, create, local: local) &&
          await _db.outboxDao.claimWaiting(create.seq)) {
        claimed = create;
        break;
      }
    }
    if (claimed == null) return;
    final op = claimed;
    final localId = op.chatId!;
    if (localId == serverId) {
      // The op was already repointed to this server id by a prior heal/remap.
      // The server chat exists, so satisfy the create and let the normal upsert
      // refresh the row.
      await _db.outboxDao.markDone(op.seq);
      return;
    }

    DebugLogger.log(
      'create-crash-heal',
      scope: 'sync/pull',
      data: {'from': localId, 'to': serverId, 'seq': op.seq},
    );
    try {
      // We already hold the SERVER id lock (this merge runs under it). The
      // create op was claimed before this LOCAL lock, so a drain worker cannot
      // concurrently claim it and enter pushCreateChat with the opposite lock
      // order.
      await _locks.runExclusive(localId, () async {
        await remapper.remapChat(
          localId: localId,
          serverId: serverId,
          serverCreatedAt: serverCreatedAt,
          serverUpdatedAt: serverUpdatedAt,
          isReply: false,
        );
        // With no chat here any more there is nothing to join, and nothing to
        // create either: the op is done all the same.
        //
        // The remap repointed the claimed createChat op's chat_id to the server
        // id (§7.3). The chat now exists server-side, so the create is
        // satisfied: drop the op so the drainer never re-POSTs it.
        await _db.outboxDao.markDone(op.seq);
      });
    } catch (error, stackTrace) {
      DebugLogger.error(
        'create-crash-heal-failed',
        scope: 'sync/pull',
        error: error,
        stackTrace: stackTrace,
        data: {'from': localId, 'to': serverId, 'seq': op.seq},
      );
      await _db.outboxDao.markDeferred(
        op.seq,
        error: 'create crash-heal failed: $error',
        nextAttemptAt: 0,
      );
      Error.throwWithStackTrace(error, stackTrace);
    }
  }

  _ChangedItem? _parseListItem(Map<String, dynamic> item) {
    final id = item['id'];
    final updatedAt = _asEpochSeconds(item['updated_at']);
    if (id is! String || id.isEmpty || updatedAt == null) {
      DebugLogger.warning(
        'malformed-list-item',
        scope: 'sync/pull',
        data: {'item': item.toString()},
      );
      return null;
    }
    return _ChangedItem(
      id: id,
      updatedAt: updatedAt,
      lastReadAt: _asEpochSeconds(item['last_read_at']),
      title: item['title'] is String ? item['title'] as String : null,
      createdAt: _asEpochSeconds(item['created_at']),
    );
  }

  /// Server epoch seconds; never derived from the device clock (REQ 5).
  static int? _asEpochSeconds(Object? value) {
    return _parseServerEpochSeconds(value);
  }
}

/// What the merge of one read copy came to.
typedef _ChatMerge = ({bool mustPush, bool staleRead, bool deletedHere});

/// What a pull's read of one chat came to.
enum _ChatFetch {
  /// A copy was stored.
  stored,

  /// The server answered 404 for the chat.
  missing,

  /// The chat was deleted here meanwhile.
  gone,

  /// Every copy read predated a push of the chat or a turn stored here.
  stale,
}
