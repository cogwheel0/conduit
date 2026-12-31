import 'dart:math' as math;

import 'package:dio/dio.dart';
import 'package:drift/drift.dart' show BooleanExpressionOperators, Value;

import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/chats_dao.dart';
import 'package:conduit_core/database/daos/missing_chats.dart';

import 'package:conduit_core/utils/debug_logger.dart';

import 'package:conduit_core/sync/chat_locks.dart';

import 'package:conduit_core/sync/clock.dart';

import 'package:conduit_core/sync/pull_sync.dart'
    show kOpenWebUiChatListPageSize, kPullOverlapSeconds;
import 'package:conduit_core/sync/read_state_sync.dart';
import 'package:conduit_core/sync/sends_ahead.dart' show forLocked;
import 'package:conduit_core/sync/sync_api_client.dart';

/// Why a reconcile was requested (CDT-RFC-001 §7.5 throttle).
enum ReconcileReason {
  /// User pulled-to-refresh: always runs, bypassing the 24h throttle.
  manualRefresh,

  /// The server is known to list what this device lacks: always runs.
  lacksSome,

  /// Background/engine trigger: runs at most once per [kReconcileMinIntervalSeconds].
  background,
}

/// ≤ once / 24h (§7.5) for the background reason.
const int kReconcileMinIntervalSeconds = 86400;

/// Safety valve (§7.5): if more than this fraction of the local server-keyed
/// chats come back as reconcile candidates, a sample of them is probed first
/// (see [reconcileValveSample]). The run purges only when every sampled probe
/// confirms its candidate gone, so a server that answers 401 for everything
/// (e.g. a token-expiry storm slipping past the auth gate) purges nothing,
/// while a genuine bulk delete on the server still reconciles.
const double kReconcileMaxPurgeFraction = 0.5;

/// How many candidates a run probes before it purges a candidate set that
/// trips the safety valve.
const int kReconcileValveSampleSize = 5;

/// Up to [kReconcileValveSampleSize] of [candidates], spread evenly across
/// the list.
List<String> reconcileValveSample(List<String> candidates) {
  final count = math.min(candidates.length, kReconcileValveSampleSize);
  return [
    for (var i = 0; i < count; i++) candidates[i * candidates.length ~/ count],
  ];
}

/// Absolute floor below which the fraction valve NEVER trips: a high candidate
/// fraction is only implausible when the candidate COUNT is also meaningful.
/// Without this, a user with one server chat that is genuinely deleted hits
/// `1 > 0.5` and the valve aborts forever — the phantom row would never purge.
/// Small candidate sets are safe to process: the per-candidate confirmed-gone
/// probe + the session-liveness guard are the real token-expiry protection; the
/// fraction valve is only a coarse backstop against an implausibly-large set.
const int kReconcileMinCandidatesForValve = 5;

/// Outcome of one reconcile run (diagnostics + tests).
class ReconcileResult {
  const ReconcileResult({
    required this.ran,
    this.candidates = 0,
    this.purged = 0,
    this.skipped = 0,
    this.aborted = false,
    this.stored = 0,
  });

  /// False when the throttle skipped this run entirely (no enumeration done).
  final bool ran;

  /// Local server-keyed chats absent from the complete server id set.
  final int candidates;

  /// Server chats this device lacked, stored as listed.
  final int stored;

  /// Candidates confirmed gone (404/401) and hard-deleted this run.
  final int purged;

  /// Candidates that still existed (pagination gap), whose probe threw
  /// (transient), or that hold a message of the user's the server never got —
  /// left untouched this run.
  final int skipped;

  /// A sampled safety-valve probe or the session-liveness guard stopped the
  /// run. Depending on when the guard tripped, some earlier confirmed-gone
  /// candidates may have purged.
  final bool aborted;
}

