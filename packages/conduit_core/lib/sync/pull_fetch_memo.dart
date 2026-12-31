import 'dart:math' as math;

import 'package:meta/meta.dart';

import 'package:conduit_core/sync/missing_chat_bodies.dart' show UnreadBodies;
import 'package:conduit_core/sync/pull_sync.dart' show kPullOverlapSeconds;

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
