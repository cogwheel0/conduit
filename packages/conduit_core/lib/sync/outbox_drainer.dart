import 'dart:async';

import 'package:riverpod/riverpod.dart' show Provider;

import 'package:collection/collection.dart';
import 'package:conduit_core/auth/sign_in_failure.dart' show mayBeProxyAnswer;
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/outbox_completion_answers.dart';
import 'package:conduit_core/database/daos/outbox_timed_deferral.dart';
import 'package:conduit_core/database/daos/outbox_dao.dart';
import 'package:conduit_core/database/daos/outbox_kept_deletes.dart';
import 'package:conduit_core/database/daos/outbox_https_only.dart';
import 'package:conduit_core/database/daos/outbox_tailscale_release.dart';

import 'package:conduit_core/utils/debug_logger.dart';

import 'package:conduit_core/features/tailscale/services/tailscale_route_refused.dart';
import 'package:conduit_core/network/same_origin_redirect_interceptor.dart'
    show redirectsToHttps;
import 'package:conduit_core/services/chat_completion_transport.dart'
    show ChatCompletionHttpException;
import 'package:conduit_core/sync/backoff.dart';
import 'package:conduit_core/sync/clock.dart';

import 'package:conduit_core/sync/refused_chat_changes.dart' show chatIsGone;
import 'package:conduit_core/sync/sync_api_client.dart';

import 'package:conduit_core/sync/sync_entity_adapter.dart';
import 'package:dio/dio.dart' show DioException;

/// Completion seam (Wiring D). The concrete `RequestCompletionRunner` (in
/// features/chat, touching the streaming providers) implements this. Rebuilds
/// the completion request from rows at drain time — never snapshots — so
/// mid-flight edits are reflected. NOT held under the chat lock for the whole
/// stream; only the placeholder/finalize writes are.
abstract interface class RequestCompletionRunner {
  Future<void> run({
    required String chatId,
    required Map<String, dynamic> payload,
  });
}

/// Marker for temporary conditions that mean an op did not actually attempt
/// network work and therefore must not burn retry/parking budget.
abstract interface class OutboxDeferralException implements Exception {}

/// A deferral because the connection went before anything was sent: the op is
/// left, and shown, as one that was offline to begin with.
abstract interface class OfflineOutboxDeferral
    implements OutboxDeferralException {}

/// The op was refused, and the server itself has not answered since
/// ([ProxySignInNeeded.serverAnswers]): a sign-in proxy may have done it in its
/// place. It is sent again.
final class RefusalUnconfirmed implements OfflineOutboxDeferral {
  const RefusalUnconfirmed();
}

/// A deferral that says how long to leave the op, rather than a second, and
/// has the outbox drained again as it comes due.
abstract interface class TimedOutboxDeferral
    implements OutboxDeferralException {
  Duration get retryAfter;
}

/// Classifies a push error as a terminal (non-retryable) server response so
/// the drainer can park/handle it instead of retrying forever (A7, §B5).
/// Returns the HTTP status code for a terminal server error (401/403, and a
/// modelled 404), or null when the error is transient and should be retried.
///
/// The default ([OutboxDrainer._defaultTerminal]) treats every
/// [SyncTerminalException] as terminal (the §B5 contract: `SyncApiClient`
/// write methods throw it for 401/403). Tests override it to simulate
/// per-status outcomes without constructing HTTP errors.
typedef TerminalErrorClassifier = int? Function(Object error);

/// Drains the outbox in seq order per chat, independent chats concurrently
/// (pool of 2) — CDT-RFC-001 §7.2, A7. Constructor injection only; NO Riverpod
/// inside (mirrors `PullSync`/`PushSync`).
/// For tests only: what every outbox drain waits for before it claims, locks
/// or sends anything. Both outboxes take it: the Open WebUI account's
/// (`SyncEngine`) and the LibreChat account's (`LibreChatSyncEngine`); the
/// device's own store keeps no outbox. A test that must decide when this
/// device's changes reach the server (a chat made here, and so the moment it
/// moves to the server's id) overrides it with a gate it opens itself;
/// otherwise the outbox drains whenever a sync cycle, a send or a pull asks
/// it to. Null in the app and the daemon.
final outboxDrainGateProvider = Provider<Future<void> Function()?>(
  (ref) => null,
);