/// §7.5 full-ID deletion reconcile.
///
/// Absence from a watermark pull is NOT a delete signal (the watermark loop
/// early-stops). This enumerates the COMPLETE server id set (paged to
/// exhaustion, no `updated_at` cutoff), diffs it against the local
/// server-keyed non-tombstoned chats, and purges a candidate ONLY after a
/// per-chat existence probe confirms a 404/401. Throttled to once per 24h
/// (background) or on demand (manual pull-to-refresh).
///
/// The other way round, a chat the server lists and this device lacks is stored
/// as listed, its body to be read after (`readMissingChatBodies`). Open WebUI
/// keeps the dates of an imported chat, so a chat can be new on the server and
/// older than the watermark, and no pull reads it.
///
/// Construction parity with [PullSync]/[PushSync]: constructor injection only,
/// no Riverpod.
class DeletionReconcile {
  DeletionReconcile({
    required SyncApiClient client,
    required AppDatabase db,
    required ConversationLocks locks,
    required SyncClock clock,
    void Function(String chatId)? onPurged,
    bool Function(String chatId)? boxHolds,
    void Function(String title)? onChangeLost,
  }) : _client = client,
       _db = db,
       _locks = locks,
       _clock = clock,
       _onPurged = onPurged,
       _boxHolds = boxHolds,
       _onChangeLost = onChangeLost;

  /// Told of each chat purged, for what else holds something of it.
  final void Function(String chatId)? _onPurged;

  /// Whether files, web pages, notes or knowledge wait in a chat's message box,
  /// which holds them in memory.
  final bool Function(String chatId)? _boxHolds;

  /// Told the title of each chat let go with a change that was still to be
  /// sent.
  final void Function(String title)? _onChangeLost;

  final SyncApiClient _client;
  final AppDatabase _db;
  final ConversationLocks _locks;
  final SyncClock _clock;

