part of 'streaming_helper.dart';

/// What a stream's missed-`done` recovery is waiting for.
enum _RecoveryPolicy {
  /// The socket went quiet: poll after [_quietRecoveryDelay], doubling up to
  /// [_quietRecoveryMaxDelay]. Only the server's own `done` finishes the
  /// reply.
  quiet,

  /// The server said the reply is over: poll every [_endedRecoveryDelay].
  /// Stable snapshots may finish the reply from what it shows. A reply never
  /// goes back to [quiet].
  ended,
}

/// What one recovery poll is for, which decides what its snapshot may do.
enum _RecoveryPoll {
  /// Under [_RecoveryPolicy.quiet], or a reconnect's catch-up then: only the
  /// server's own `done` finishes the reply.
  quiet,

  /// Under [_RecoveryPolicy.ended]: stable snapshots may finish the reply.
  ended,

  /// The poll `chat:active` false asks for: the server's task is gone, so
  /// the reply finishes from whatever it shows.
  chatInactive,
}

enum _RecoveryPollResult { finished, stillStreaming, failed }

/// How long after a reconnect its catch-up poll waits.
const Duration _reconnectCatchUpDelay = Duration(milliseconds: 500);

/// Makes every poll that recovers a reply whose `done` the socket missed,
/// one request at a time.
///
/// Its state is the policy, the quiet wait, the failed attempts, whether it
/// is parked, the polls asked for (after `chat:active` false, or a
/// reconnect), the request out and a generation. Every signal (socket events
/// for the reply, the socket's health, reconnects and foreground or lease
/// changes, poll results) goes through [_reschedule], which recomputes the
/// one timer from that state and the socket's facts.
///
/// Each poll takes the next generation, and so does each signal that makes
/// its answer stale: a socket event for the reply, or a policy change. Only
/// a poll still current when it returns may apply its snapshot, bind the
/// reply's server message, or set the next wait. A stale poll's request is
/// still out, though, and no other starts until it returns: a poll that
/// comes due meanwhile runs then.
class _MissedDoneRecovery {
  _MissedDoneRecovery({
    required SocketService? socketService,
    required bool unconnected,
    required bool Function() mayRecover,
    required void Function() reconcileSession,
    required Future<_RecoveryPollResult> Function(
      _RecoveryPoll poll, {
      required bool lastAttempt,
      required bool Function() isCurrent,
    })
    poll,
  }) : _socketService = socketService,
       _unconnected = unconnected,
       _mayRecover = mayRecover,
       _reconcileSession = reconcileSession,
       _poll = poll;

  final SocketService? _socketService;

  /// No socket has brought this reply anything yet, nor can one: it is read
  /// every [_unconnectedDelay] until one connects.
  bool _unconnected;

  /// How long the last read took.
  Duration _readTook = Duration.zero;
  final bool Function() _mayRecover;
  final void Function() _reconcileSession;
  final Future<_RecoveryPollResult> Function(
    _RecoveryPoll poll, {
    required bool lastAttempt,
    required bool Function() isCurrent,
  })
  _poll;

  /// Failed requests tried again, 1 s and then 2 s later, before the poll
  /// counts as missed.
  static const int _retriesAfterFailure = 2;

  _RecoveryPolicy _policy = _RecoveryPolicy.quiet;
  Duration _quietDelay = _quietRecoveryDelay;
  int _failedAttempts = 0;
  bool _started = false;
  bool _parked = false;
  bool _finished = false;
  bool _disposed = false;
  bool _chatInactivePollDue = false;
  bool _catchUpDue = false;
  int _generation = 0;

  /// The generation of the request out, or null when none is.
  int? _requestGeneration;

  /// A poll came due while a stale request was out, and runs when it returns.
  bool _pollDue = false;
  Completer<void>? _idle;
  Timer? _timer;
  final _transportSignals = <StreamSubscription<Object?>>[];

  bool get _requestOut => _requestGeneration != null;

