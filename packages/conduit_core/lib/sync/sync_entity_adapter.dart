import 'dart:convert';
import 'dart:math' as math;

import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/outbox_dao.dart';

import 'package:conduit_core/utils/debug_logger.dart';
import 'package:conduit_core/sync/pull_sync.dart' show PullFetchMemo;
import 'package:conduit_core/sync/sends_ahead.dart';

/// Reports completed full-entity fetches once a pull has discovered its total.
typedef SyncItemProgressCallback = void Function(int completed, int total);

/// Decodes a JSON outbox-op `payload` string to a `Map<String, dynamic>`,
/// returning an empty map when the payload is absent or not a JSON object.
/// Shared by the sync-package adapters/drainer (CDT-RFC-001 Phase 5).
Map<String, dynamic> decodeOutboxPayload(String raw) {
  try {
    final decoded = jsonDecode(raw);
    if (decoded is Map<String, dynamic>) return decoded;
    if (decoded is Map) {
      return decoded.map((key, value) => MapEntry(key.toString(), value));
    }
    return <String, dynamic>{};
  } on FormatException {
    return <String, dynamic>{};
  }
}

/// One changed list item in an entity's OWN clock unit (CDT-RFC-001 Phase 5
/// seam). Deliberately MINIMAL: `{id, updatedAt int64}` plus an opaque
/// [envelope] passthrough so a chat list item can carry its archived/lastRead
/// fields without those leaking into the interface (anti-over-abstraction: no
/// requestCompletion, no archived/folders branches here).
class SyncListItem {
  const SyncListItem({required this.id, required this.updatedAt, this.envelope})
    : skip = false;

  const SyncListItem.skip()
    : id = '',
      updatedAt = 0,
      envelope = null,
      skip = true;

  final String id;

  /// THIS entity's clock unit (chat = epoch seconds; note = nanoseconds). The
  /// driver only does `updatedAt > wm - overlap` and `max`; it NEVER converts.
  final int updatedAt;

  /// Opaque per-entity passthrough (e.g. the raw chat list map). The generic
  /// driver only passes it through to [mergeServer] when the adapter explicitly
  /// declares [SyncEntityAdapter.listEnvelopeIsFullRaw].
  final Map<String, dynamic>? envelope;

  /// A malformed server row that still occupies one page slot. The pull driver
  /// ignores it for fetch/watermark decisions while preserving page length, so
  /// one bad item cannot shorten pagination or freeze the entire pull.
  final bool skip;
}

/// A [SyncEntityAdapter] whose parked ops can be worth sending again once
/// what refused them has passed.
abstract interface class ParkedOpRecovery {
  /// Re-arms each of this adapter's parked ops that can now go
  /// ([OutboxDao.requeueParked]). Returns whether one could not be told
  /// either way, and is worth asking about again.
  Future<bool> rearmRecoverable({required int nowEpochSeconds});
}

/// An adapter some of whose ops need the server's copy read first.
abstract interface class ReadsBeforePush {
  /// Reads what [op] needs, if anything. Whether it did, which may have changed
  /// or ended the op. Throws when it could not: then the op waits.
  Future<bool> readBeforePush(OutboxOp op);
}

/// An adapter that can tell whether an entity needs reading again.
abstract interface class KnowsWhatItHolds {
  /// Whether this device holds [item] as the server had it at its date, with
  /// nothing of its own still to send.
  Future<bool> holdsAsListed(SyncListItem item);
}

/// The honest shared surface of the two real sync entities — chats and notes
/// (CDT-RFC-001 Phase 5). Extracted AFTER both concrete impls existed, per the
/// design's "lift from the two real adapters, never speculatively" rule.
///
/// What is DELIBERATELY absent (each impl owns it, no contortion):
///   * the blob-vs-flat-doc mapper (ChatBlobMapper.blobToRows vs note_mapper) —
///     [mergeServer]/[fetchRaw]/[pushOp] take/return RAW MAPS;
///   * the merge strategy (three-way vs field-LWW+conflict-copy) — both return
///     `bool mustPush` from [mergeServer]; NO mergeStrategy enum;
///   * the clock unit — [pullOverlap] and each [SyncListItem.updatedAt] carry it
///     IMPLICITLY; the driver reads each adapter's OWN [watermarkKey] so the
///     seconds-vs-ns domains never meet (R-09);
///   * chat-only axes (archived sub-loop, folders, requestCompletion) — those
///     stay in a chat-only pre/post path the chat orchestrator runs around
///     [runPullFor], NOT in this interface.
abstract interface class SyncEntityAdapter {
  /// `sync_meta` key for THIS entity's pull watermark. R-09: per-entity-type,
  /// NEVER cross-read (chat `pull_watermark` seconds; note
  /// `notes_pull_watermark` nanoseconds).
  String get watermarkKey;