class OutboxDrainer {
  OutboxDrainer({
    required AppDatabase db,
    required SyncClock clock,
    required Backoff backoff,
    required bool Function() isOnline,
    required RequestCompletionRunner completion,
    required List<SyncEntityAdapter> adapters,
    TerminalErrorClassifier? terminalClassifier,
    Future<bool> Function({bool refused, bool sentOn})? serverAnswers,
    Future<bool> Function()? needsHttps,
    bool Function()? isCurrent,
    void Function({int? timed, int? retry})? onWait,
    Future<void> Function(OutboxOp op)? onTried,
    Future<void> Function()? testGate,
  }) : _db = db,
       _onTried = onTried,
       _testGate = testGate,
       _onWait = onWait,
       _clock = clock,
       _backoff = backoff,
       _isOnline = isOnline,
       _completion = completion,
       _adapters = adapters,
       _isTerminal = terminalClassifier ?? _defaultTerminal,
       _serverAnswers = serverAnswers,
       _needsHttps = needsHttps,
       _isCurrent = isCurrent;

  /// §7.2 pool of 2, matching legacy parallelism.
  static const int kPoolSize = 2;

  /// N=5 (§7.2): requestCompletion parks after this many failed attempts.
  static const int kCompletionMaxAttempts = 5;

  /// How long a request waits before its second try, doubled for each after
  /// it: the five lie about 15, 30, 60 and 120 seconds apart, so that a server
  /// away for a few minutes does not end them. A chat's saves go on trying
  /// after that; a request does not.
  static const int kCompletionRetrySeconds = 15;

  /// How many times a re-arm of parked ops whose checks could not tell is
  /// repeated, each on a later drain after a backoff. Past it they wait for
  /// the connection to return, or for the next drainer.
  static const int kParkedRecheckLimit = 5;

  /// Short retry window for a sync op that failed only because we were
  /// offline (pure sync ops retry indefinitely; this just paces re-checks).
  static const int _offlineRetrySeconds = 5;

  /// How long an op waits that a server sent on to https: each try sends it in
  /// the clear first.
  static const int _httpsOnlyRetrySeconds = 300;

  final AppDatabase _db;

  /// Entity adapters that own outbox kinds (chat + note). The drainer routes
  /// each op to `adapters.firstWhere((a) => a.ownsKind(kind))` instead of a
  /// hardcoded per-kind switch. requestCompletion is the lone chat-only kind
  /// with no adapter pushOp; it is dispatched to [_completion] directly.
  final List<SyncEntityAdapter> _adapters;
  final SyncClock _clock;
  final Backoff _backoff;
  final bool Function() _isOnline;
  final RequestCompletionRunner _completion;
  final TerminalErrorClassifier _isTerminal;

  /// Whether the server itself answers now: until then no refusal is its own
  /// ([RefusalUnconfirmed]).
  final Future<bool> Function({bool refused, bool sentOn})? _serverAnswers;

  /// Whether only the server's https address helps, asked about what would wait
  /// for the server.
  final Future<bool> Function()? _needsHttps;

  /// Told of an op once its attempt is over, whether or not it is done.
  final Future<void> Function(OutboxOp op)? _onTried;

  /// Its answer in this drain, for all that would wait in it.
  Future<bool>? _httpsThisDrain;

  /// Whether the server and the database in use are still this drainer's.
  final bool Function()? _isCurrent;

  /// Null once they are not: its ops are another drainer's then, which takes up
  /// what was under way. Nothing is asked of its server, or written over what
  /// it made of them.
  Future<bool?> _waitsForHttps() async {
    bool current() => _isCurrent?.call() ?? true;
    if (!current()) return null;
    final https = await (_httpsThisDrain ??=
        _needsHttps?.call() ?? Future.value(false));
    return current() ? https : null;
  }

  /// A test's hold on this drainer ([outboxDrainGateProvider]); null in the
  /// app and the daemon, where nothing waits.
  final Future<void> Function()? _testGate;

  /// Told as an op is put off, and as each drain ends, when the first op put
  /// off for a time of its own ([TimedOutboxDeferral]) is due, and the first to
  /// be tried again, in epoch seconds; null when none waits. The host drains
  /// again then ([OutboxWake]). The first is read from the stored ops, so one
  /// that came due too late for this drain, or was put off before a restart,
  /// is not lost.
  final void Function({int? timed, int? retry})? _onWait;

  /// When each op whose attempt failed, or whose refusal nothing confirmed
  /// ([RefusalUnconfirmed]), is due again, by its seq, until it is tried. After
  /// a restart also one that waited for a connection, stored alike. One waiting
  /// for something else (another reply, a sign-in) is not here.
  final Map<int, int> _retries = {};

  /// The ops put off until something else is over, by their seq: when each is
  /// due, and whether a drain was asked for since its last try began. That may
  /// have been because what it waits for is over, and nothing may ask again:
  /// the host drains once more as it comes due.
  final Map<int, ({int at, bool asked})> _putOff = {};

  /// How many drains were asked for that count for [_putOff].
  int _asks = 0;

  /// Queue-domain keys currently held by a worker. Claims are serialized through
  /// [_claimTail] so a returned op is reserved in this set before any other
  /// worker can claim.
  final Set<String> _busy = <String>{};
  int _answersUnderWay = 0;