  // In the background a socket that a lease keeps up can still miss done,
  // so only a socket let go there (no lease, or no network) holds polls
  // back. In the foreground they run even offline.
  bool get _transportKept {
    final service = _socketService;
    return service == null ||
        service.isAppForeground ||
        service.mayMaintainTransport;
  }

  /// Completes when no recovery request is out, so that another poll for
  /// the reply can start without overlapping one.
  Future<void> get idle {
    if (!_requestOut) return Future<void>.value();
    return (_idle ??= Completer<void>()).future;
  }

  void listenToTransport() {
    final service = _socketService;
    if (service == null || _disposed) return;
    _transportSignals
      ..add(service.healthStream.listen((_) => noteTransportChanged()))
      ..add(
        service.transportPolicyChanges.listen((_) => noteTransportChanged()),
      );
    // The socket may have connected a new session since the stream took its
    // own, with nothing left to announce it.
    _reconcileSession();
  }

  void start() {
    if (_started) return;
    _started = true;
    _reschedule();
  }

  /// A socket event for this reply: the socket is alive, so the wait starts
  /// over, and a poll still out answers from before the event.
  void noteActivity() {
    if (_disposed) return;
    _generation++;
    _quietDelay = _quietRecoveryDelay;
    _failedAttempts = 0;
    _reschedule(restartWait: true);
  }

  /// A terminal `finish_reason`.
  void noteServerEnded() {
    if (_disposed || _policy == _RecoveryPolicy.ended) return;
    _policy = _RecoveryPolicy.ended;
    _generation++;
    _failedAttempts = 0;
    _reschedule(restartWait: true);
  }

  /// `chat:active` false: the reply has ended, and is polled right away.
  void noteChatInactive() {
    if (_disposed || _chatInactivePollDue) return;
    _policy = _RecoveryPolicy.ended;
    _chatInactivePollDue = true;
    _generation++;
    _failedAttempts = 0;
    _reschedule(restartWait: true);
  }

  /// The socket reconnected and may have missed events while it was down,
  /// so the reply is polled shortly.
  void noteReconnected() {
    if (_disposed) return;
    _reconcileSession();
    _catchUpDue = true;
    // The poll already due catches up.
    if (_pollDue) return;
    _failedAttempts = 0;
    _reschedule(restartWait: true);
  }

  void noteTransportChanged() {
    if (_disposed) return;
    if (_unconnected && (_socketService?.isConnected ?? false)) {
      // From here on as after a reconnect: what was written meanwhile is read
      // once, and the socket brings the rest.
      _unconnected = false;
      noteReconnected();
      return;
    }
    _reconcileSession();
    _reschedule();
  }

  void dispose() {
    _disposed = true;
    _stopWaiting();
    for (final subscription in _transportSignals) {
      unawaited(subscription.cancel());
    }
    _transportSignals.clear();
  }

  void _reschedule({bool restartWait = false}) {
    if (_disposed || !_started || _finished) return;
    if (!_mayRecover()) {
      _stopWaiting();
      return;
    }
    if (!_transportKept) {
      _stopWaiting();
      _parked = true;
      return;
    }
    if (_parked) {
      _parked = false;
      _reconcileSession();
      _quietDelay = _quietRecoveryDelay;
      _failedAttempts = 0;
      restartWait = true;
    }
    // A current poll's own result reschedules.
    if (_requestGeneration == _generation) return;
    if ((_timer != null || _pollDue) && !restartWait) return;
    _stopWaiting();
    _timer = Timer(_nextDelay, _fire);
  }

  Duration get _nextDelay {
    if (_failedAttempts > 0) return Duration(seconds: _failedAttempts);
    if (_chatInactivePollDue) return Duration.zero;
    if (_catchUpDue) return _reconnectCatchUpDelay;
    if (_policy == _RecoveryPolicy.ended) return _endedRecoveryDelay;
    return _unconnected ? _unconnectedDelay : _quietDelay;
  }