  /// Overlap window in THIS entity's clock unit (chat: kPullOverlapSeconds;
  /// note: kNotePullOverlapNs). The unit lives ENTIRELY here.
  int get pullOverlap;

  /// True when [kind] is one this adapter executes. The drainer routes by
  /// ownership instead of a hardcoded switch.
  bool ownsKind(OutboxKind kind);

  /// One list page in THIS entity's clock unit, newest-first.
  Future<List<SyncListItem>> getListPage(int page);

  /// The list page size; the driver stops paging when a page returns fewer.
  int get listPageSize;

  /// True when [SyncListItem.envelope] is already a full raw entity response
  /// suitable for [mergeServer]. Chats return only metadata in list pages, so
  /// they keep this false and still call [fetchRaw]; notes also keep this false
  /// because the list endpoint truncates `data.content.md` to 1000 chars and is
  /// only authoritative for `{id, updated_at}`.
  bool get listEnvelopeIsFullRaw;

  /// Full fetch of one entity; null on 404 (or not-ours, treated as gone).
  Future<Map<String, dynamic>?> fetchRaw(String id);

  /// Lock + one-tx merge of one raw server map. Returns `mustPush` (the merge
  /// retained local-dirty content that still owes a push) — exactly
  /// `ChatMergeWriteResult.mustPush` / `NoteMergeWriteResult.mustPush`. The
  /// strategy (three-way vs field-LWW+conflict-copy) lives entirely inside.
  Future<bool> mergeServer(Map<String, dynamic> raw);

  /// Executes one owned outbox op (replaces the drainer's hardcoded per-kind
  /// switch for this adapter's kinds).
  Future<void> pushOp(OutboxOp op);
}

/// Outcome of one generic pull pass over a single adapter's MAIN list.
class AdapterPullResult {
  const AdapterPullResult({
    required this.success,
    required this.changed,
    required this.failedFetches,
    this.listFailed = false,
    required this.watermarkAdvanced,
    required this.maxSeen,
  });

  final bool success;
  final int changed;
  final int failedFetches;

  /// The list could not be read, so nothing was fetched.
  final bool listFailed;
  final bool watermarkAdvanced;

  /// The highest `updatedAt` observed this pass, in the adapter's clock unit
  /// (the new watermark value when it advanced).
  final int maxSeen;
}

/// Worker-pool fan-out for pull fetches — the SINGLE source of truth for both
/// the generic note driver here and the chat [kPullFetchConcurrency] (which
/// derives from this), so the two can never silently diverge.
const int kAdapterPullFetchConcurrency = 4;

/// Runs [read] for each of [items], [kAdapterPullFetchConcurrency] at a time, each
/// once the messages of [sends] have passed.
Future<void> readFourAtATime<T>(
  List<T> items,
  SendsAhead? sends,
  Future<void> Function(T item) read,
) async {
  var next = 0;
  Future<void> worker() async {
    while (next < items.length) {
      await sends?.letThemPass();
      if (next < items.length) await read(items[next++]);
    }
  }

  await Future.wait([
    for (var i = 0; i < kAdapterPullFetchConcurrency; i++) worker(),
  ]);
}