  /// The workers of the running pass, [kPoolSize] at most, and one beyond them
  /// for deletes, which wait for no answer being written. One out of work is
  /// gone, and a drain asked for meanwhile puts another in its place.
  final Set<Future<void>> _workers = <Future<void>>{};

  /// What the first of them to fail in this pass threw.
  (Object, StackTrace)? _workerFailure;

  /// Queue domains whose op met an ended session in this drain
  /// ([_endedSession]): not claimed again until the next drain.
  final Set<String> _heldThisDrain = <String>{};
  Future<void> _claimTail = Future<void>.value();

  bool _draining = false;
  bool _rerun = false;

  /// Whether the drain asked for last tries again what failed ([drain]).
  bool _takesRetries = true;

  /// Completes as the running drain ends.
  Completer<void>? _drained;

  /// The ops whose attempt is under way, each with [_asks] as it began, and
  /// those of them that were as the connection came back
  /// ([onConnectivityRegained]): the backoff reset passed them by, so one whose
  /// attempt fails goes again at once.
  final Map<int, int> _underWay = <int, int>{};
  final Set<int> _dueOnFailure = <int>{};

  /// The ops under way as inbuilt Tailscale became ready
  /// ([releaseTailscaleHeld]): the release passed them by, so one refused
  /// all the same (it was asked before) goes again at once. Another failure
  /// keeps its delay.
  final Set<int> _dueOnRefusal = <int>{};

  /// Completed by a drain asked for while one waits on a re-arm.
  Completer<void>? _rerunAsked;

  /// Whether a drain was asked for since the last pass looked whether a
  /// recheck of parked ops is due ([_recheckParkedIfDue]).
  bool _drainAsked = false;

  bool get isDraining => _draining;

  /// Completes as the running drain ends; null while none runs.
  Future<void>? get whenDrained => _drained?.future;

  /// Stranded-`inFlight` recovery runs exactly once per process, before the
  /// first claim of the first drain (§7.2/§11 crash recovery). Guarded so a
  /// rerun mid-session never re-reclaims an op a live worker just flipped to
  /// `inFlight`.
  bool _recovered = false;

  /// The repeats of an undecided re-arm so far ([kParkedRecheckLimit]), and
  /// when the next is due: null when none is.
  int _parkedRechecks = 0;
  int? _parkedRecheckAt;

  /// The re-arm running now, whether another was asked for meanwhile, and
  /// whether a worker parked an op that may recover meanwhile.
  Future<void>? _rearm;
  bool _rearmAgain = false;
  bool _parkedWhileRearming = false;

  /// §B5: `SyncApiClient` write methods throw [SyncTerminalException] for
  /// 401/403 (not owner / no perm). Treat those as terminal; everything else
  /// is transient and retried with backoff.
  static int? _defaultTerminal(Object error) =>
      error is SyncTerminalException ? (error.statusCode ?? 403) : null;

  /// One drain: spins up to [kPoolSize] workers, each claiming + running ops
  /// until `claimNextRunnable` returns null. Single-flight — overlapping
  /// triggers collapse to at most one queued rerun (mirrors
  /// `SyncEngine._startCycle`), and a free worker takes at once what can go.
  /// A re-arm of parked ops runs beside the workers, and the drain lasts until
  /// it ends, so what it re-arms is sent.
  ///
  /// Without [retries] what failed, or was put off for another reason, is left
  /// where it is: the host drains only for an op put off for a time of its own,
  /// and may try nothing again beside it.
  ///
  /// With [freed] what held an op up has gone, so that it can go now. [woken]
  /// is the host's own, as something comes due.
  Future<void> drain({
    bool retries = true,
    bool freed = false,
    bool woken = false,
  }) async {
    // Before anything is claimed, locked or sent: a drain held here leaves
    // the chats it would touch free for everything else.
    if (_testGate case final gate?) await gate();
    _drainAsked = true;
    _takesRetries = retries || (_draining && _rerun && _takesRetries);
    // Due, and so tried now if it can be; one that cannot (a parked op goes
    // first, say, or it is gone) is not come back to.
    final now = _clock.nowEpochSeconds();
    if (_takesRetries) _retries.removeWhere((_, at) => at <= now);
    _putOff.removeWhere((_, op) => op.at <= now);
    // One a pull asks for says nothing, as what waits may itself have pulled,
    // and a wake says nothing of the others.
    if (!freed && !woken) {
      _asks++;
      _putOff.updateAll((_, op) => (at: op.at, asked: true));
    }
    if (_draining) {
      _askRerun();
      _startSpareWorker();
      await _tellWait(running: true);
      return;
    }
    _draining = true;
    _heldThisDrain.clear();
    _httpsThisDrain = null;
    final drained = _drained = Completer<void>();
    try {
      await _recoverStrandedOnce();
      while (true) {
        _rerun = false;
        // A drain asked for while this one runs is a rerun of it. The rerun a
        // re-arm asks for repeats no recheck. One asked for while a re-arm
        // runs looks once it ends, since an op parked meanwhile leaves a
        // recheck that came due in place.
        if (_drainAsked && _rearm == null) {
          _drainAsked = false;
          _recheckParkedIfDue();
        }
        await _runPass();
        if (_rerun) continue;
        final rearm = _rearm;
        if (rearm == null) break;
        final asked = _rerunAsked = Completer<void>();
        await Future.any([rearm, asked.future]);
        _rerunAsked = null;
      }
    } catch (_) {
      // A worker failed. A re-arm still running writes parked ops, and the
      // drain is not over until it has.
      final rearm = _rearm;
      if (rearm != null) await rearm.catchError((Object _) {});
      rethrow;
    } finally {
      _draining = false;
      _drained = null;
      drained.complete();
      await _tellWait();
    }
  }