  Duration get _unconnectedDelay {
    final pause = _readTook * _unconnectedReadShare;
    if (pause < _unconnectedReadDelay) return _unconnectedReadDelay;
    return pause > _unconnectedReadMaxDelay ? _unconnectedReadMaxDelay : pause;
  }

  void _stopWaiting() {
    _timer?.cancel();
    _timer = null;
    _pollDue = false;
  }

  void _fire() {
    _timer = null;
    if (_disposed || _finished || !_mayRecover()) return;
    if (!_transportKept) {
      _reschedule();
      return;
    }
    if (_requestOut) {
      _pollDue = true;
      return;
    }
    final generation = ++_generation;
    _requestGeneration = generation;
    _catchUpDue = false;
    final poll = _chatInactivePollDue
        ? _RecoveryPoll.chatInactive
        : _policy == _RecoveryPolicy.ended
        ? _RecoveryPoll.ended
        : _RecoveryPoll.quiet;
    if (poll == _RecoveryPoll.quiet && _failedAttempts == 0 && !_unconnected) {
      final doubled = _quietDelay * 2;
      _quietDelay = doubled > _quietRecoveryMaxDelay
          ? _quietRecoveryMaxDelay
          : doubled;
    }
    unawaited(
      _runPoll(
        generation,
        poll,
        lastAttempt: _failedAttempts >= _retriesAfterFailure,
      ),
    );
  }

  Future<void> _runPoll(
    int generation,
    _RecoveryPoll poll, {
    required bool lastAttempt,
  }) async {
    bool isCurrent() => !_disposed && generation == _generation;
    _RecoveryPollResult result;
    final read = steadyStopwatch()..start();
    try {
      result = await _poll(
        poll,
        lastAttempt: lastAttempt,
        isCurrent: isCurrent,
      );
    } catch (e) {
      DebugLogger.log(
        'missed-done recovery poll threw: $e',
        scope: 'streaming/helper',
      );
      result = _RecoveryPollResult.stillStreaming;
    }
    _readTook = read.elapsed;
    _requestGeneration = null;
    final due = _pollDue;
    _pollDue = false;
    if (!isCurrent()) {
      // What made this poll stale scheduled the next one, which may have
      // come due while it was out.
      if (due) _fire();
    } else {
      switch (result) {
        case _RecoveryPollResult.finished:
          _finished = true;
          _stopWaiting();
        case _RecoveryPollResult.failed:
          _failedAttempts++;
        case _RecoveryPollResult.stillStreaming:
          _failedAttempts = 0;
          if (poll == _RecoveryPoll.chatInactive) {
            _chatInactivePollDue = false;
          }
      }
      _reschedule(restartWait: true);
    }
    if (!_requestOut) {
      final idle = _idle;
      _idle = null;
      idle?.complete();
    }
  }
}

/// Whether a message that waits its turn is under answer [answerId]: the server
/// answers it next.
bool _hasWaitingMessage(Map<String, dynamic>? messages, Object? answerId) =>
    messages?.values.any(
      (message) =>
          message is Map &&
          message['role'] == 'user' &&
          message['parentId'] == answerId &&
          message['meta'] is Map &&
          (message['meta'] as Map)['status'] == 'pending',
    ) ??
    false;

/// Whether a sub-agent or a command of chat [chatId] still runs: its report starts
/// another reply. Not where the server can't say, as an older one.
Future<bool> _runsGoOn(ApiService api, String chatId) async {
  try {
    final response = await api.dio
        .get<Object?>('/api/v1/chats/$chatId/children')
        .timeout(const Duration(seconds: 5));
    final children = response.data;
    return children is List &&
        children.any(
          (child) =>
              child is Map &&
              const {'subagent', 'process'}.contains(child['type']) &&
              const {'waiting', 'running'}.contains(child['status']),
        );
  } catch (_) {
    return false;
  }
}