/// The GENERIC watermark-delta pull driver, lifted verbatim from
/// `PullSync.run`'s main loop (CDT-RFC-001 §7.1) and parameterized over a
/// [SyncEntityAdapter]. It does ONLY the entity-agnostic spine:
///   list → `updatedAt > watermark - overlap` early-stop → newest-first
///   worker-pool full-fetch → `mergeServer` → watermark advance.
///
/// It reads + writes the adapter's OWN [SyncEntityAdapter.watermarkKey] via the
/// generic `sync_meta` get/setValue, so the chat (seconds) and note
/// (nanoseconds) clocks NEVER meet — seconds-vs-ns is structurally impossible
/// here (R-09). Chat-only axes (archived, folders, crash-heal) are NOT here;
/// the chat orchestrator wraps this call with those as pre/post hooks.
///
/// [missing] holds the listed entities the last cycle got no answer for, by
/// their dates, as `PullFetchMemo.missing` does for chats: each is asked for
/// once more before the watermark passes it.
///
/// With a [memo], what it has confirmed and a [KnowsWhatItHolds] adapter holds
/// is not read again: the overlap lists all that is as new as the newest one in
/// every cycle.
Future<AdapterPullResult> runPullFor(
  SyncEntityAdapter adapter, {
  required AppDatabase db,
  SyncItemProgressCallback? onProgress,
  Map<String, int>? missing,
  PullFetchMemo? memo,
}) async {
  final watermark = await _readWatermark(db, adapter.watermarkKey);
  final threshold = watermark - adapter.pullOverlap;
  var maxSeen = watermark;

  final sends = sendsAheadOf(adapter);

  // Keyed by id; first occurrence wins (list order is newest-first).
  final changed = <String, SyncListItem>{};

  try {
    var page = 1;
    var stop = false;
    while (!stop) {
      await sends?.letThemPass();
      final items = await adapter.getListPage(page);
      final changedBefore = changed.length;
      final maxSeenBefore = maxSeen;
      for (final item in items) {
        if (item.skip) continue;
        if (item.updatedAt > threshold) {
          changed.putIfAbsent(item.id, () => item);
          maxSeen = math.max(maxSeen, item.updatedAt);
        } else {
          stop = true;
          break;
        }
      }
      if (stop || items.length < adapter.listPageSize) break;
      if (changed.length == changedBefore && maxSeen == maxSeenBefore) break;
      page++;
    }
  } catch (error, stackTrace) {
    DebugLogger.error(
      'list-page-failed',
      scope: 'sync/pull',
      error: error,
      stackTrace: stackTrace,
      data: {'watermarkKey': adapter.watermarkKey},
    );
    return AdapterPullResult(
      success: false,
      changed: 0,
      failedFetches: 0,
      listFailed: true,
      watermarkAdvanced: false,
      maxSeen: watermark,
    );
  }

  final toFetch = changed.values.toList(growable: false);
  onProgress?.call(0, toFetch.length);
  var completedFetches = 0;
  var failedFetches = 0;
  var asksAgain = false;
  final missingNow = <String, int>{};
  await readFourAtATime(toFetch, sends, (item) async {
    try {
      if (memo != null &&
          memo.isConfirmed(item.id, item.updatedAt) &&
          adapter is KnowsWhatItHolds &&
          await (adapter as KnowsWhatItHolds).holdsAsListed(item)) {
        return;
      }
      final resp = adapter.listEnvelopeIsFullRaw && item.envelope != null
          ? item.envelope
          : await adapter.fetchRaw(item.id);
      if (resp == null) {
        // Server-deleted, and reconcile handles the purge; or a proxy's 404.
        missingNow[item.id] = item.updatedAt;
        if (missing != null && missing[item.id] != item.updatedAt) {
          asksAgain = true;
        }
        return;
      }
      await adapter.mergeServer(resp);
      memo?.recordFetched(item.id, item.updatedAt);
    } catch (error, stackTrace) {
      failedFetches++;
      DebugLogger.error(
        'fetch-failed',
        scope: 'sync/pull',
        error: error,
        stackTrace: stackTrace,
        data: {'id': item.id, 'watermarkKey': adapter.watermarkKey},
      );
    } finally {
      completedFetches++;
      onProgress?.call(completedFetches, toFetch.length);
    }
  });

  missing
    ?..clear()
    ..addAll(missingNow);

  final success = failedFetches == 0;
  final advances = success && !asksAgain;
  final written =
      advances &&
      await _writeWatermark(
        db,
        adapter.watermarkKey,
        maxSeen,
        readAt: watermark,
      );
  if (written) memo?.keepAfter(maxSeen - adapter.pullOverlap);
  return AdapterPullResult(
    success: success,
    changed: toFetch.length,
    failedFetches: failedFetches,
    watermarkAdvanced: written && maxSeen > watermark,
    maxSeen: maxSeen,
  );
}

Future<int> _readWatermark(AppDatabase db, String key) async {
  final raw = await db.syncMetaDao.getValue(key);
  return int.tryParse(raw ?? '') ?? 0;
}

/// Not over one set back since the pull read it ([NotesDao.dropRefusedDelete]):
/// the next pull is to look back that far. Whether it was written.
Future<bool> _writeWatermark(
  AppDatabase db,
  String key,
  int value, {
  required int readAt,
}) => db.transaction(() async {
  if (await _readWatermark(db, key) < readAt) return false;
  await db.syncMetaDao.setValue(key, '$value');
  return true;
});