  /// While a pass is [running] it takes what is due of the first sort now.
  Future<void> _tellWait({bool running = false}) async {
    final tell = _onWait;
    if (tell == null) return;
    try {
      var timed = await _db.outboxDao.earliestTimedDeferral();
      if (running && timed != null && timed <= _clock.nowEpochSeconds()) {
        timed = null;
        _startSpareWorker();
      }
      tell(
        timed: timed,
        retry: [
          ..._retries.values,
          for (final op in _putOff.values)
            if (op.asked) op.at,
        ].minOrNull,
      );
    } catch (error, stack) {
      DebugLogger.error(
        'wait not read',
        scope: 'outbox/drain',
        error: error,
        stackTrace: stack,
      );
    }
  }

  /// When an attempt of [op] that did not go through is next due: [later],
  /// or now, once, if the connection came back while it was under way, as
  /// the reset made every op that was waiting.
  int _retryAt(OutboxOp op, int later) =>
      _dueOnFailure.remove(op.seq) ? _clock.nowEpochSeconds() : later;

  void _askRerun() {
    _rerun = true;
    _rerunAsked?.complete();
    _rerunAsked = null;
  }

  /// Reclaims ops left `inFlight` by a previous process that was killed
  /// mid-push, flipping them back to `pending` so they re-run and stop blocking
  /// their chat head (§7.2/§11). Runs at most once per [OutboxDrainer] instance,
  /// before the first claim. Safe to invoke from [drain] because the guard +
  /// single-threaded event loop ensure no worker is mid-push the first time.
  ///
  /// What a Tailscale refusal held is made due too: Tailscale may have
  /// become ready while another account's database was bound, which this
  /// drainer never heard (#1864). Still refused, it is held again, without
  /// counting a try. So is what met a server that takes https only: another
  /// address of it comes with another drainer.
  Future<void> _recoverStrandedOnce() async {
    if (_recovered) return;
    final reclaimed = await _db.outboxDao.resetInFlightToPending();
    _retries.addAll(await _db.outboxDao.retriesAfter(_clock.nowEpochSeconds()));
    await _db.outboxDao.releaseTailscaleRefused(
      nowEpochSeconds: _clock.nowEpochSeconds(),
    );
    await _db.outboxDao.releaseHttpsOnly(
      nowEpochSeconds: _clock.nowEpochSeconds(),
    );
    _recovered = true;
    if (reclaimed > 0) {
      DebugLogger.log(
        'reclaimed stranded inFlight ops',
        scope: 'outbox/drain',
        data: {'count': reclaimed},
      );
    }
    _requestRearm();
    // Told before the workers start: a long reply may hold up the drain's end.
    await _tellWait(running: true);
  }

  /// Inbuilt Tailscale is ready: the ops its refusal put off are due now,
  /// then the outbox runs. Others keep their delays.
  Future<void> onTailscaleReady() async {
    await releaseTailscaleHeld();
    await drain();
  }

  /// Makes due what Tailscale's refusal held, and what is under way now if
  /// it turns out refused too; no drain of its own.
  Future<void> releaseTailscaleHeld() {
    _dueOnRefusal.addAll(_underWay.keys);
    return _db.outboxDao.releaseTailscaleRefused(
      nowEpochSeconds: _clock.nowEpochSeconds(),
    );
  }

  /// Connectivity regained: reset backoff on every pending op (next attempt =
  /// now) so they re-run immediately, re-arm the parked ops that can go
  /// again, then drain (A6/A7).
  Future<void> onConnectivityRegained() async {
    await resetBackoff();
    _parkedRechecks = 0;
    // A first drain re-arms them itself. A re-arm running now may have asked
    // before the connection returned, so another follows it.
    if (_recovered) _requestRearm(again: true);
    await drain();
  }