  /// Runs the reconcile subject to the throttle. On a completed run (not
  /// throttle-skipped, not aborted by the safety valve) the
  /// `last_full_reconcile_at` gate is advanced.
  Future<ReconcileResult> run(ReconcileReason reason) async {
    final now = _clock.nowEpochSeconds();
    if (reason == ReconcileReason.background) {
      final last = await _db.syncMetaDao.getLastFullReconcileAt();
      if (now - last < kReconcileMinIntervalSeconds) {
        DebugLogger.log(
          'reconcile-throttled',
          scope: 'sync/reconcile',
          data: {'last': last, 'now': now},
        );
        return const ReconcileResult(ran: false);
      }
    }

    // Before any list page is requested; see applyServerReadStates.
    final readStateSince = _db.chatsDao.localReadStateClock;
    // And a chat renamed here meanwhile keeps its new title.
    final titleSince = _db.chatsDao.localTitleClock;

    // Before the lists, whose chats may be deleted here while they are read.
    final readAt = _db.chatsDao.beginServerRead();
    final generation = _locks.generation;

    // 1. Enumerate the COMPLETE server id set: both the main list (pinned +
    //    folders + root, archived excluded server-side) and the archived list,
    //    each paged to EXHAUSTION with NO updated_at cutoff.
    final Map<String, String> completeServerChats;
    final serverReadStates = <String, int>{};
    final listed = <ListedChat>[];
    try {
      completeServerChats = await _enumerateCompleteServerChats(
        serverReadStates,
        listed,
      );
    } catch (error, stackTrace) {
      // A list-page failure makes the id set incomplete; purging against it
      // would false-delete. Abort WITHOUT advancing the throttle so the next
      // trigger retries.
      DebugLogger.error(
        'reconcile-enumerate-failed',
        scope: 'sync/reconcile',
        error: error,
        stackTrace: stackTrace,
      );
      return const ReconcileResult(ran: false);
    }

    final stored = await _storeMissing(listed, readAt, generation);
    if (stored == null) return const ReconcileResult(ran: false);

    // Open WebUI title generation updates the row title and chat blob without
    // advancing `updated_at`. A watermark pull therefore cannot recover a
    // missed `chat:title` socket event. This full-list pass is authoritative
    // for clean local envelopes and repairs those stale titles while the same
    // pages are already in memory for deletion reconciliation.
    // 2. Diff against local server-keyed, non-tombstoned chats.
    final localServerChats = await _db.chatsDao.allServerChatReconcileEntries();
    final reconciledTitles = await _reconcileServerTitles(
      completeServerChats,
      localServerChats,
      titleSince: titleSince,
    );
    // Reads and unreads on another device also leave `updated_at` alone.
    final reconciledReadStates = await applyServerReadStates(
      db: _db,
      locks: _locks,
      serverLastReadAts: serverReadStates,
      since: readStateSince,
      scope: 'sync/reconcile',
    );
    final candidates = [
      for (final chat in localServerChats)
        if (!completeServerChats.containsKey(chat.id)) chat.id,
    ];

    if (candidates.isEmpty) {
      await _db.syncMetaDao.setLastFullReconcileAt(now);
      DebugLogger.log(
        'reconcile-done',
        scope: 'sync/reconcile',
        data: {
          'candidates': 0,
          'purged': 0,
          'skipped': 0,
          'stored': stored,
          'titles': reconciledTitles,
          'readStates': reconciledReadStates,
        },
      );
      return ReconcileResult(ran: true, stored: stored);
    }

    // 3. Verify the session once before the purge phase, then probe + purge
    //    each candidate under its chat lock. If a probe observes an auth /
    //    terminal failure after the preflight check, stop trusting absence for
    //    the rest of the run and leave the throttle untouched.
    var purged = 0;
    var skipped = 0;
    var sessionDead = false;
    // The vendored GET /chats/{id} returns 401 (not 404) for a genuinely
    // missing/not-owned chat (routers/chats.py:957), so probeChatExists must
    // treat 401 as gone — but a 401 is ALSO what an expired token yields. To
    // keep a token expiry from purging live chats, verify the session is alive
    // once immediately before the purge phase. If it is dead, abort the run
    // without purging or advancing the throttle.
    try {
      await _client.getChatListPage(1);
    } catch (error, stackTrace) {
      DebugLogger.warning(
        'reconcile-aborted-session-dead',
        scope: 'sync/reconcile',
        data: {'candidates': candidates.length},
      );
      DebugLogger.error(
        'reconcile-preflight-failed',
        scope: 'sync/reconcile',
        error: error,
        stackTrace: stackTrace,
      );
      return ReconcileResult(
        ran: true,
        candidates: candidates.length,
        skipped: candidates.length,
        aborted: true,
      );
    }

    // 4. Safety valve against a token-expiry mass-delete: an implausibly
    //    LARGE candidate set (both above an absolute floor AND a large
    //    fraction) purges only after a sample of it is confirmed gone. The
    //    floor keeps a small-library deletion (e.g. a user's only chat) off
    //    this path.
    if (candidates.length >
            math.max(
              kReconcileMinCandidatesForValve,
              localServerChats.length * kReconcileMaxPurgeFraction,
            ) &&
        !await _sampleConfirmsGone(candidates, localServerChats.length)) {
      // Do NOT advance the throttle: this is an abnormal condition that should
      // be retried, not suppressed for 24h.
      return ReconcileResult(
        ran: true,
        candidates: candidates.length,
        aborted: true,
      );
    }

    for (final id in candidates) {
      if (sessionDead) {
        skipped++;
        continue;
      }
      final client = await forLocked(_client);
      await _locks.runInBackground(id, () async {
        bool gone;
        var onlySeems = false;
        try {
          gone = !await client.probeChatExists(id);
        } on ChatSeemsGone {
          gone = onlySeems = true;
        } catch (error, stackTrace) {
          if (_isTerminalProbeError(error)) {
            DebugLogger.warning(
              'reconcile-aborted-terminal-probe',
              scope: 'sync/reconcile',
              data: {'chatId': id, 'status': _probeStatusCode(error)},
            );
            DebugLogger.error(
              'reconcile-probe-terminal',
              scope: 'sync/reconcile',
              error: error,
              stackTrace: stackTrace,
              data: {'chatId': id},
            );
            sessionDead = true;
            skipped++;
            return;
          }
          // Transient (network/5xx): skip this candidate this run.
          DebugLogger.error(
            'reconcile-probe-error',
            scope: 'sync/reconcile',
            error: error,
            stackTrace: stackTrace,
            data: {'chatId': id},
          );
          skipped++;
          return;
        }
        if (!gone) {
          // Still exists: it was merely absent from pagination (a race/gap).
          skipped++;
          return;
        }
        // Words of the user's that the server never got, marked as unsent, are
        // nowhere else. The chat stays until they are deleted here, or it is.
        final messages = await _db.messagesDao.getForChat(id);
        if (messages.any((m) => m.dirty && m.role == 'user')) {
          // What is here is all of it: it opens, and nothing waits for the
          // server's copy. Any copy that turns up after all is newer.
          final chat = await _db.chatsDao.getChat(id);
          await (_db.update(_db.chats)..where((t) => t.id.equals(id))).write(
            ChatsCompanion(
              bodySynced: const Value(true),
              serverUpdatedAt: Value(chat?.serverUpdatedAt ?? 0),
            ),
          );
          skipped++;
          return;
        }
        // Confirmed gone with a verified-live session: purge rows + drop ops.
        String? lost;
        final stays = await _db.transaction(() async {
          if (onlySeems && await _holdsUnsent(id)) return true;
          final chat = await _db.chatsDao.getChat(id);
          // One deleted here meanwhile takes its changes along.
          if (chat != null &&
              !chat.deleted &&
              await _db.outboxDao.hasUntoldUpdate(id)) {
            lost = chat.title;
          }
          await _db.chatsDao.purgeReconciledChat(id);
          return false;
        });
        if (stays) {
          skipped++;
          return;
        }
        purged++;
        _onPurged?.call(id);
        if (lost case final title?) _onChangeLost?.call(title);
        DebugLogger.log(
          'reconcile-purged',
          scope: 'sync/reconcile',
          data: {'chatId': id},
        );
      });
    }

    if (sessionDead) {
      return ReconcileResult(
        ran: true,
        candidates: candidates.length,
        purged: purged,
        skipped: skipped,
        aborted: true,
      );
    }

    await _db.syncMetaDao.setLastFullReconcileAt(now);

    DebugLogger.log(
      'reconcile-done',
      scope: 'sync/reconcile',
      data: {
        'candidates': candidates.length,
        'purged': purged,
        'skipped': skipped,
        'stored': stored,
        'titles': reconciledTitles,
        'readStates': reconciledReadStates,
      },
    );
    return ReconcileResult(
      ran: true,
      candidates: candidates.length,
      purged: purged,
      skipped: skipped,
      stored: stored,
    );
  }