  /// The connection is back: every op waiting out a retry delay is due now,
  /// and one whose attempt is under way goes again at once if that attempt
  /// does not go through. For a host that drains this outbox its own way
  /// once the reset is done.
  Future<void> resetBackoff() async {
    _dueOnFailure.addAll(_underWay.keys);
    await _db.outboxDao.resetBackoffForPending(
      nowEpochSeconds: _clock.nowEpochSeconds(),
    );
  }

  void _recheckParkedIfDue() {
    final due = _parkedRecheckAt;
    if (due == null || _clock.nowEpochSeconds() < due) return;
    _requestRearm();
  }

  /// Starts [_rearmRecoverableParked] unless it runs already; [again] then
  /// has it go once more after. A drain waits for it only once its workers
  /// are out of work.
  void _requestRearm({bool again = false}) {
    if (_rearm != null) {
      _rearmAgain |= again;
      return;
    }
    _rearm = () async {
      try {
        do {
          _rearmAgain = false;
          await _rearmRecoverableParked();
        } while (_rearmAgain);
      } finally {
        _rearm = null;
        // The workers may have run out of work before what it re-armed was
        // runnable, and the drain then no longer waits for it.
        if (_draining) _askRerun();
      }
    }();
  }

  /// Asks each adapter that can ([ParkedOpRecovery]) to re-arm its parked ops
  /// that can go again. Runs on a drainer's first drain, whenever the
  /// connection returns, and on a later drain after a worker parks an op on a
  /// check that could not tell. When one could not tell, or failed, it runs
  /// again on a later drain after a backoff, at most [kParkedRecheckLimit]
  /// times.
  Future<void> _rearmRecoverableParked() async {
    if (!_isOnline()) {
      // Nothing is asked either: on the next drain.
      _parkedRecheckAt ??= _clock.nowEpochSeconds();
      return;
    }
    _parkedWhileRearming = false;
    var undecided = false;
    for (final adapter in _adapters) {
      if (adapter is! ParkedOpRecovery) continue;
      try {
        if (await (adapter as ParkedOpRecovery).rearmRecoverable(
          nowEpochSeconds: _clock.nowEpochSeconds(),
        )) {
          undecided = true;
        }
      } catch (error, stack) {
        undecided = true;
        DebugLogger.error(
          'parked ops not re-armed',
          scope: 'outbox/drain',
          error: error,
          stackTrace: stack,
        );
      }
    }
    // An op parked meanwhile may not have been asked about: the rechecks it
    // started stand.
    if (_parkedWhileRearming) return;
    if (!undecided) {
      _parkedRechecks = 0;
      _parkedRecheckAt = null;
    } else if (_parkedRechecks < kParkedRecheckLimit) {
      _scheduleParkedRecheck();
    } else {
      _parkedRecheckAt = null;
    }
  }

  /// An op a worker parked on a check that could not tell
  /// ([SyncTerminalException.mayRecover]) starts the rechecks afresh, keeping
  /// one already due.
  void _startParkedRechecks() {
    _parkedWhileRearming = true;
    _parkedRechecks = 0;
    if (_parkedRecheckAt == null) _scheduleParkedRecheck();
  }

  void _scheduleParkedRecheck() {
    final delayMs = _backoff.delayMsForAttempt(_parkedRechecks);
    _parkedRechecks++;
    // At least a second: the drain that follows a re-arm never repeats it.
    final delaySeconds = (delayMs / 1000).ceil();
    _parkedRecheckAt =
        _clock.nowEpochSeconds() + (delaySeconds < 1 ? 1 : delaySeconds);
  }

  Future<void> _runPass() async {
    for (var i = 0; i < kPoolSize; i++) {
      _startWorker();
    }
    while (_workers.isNotEmpty) {
      await Future.wait(_workers.toList());
    }
    if (_workerFailure case (final error, final stack)) {
      _workerFailure = null;
      Error.throwWithStackTrace(error, stack);
    }
  }

  /// Takes what can go now while a pass runs, so that a slow save or a long
  /// reply another worker has does not hold it up.
  void _startSpareWorker() {
    if (_workers.isNotEmpty &&
        (_workers.length < kPoolSize ||
            _workers.length == kPoolSize && _answersUnderWay > 0)) {
      _startWorker();
    }
  }

  void _startWorker() {
    late final Future<void> worker;
    worker = _worker()
        .onError<Object>((error, stack) => _workerFailure ??= (error, stack))
        .whenComplete(() => _workers.remove(worker));
    _workers.add(worker);
  }