  /// Stores the [listed] chats this device lacks and says how many; null when
  /// an account-wide change has outdated the lists. One newer than the
  /// watermark is the pull's: it may be on its way here, or a chat made here
  /// whose creation got no answer.
  Future<int?> _storeMissing(
    List<ListedChat> listed,
    int readAt,
    int generation,
  ) async {
    final pulled =
        await _db.syncMetaDao.getPullWatermark() - kPullOverlapSeconds;
    final held = await _db.chatsDao.heldChatIds();
    final missing = [
      for (final chat in listed)
        if (chat.updatedAt <= pulled && !held.contains(chat.id)) chat,
    ];
    if (missing.isEmpty) return 0;
    var pinned = const <String>{};
    try {
      pinned = await _client.getPinnedChatIds();
    } catch (error, stackTrace) {
      // The next pull brings the pins in line.
      DebugLogger.error(
        'reconcile-pins-failed',
        scope: 'sync/reconcile',
        error: error,
        stackTrace: stackTrace,
      );
    }
    bool outdated() => _locks.generation != generation || _locks.barrierActive;
    final stored = await _db.chatsDao.storeListedChats(
      [
        for (final chat in missing)
          (
            id: chat.id,
            title: chat.title,
            createdAt: chat.createdAt,
            updatedAt: chat.updatedAt,
            lastReadAt: chat.lastReadAt,
            pinned: pinned.contains(chat.id),
            archived: chat.archived,
          ),
      ],
      readAt: readAt,
      outdated: outdated,
    );
    return outdated() ? null : stored;
  }

  /// Whether chat [id] has something here that the server never got: a change
  /// or a message still to be sent or set aside, or input not sent.
  Future<bool> _holdsUnsent(String id) async {
    if (_boxHolds?.call(id) ?? false) return true;
    if ((await _db.chatsDao.getChat(id))?.dirty ?? false) return true;
    final waiting = _db.select(_db.outboxOps)
      ..where((t) => t.chatId.equals(id))
      ..limit(1);
    final draft = _db.select(_db.composerDrafts)
      ..where((t) => t.chatId.equals(id) & t.content.equals('').not())
      ..limit(1);
    final recording = _db.select(_db.composerRecordings)
      ..where((t) => t.chatId.equals(id))
      ..limit(1);
    return (await waiting.get()).isNotEmpty ||
        (await draft.get()).isNotEmpty ||
        (await recording.get()).isNotEmpty;
  }