  Future<void> _worker() async {
    while (true) {
      final asks = _asks;
      final op = await _claimNextReserved();
      if (op == null) return;

      final busyKey = OutboxDao.busyKeyFor(op);
      _underWay[op.seq] = asks;
      _retries.remove(op.seq);
      _putOff.remove(op.seq);
      final answers = op.kind == OutboxKind.requestCompletion.name;
      if (answers) _answersUnderWay++;
      try {
        await _process(op);
        await _onTried?.call(op);
      } finally {
        if (answers) _answersUnderWay--;
        _underWay.remove(op.seq);
        _dueOnFailure.remove(op.seq);
        _dueOnRefusal.remove(op.seq);
        _busy.remove(busyKey);
      }
    }
  }

  Future<OutboxOp?> _claimNextReserved() {
    final previous = _claimTail;
    final release = Completer<void>();
    _claimTail = release.future;

    return previous.then((_) async {
      try {
        final leaves = _takesRetries ? null : isTriedAgain;
        final delete = _answersUnderWay == 0
            ? null
            : await _db.outboxDao.claimDeletePastAnswer(
                nowEpochSeconds: _clock.nowEpochSeconds(),
                leaves: leaves,
              );
        final op = delete != null || _workers.length > kPoolSize
            ? delete
            : await _db.outboxDao.claimNextRunnable(
                nowEpochSeconds: _clock.nowEpochSeconds(),
                busyChatIds: {..._busy, ..._heldThisDrain},
                leaves: leaves,
              );
        if (op != null) {
          _busy.add(OutboxDao.busyKeyFor(op));
        }
        return op;
      } finally {
        release.complete();
      }
    });
  }

  Future<void> _process(OutboxOp op) async {
    final kind = OutboxKind.fromName(op.kind);
    if (kind == null) {
      // Unknown/legacy kind: log and SKIP — do not crash, do not mark done
      // (A1). Park it so it never blocks the chat head forever.
      DebugLogger.error(
        'unknown outbox kind, parking',
        scope: 'outbox/drain',
        data: {'seq': op.seq, 'kind': op.kind},
      );
      await _db.outboxDao.markParked(op.seq, error: 'unknown kind ${op.kind}');
      return;
    }

    final now = _clock.nowEpochSeconds();

    if (!_isOnline()) {
      // Offline: never park (even requestCompletion) and never burn the N=5
      // budget (§7.2). markOfflineDeferred re-paces without bumping attempts so
      // only true online failures count toward parking; pure sync ops retry
      // indefinitely regardless.
      await _db.outboxDao.markOfflineDeferred(
        op.seq,
        nextAttemptAt: now + _offlineRetrySeconds,
      );
      return;
    }

    if (kind == OutboxKind.requestCompletion && op.chatId == null) {
      const message = 'malformed requestCompletion op: missing chatId';
      DebugLogger.error(
        'malformed requestCompletion op, parking',
        scope: 'outbox/drain',
        data: {'seq': op.seq},
      );
      await _db.outboxDao.markParked(op.seq, error: message);
      return;
    }

    try {
      final executed = await _execute(op, kind);
      if (executed) {
        await _db.outboxDao.markDone(op.seq);
      }
    } catch (error, stack) {
      await _handleFailure(op, kind, error, stack);
    }
  }

  /// Whether a Stop marked [op] while its attempt ran (it failed or was
  /// deferred meanwhile): the runner settles its answer as stopped from the
  /// mark, and the op is done. A marked op never sends again, so a settle
  /// that fails is deferred: retried without spending a send's attempts, and
  /// never parked behind the failure of the attempt the Stop ended.
  Future<bool> _handledAsStopped(OutboxOp op) async {
    final stored = await _db.outboxDao.opBySeq(op.seq);
    final chatId = op.chatId;
    if (stored == null || chatId == null) return false;
    final payload = decodeOutboxPayload(stored.payload);
    if (payload['stopped'] != true) return false;
    try {
      await _completion.run(chatId: chatId, payload: payload);
    } catch (error, stack) {
      DebugLogger.error(
        'stopped completion not settled',
        scope: 'outbox/drain',
        error: error,
        stackTrace: stack,
        data: {'seq': op.seq},
      );
      await _db.outboxDao.markDeferred(
        op.seq,
        error: error.toString(),
        nextAttemptAt: _retryAt(op, _clock.nowEpochSeconds() + 1),
      );
      return true;
    }
    await _db.outboxDao.markDone(op.seq);
    return true;
  }

  Future<bool> _execute(OutboxOp claimed, OutboxKind kind) async {
    var op = claimed;
    for (final adapter in _adapters) {
      if (adapter is! ReadsBeforePush || !adapter.ownsKind(kind)) continue;
      if (await (adapter as ReadsBeforePush).readBeforePush(op)) {
        final now = await _db.outboxDao.opBySeq(op.seq);
        if (now == null) return true;
        op = now;
      }
    }
    // requestCompletion must be consumed here before the adapter loop. The
    // ChatAdapter owns the kind for FIFO partitioning, but its pushOp
    // intentionally throws for requestCompletion; falling through is a bug.
    if (kind == OutboxKind.requestCompletion) {
      final chatId = op.chatId;
      if (chatId == null) {
        throw StateError('requestCompletion missing chatId after validation');
      }
      await _completion.run(
        chatId: chatId,
        payload: decodeOutboxPayload(op.payload),
      );
      return true;
    }
    // Ownership dispatch (CDT-RFC-001 Phase 5 seam): the chat + note adapters
    // partition every remaining kind, so exactly one owns it. The busy-key /
    // per-id FIFO / crash-recovery / backoff machinery above is entity-agnostic
    // and unchanged — note ids share the chat_id column but are distinct UUIDs,
    // so a note op never blocks a chat op.
    for (final adapter in _adapters) {
      if (adapter.ownsKind(kind)) {
        await adapter.pushOp(op);
        return true;
      }
    }
    // No owner: should be unreachable (the enum is fully partitioned), but never
    // crash the drain — park it so it can't block its id's head forever.
    DebugLogger.error(
      'no adapter owns kind, parking',
      scope: 'outbox/drain',
      data: {'seq': op.seq, 'kind': kind.name},
    );
    await _db.outboxDao.markParked(
      op.seq,
      error: 'no adapter for ${kind.name}',
    );
    return false;
  }

  Future<void> _handleFailure(
    OutboxOp op,
    OutboxKind kind,
    Object error,
    StackTrace stack,
  ) async {
    if (kind == OutboxKind.requestCompletion) {
      // Its answer came meanwhile, and a pull ended it.
      if (await _db.outboxDao.opBySeq(op.seq) == null) return;
      if (await _handledAsStopped(op)) return;
    }
    final message = error.toString();
    // The server must go through Tailscale and the node is not ready: nothing
    // left the device. Paced as offline; the node connecting drains it.
    if (tailscaleRefusalIn(error) case final refusal?) {
      DebugLogger.error(
        'outbox op refused until Tailscale connects',
        scope: 'outbox/drain',
        data: {'seq': op.seq, 'kind': kind.name, 'reason': refusal.reason.name},
      );
      await _db.outboxDao.markDeferred(
        op.seq,
        error: tailscaleHeldError(refusal),
        nextAttemptAt: _dueOnRefusal.remove(op.seq)
            ? _clock.nowEpochSeconds()
            : _retryAt(op, _clock.nowEpochSeconds() + _offlineRetrySeconds),
      );
      return;
    }
    if (error is RefusalUnconfirmed) return _waitForServer(op);
    if (error is OfflineOutboxDeferral) {
      final https = await _waitsForHttps();
      if (https == null) return;
      if (https) return _waitForServer(op, httpsOnly: true);
      await _db.outboxDao.markOfflineDeferred(
        op.seq,
        nextAttemptAt: _retryAt(
          op,
          _clock.nowEpochSeconds() + _offlineRetrySeconds,
        ),
      );
      return;
    }
    if (error is OutboxDeferralException) {
      DebugLogger.error(
        'outbox op deferred without attempt',
        scope: 'outbox/drain',
        error: error,
        stackTrace: stack,
        data: {'seq': op.seq, 'kind': kind.name, 'attempts': op.attempts},
      );
      final timed = error is TimedOutboxDeferral;
      final seconds = timed ? error.retryAfter.inSeconds : 1;
      final at = _retryAt(op, _clock.nowEpochSeconds() + seconds);
      await _db.outboxDao.markDeferred(
        op.seq,
        error: timed ? kTimedDeferral : '$kUntimedDeferral$message',
        nextAttemptAt: at,
      );
      final asked = !timed && _underWay[op.seq] != _asks;
      if (!timed) _putOff[op.seq] = (at: at, asked: asked);
      if (timed || asked) await _tellWait();
      return;
    }

    if (_endedSession(kind, error)) {
      DebugLogger.error(
        'outbox op met an ended session',
        scope: 'outbox/drain',
        data: {'seq': op.seq, 'kind': kind.name},
      );
      _heldThisDrain.add(OutboxDao.busyKeyFor(op));
      await _db.outboxDao.markDeferred(
        op.seq,
        error: message,
        nextAttemptAt: _clock.nowEpochSeconds(),
      );
      return;
    }

    final terminalStatus = _isTerminal(error);
    final completion = kind == OutboxKind.requestCompletion;
    final status =
        terminalStatus ??
        (error is DioException ? error.response?.statusCode : null);
    final refused = mayBeProxyAnswer(status);
    // A terminal error of these was asked about where it was settled, but for
    // what the read before a completion finds.
    final settled =
        terminalStatus != null &&
        (completion
            ? !identical(error, chatIsGone)
            : kind == OutboxKind.updateChat);
    final notTaken =
        error is DioException && redirectsToHttps(error.response) ||
        error is ChatCompletionHttpException && error.httpsOnly;
    final waits =
        (completion || refused) &&
        !settled &&
        !await (_serverAnswers?.call(refused: refused, sentOn: notTaken) ??
            Future.value(true)) &&
        // What is no refusal waits only for a proxy known to ask.
        (refused || !_isOnline());
    // It may have been stopped while that was asked.
    if (completion && await _handledAsStopped(op)) return;
    if (waits || notTaken) {
      return _waitForServer(op, notTaken: notTaken, httpsOnly: !waits);
    }

    final newAttempts = op.attempts + 1;

    DebugLogger.error(
      'outbox op failed',
      scope: 'outbox/drain',
      error: error,
      stackTrace: stack,
      data: {'seq': op.seq, 'kind': kind.name, 'attempts': newAttempts},
    );

    if (kind == OutboxKind.requestCompletion &&
        newAttempts >= kCompletionMaxAttempts) {
      // Parked-failure: surfaced via watchParkedForChat for manual retry.
      await _db.outboxDao.markParked(op.seq, error: message);
      return;
    }

    if (terminalStatus != null) {
      await _handleTerminal(op, kind, terminalStatus, message);
      if (error is SyncTerminalException && error.mayRecover) {
        _startParkedRechecks();
      }
      return;
    }

    final delayMs = kind == OutboxKind.requestCompletion
        ? kCompletionRetrySeconds * 1000 * (1 << (newAttempts - 1))
        : _backoff.delayMsForAttempt(newAttempts - 1);
    // At LEAST 1s in the future: full jitter can legitimately return 0, but a
    // nextAttemptAt of `now` would make this same op re-claimable inside the
    // current drain pass (a busy-loop for non-parking sync ops). Pushing it a
    // whole second forward guarantees forward progress out of this pass while
    // still honoring the schedule (the op waits until the clock advances).
    final delaySeconds = (delayMs / 1000).ceil();
    final nextAttemptAt = _retryAt(
      op,
      _clock.nowEpochSeconds() + (delaySeconds < 1 ? 1 : delaySeconds),
    );
    await _db.outboxDao.markFailedRetryable(
      op.seq,
      error: message,
      nextAttemptAt: nextAttemptAt,
    );
    _retries[op.seq] = nextAttemptAt;
    await _tellWait();
  }