  /// Whether every probe in [reconcileValveSample] of [candidates] reports
  /// its chat gone. A chat that still exists or any probe failure, an auth
  /// 401 or 403 included, means no.
  Future<bool> _sampleConfirmsGone(List<String> candidates, int local) async {
    for (final id in reconcileValveSample(candidates)) {
      Object probe;
      try {
        if (!await _client.probeChatExists(id)) continue;
        probe = 'exists';
      } on ChatSeemsGone {
        continue;
      } catch (error) {
        probe = _probeStatusCode(error) ?? error.runtimeType.toString();
      }
      DebugLogger.warning(
        'reconcile-aborted-safety-valve',
        scope: 'sync/reconcile',
        data: {
          'candidates': candidates.length,
          'local': local,
          'chatId': id,
          'probe': probe,
        },
      );
      return false;
    }
    return true;
  }

  /// Pages BOTH the main and archived lists to exhaustion (page until a page
  /// returns fewer than [kOpenWebUiChatListPageSize] items), unioning every
  /// id. NO `updated_at` early-stop — every page is read. Rows that carry a
  /// `last_read_at` also land in [readStates], and every dated one in
  /// [listed].
  Future<Map<String, String>> _enumerateCompleteServerChats(
    Map<String, int> readStates,
    List<ListedChat> listed,
  ) async {
    final chats = <String, String>{};
    await _pageToExhaustion(
      _client.getChatListPage,
      chats,
      readStates,
      listed,
      archived: false,
    );
    await _pageToExhaustion(
      _client.getArchivedChatListPage,
      chats,
      readStates,
      listed,
      archived: true,
    );
    return chats;
  }

  Future<void> _pageToExhaustion(
    Future<List<Map<String, dynamic>>> Function(int page) fetch,
    Map<String, String> into,
    Map<String, int> readStates,
    List<ListedChat> listed, {
    required bool archived,
  }) async {
    var page = 1;
    while (true) {
      final items = await fetch(page);
      final idsBefore = into.length;
      for (final item in items) {
        final id = item['id'];
        final title = item['title'];
        final lastReadAt = item['last_read_at'];
        if (id is String && id.isNotEmpty) {
          if (item['updated_at'] case final num updatedAt
              when !into.containsKey(id)) {
            final createdAt = item['created_at'];
            listed.add((
              id: id,
              title: title is String ? title : '',
              createdAt: (createdAt is num ? createdAt : updatedAt).toInt(),
              updatedAt: updatedAt.toInt(),
              lastReadAt: lastReadAt is num ? lastReadAt.toInt() : null,
              pinned: false,
              archived: archived,
            ));
          }
          into.putIfAbsent(id, () => title is String ? title : '');
          if (lastReadAt is num) {
            readStates.putIfAbsent(id, () => lastReadAt.toInt());
          }
        }
      }
      if (items.length < kOpenWebUiChatListPageSize) break;
      if (into.length == idsBefore) break;
      page++;
    }
  }

  Future<int> _reconcileServerTitles(
    Map<String, String> serverChats,
    List<ServerChatReconcileEntry> localChats, {
    required int titleSince,
  }) async {
    var updated = 0;
    for (final local in localChats) {
      final serverTitle = serverChats[local.id];
      if (serverTitle == null ||
          serverTitle.trim().isEmpty ||
          local.dirty ||
          local.title == serverTitle) {
        continue;
      }
      try {
        final changed = await _locks.runInBackground(local.id, () async {
          final current = await _db.chatsDao.getChat(local.id);
          if (current == null ||
              current.dirty ||
              current.title == serverTitle ||
              _db.chatsDao.titleWrittenSince(local.id, titleSince)) {
            return false;
          }
          final persisted = await _db.chatsDao.updateServerGeneratedTitle(
            local.id,
            serverTitle,
          );
          return persisted == serverTitle;
        });
        if (changed) updated++;
      } catch (error, stackTrace) {
        DebugLogger.error(
          'reconcile-title-failed',
          scope: 'sync/reconcile',
          error: error,
          stackTrace: stackTrace,
          data: {'chatId': local.id},
        );
      }
    }
    return updated;
  }

  bool _isTerminalProbeError(Object error) {
    if (error is SyncTerminalException) return true;
    final status = _probeStatusCode(error);
    return status == 401 || status == 403;
  }

  int? _probeStatusCode(Object error) {
    if (error is SyncTerminalException) return error.statusCode;
    if (error is DioException) return error.response?.statusCode;
    return null;
  }
}