  /// No failed try, and come back to: nothing says when the server answers.
  /// One [httpsOnly] waits longer, whatever the connection does: only another
  /// address helps, and that brings another drainer.
  Future<void> _waitForServer(
    OutboxOp op, {
    bool notTaken = false,
    bool httpsOnly = false,
  }) async {
    if (!httpsOnly) {
      final https = await _waitsForHttps();
      if (https == null) return;
      httpsOnly = https;
    }
    final now = _clock.nowEpochSeconds();
    final at = httpsOnly
        ? now + _httpsOnlyRetrySeconds
        : _retryAt(op, now + kCompletionRetrySeconds);
    final error = httpsOnly ? kHttpsOnlyError : 'offline';
    await (notTaken
        ? _db.outboxDao.deferNotTaken(op.seq, error, at)
        : _db.outboxDao.markDeferred(op.seq, error: error, nextAttemptAt: at));
    _retries[op.seq] = at;
    await _tellWait();
  }

  /// Open WebUI's note and folder routes answer 401 when the session has
  /// ended (its token revoked or expired), not to refuse the change. The op
  /// keeps its place and its attempts, waits out the rest of this drain, and
  /// goes with the next one, which a sign-in asks for. Chat routes also
  /// answer 401 for a chat that is gone, so chat kinds keep their rules.
  static bool _endedSession(OutboxKind kind, Object error) =>
      error is SyncTerminalException &&
      error.statusCode == 401 &&
      (kind.isNoteKind || kind.isFolderKind);

  /// Per-kind terminal (non-retryable) server-error handling (A7, §B).
  /// Delete 404s are absorbed inside [SyncApiClient] delete methods as
  /// already-gone success; terminal errors that reach the drainer are parked.
  Future<void> _handleTerminal(
    OutboxOp op,
    OutboxKind kind,
    int status,
    String message,
  ) async {
    DebugLogger.error(
      'outbox op parked on terminal server error',
      scope: 'outbox/drain',
      data: {'seq': op.seq, 'kind': kind.name, 'status': status},
    );
    await _db.outboxDao.markParked(op.seq, error: message);
  }
}
