part of 'hermes_desktop_api_service.dart';

/// The chats with a turn whose end this device didn't hear.
extension HermesUnheardEnds on HermesDesktopApiService {
  /// The network is back: takes Hermes up again, by which those chats are read.
  Future<void> hearEndsAgain() async {
    final reach = _reachWait((_) {});
    try {
      while (_unheardEnds.isNotEmpty && !_closed) {
        try {
          await _ensureConnected();
          // A socket that stood all along didn't read them as it came.
          _readUnheardEnds();
        } catch (error) {
          if (!hermesOutOfReach(error) || !await reach.again()) return;
        }
      }
    } finally {
      reach.close();
    }
  }

  /// What Hermes has stored of chat [storedId], which it tells without a socket too.
  Future<List<Map<String, dynamic>>> storedMessages(
    String storedId, {
    bool complete = true,
    CancelToken? cancelToken,
  }) => loadHermesDesktopTranscriptPages(
    (offset, limit) async => _objects(
      await _requestJson(
        'GET',
        '/api/sessions/${Uri.encodeComponent(storedId)}/messages',
        query: {
          'limit': limit,
          'offset': offset,
          'order': 'oldest',
          'include_compacted': true,
          ..._sessionScope(storedId),
        },
        cancelToken: cancelToken,
      ),
      'messages',
    ),
    complete: complete,
  );

  /// Chat [storedId] is read again once Hermes is back.
  void readAgainOnceBack(String storedId) {
    _unheardEnds.add(storedId);
    unawaited(hearEndsAgain());
  }

  void _readUnheardEnds() {
    final chats = [..._unheardEnds];
    _unheardEnds.clear();
    chats.forEach(_emitTranscriptChange);
  }
}

/// How long Hermes has to answer a Stop before it isn't known whether it stops.
const _stopAnsweredWithin = Duration(seconds: 7);

/// A turn's Stop: whether the prompt may be at Hermes and not have been stopped there.
/// Whatever the turn waits for as it is stopped, that is known in time
/// ([hermesStopUnheard]).
final class _StopOfTurn {
  _StopOfTurn(this._token) {
    _token?.whenCancel.then((_) {
      if (_isStop && !_settled) _late = Timer(_stopAnsweredWithin, unheard);
    });
  }

  final CancelToken? _token;
  Timer? _late;
  bool _settled = false;

  /// Whether `prompt.submit` went out. Before it there is nothing to stop.
  bool isSent = false;

  bool get _isStop => _token?.cancelError?.error == kHermesTurnStopped;

  /// Hermes stopped the turn, ended it cut short, or never took the prompt.
  void settled() {
    _settled = true;
    _late?.cancel();
  }

  /// Hermes refused the Stop or didn't answer it, or the turn went through to its end.
  void unheard() {
    if (!isSent || _settled || !_isStop) return;
    settled();
    tellHermesStopUnheard(_token!);
  }
}

/// The events with which Hermes may have stored a step of a turn, or tells of the turn
/// itself.
const _kHermesStepEvents = {
  'session.info',
  'tool.start',
  'tool.complete',
};

/// The turns of a gateway's sessions, whoever began them.
extension HermesSessionsRunning on HermesDesktopApiService {
  /// Whether an undo that nothing here saw is still to be read in session [storedId].
  bool isTranscriptShortened(String storedId) =>
      _shortenedTranscripts.contains(storedId);

  /// What [read] gives of [storedId], and whether it has the mark of an undo from before
  /// it ([takeShortenedTranscript]). Where it fails, the mark is the next one's, and so is
  /// that of an undo that comes meanwhile.
  Future<(T, bool)> readShortened<T>(
    String storedId,
    Future<T> Function() read,
  ) async {
    final shortened = takeShortenedTranscript(storedId);
    try {
      return (await read(), shortened);
    } on Object {
      if (shortened) _shortenedTranscripts.add(storedId);
      rethrow;
    }
  }

  /// Tells of a session, by its stored id, in which one begins or ends, and of one
  /// that has something new to read. Not of what a read itself finds unchanged: who
  /// reads at each news would read for ever.
  Stream<String> get sessionNews => Stream.multi((news) {
    // On another connection it may all be new.
    final last = <String, (HermesDesktopTurnState, String?, int)>{};
    final heard = [
      _transcriptChanges.stream.listen(news.add),
      _rpc.events
          .where((event) => _kHermesStepEvents.contains(event.type))
          .map((event) => _storedIdForRuntime(event.sessionId))
          .listen((id) => id == null ? null : news.add(id)),
      _sessionTurnStateChanges.stream
          .map((id) => _storedIdForRuntime(id) ?? id)
          .listen((id) {
            final now = (
              turnStateFor(id),
              runningTurnFor(id)?.id,
              _rpc.socketGeneration,
            );
            if (last[id] == now) return;
            last[id] = now;
            news.add(id);
          }, onDone: news.close),
    ];
    news.onCancel = () => Future.wait([for (final it in heard) it.cancel()]);
  });
}

/// What a socket missed.
extension _HermesMissedEvents on HermesDesktopApiService {
  /// The process a gateway's event numbers belong to, from its
  /// `gateway.ready`; null on a gateway that keeps no replay.
  String? _replayEpochOf(Map<String, dynamic> ready) =>
      validateHermesOpaqueIdentifier(ready['replay_epoch']);

  /// The events of session [runtimeId] after number [after], as the gateway
  /// kept them (`session.events.since`), oldest first. Null when they cannot
  /// be trusted to be all of them: the gateway lost some (`truncated`),
  /// restarted since ([epoch] differs), or refused the request.
  Future<List<HermesDesktopEvent>?> _replayMissedEvents({
    required String runtimeId,
    required String storedId,
    required int after,
    required String epoch,
  }) async {
    final Map<String, dynamic> result;
    try {
      result = _object(
        await _rpc.request<Object?>(
          'session.events.since',
          params: {
            'session_id': runtimeId,
            'last_seen': after,
            if (_canonical) ...{'last_sequence': after, 'replay_epoch': epoch},
            ..._sessionScope(storedId),
          },
        ),
      );
    } catch (error) {
      DebugLogger.warning(
        'event-replay-refused',
        scope: 'hermes/desktop',
        data: {'errorType': error.runtimeType.toString()},
      );
      return null;
    }
    if (result['truncated'] != false ||
        validateHermesOpaqueIdentifier(result['epoch']) != epoch ||
        result['events'] is! List) {
      return null;
    }
    final events = <HermesDesktopEvent>[];
    for (final frame in (result['events'] as List).take(4096)) {
      if (frame is! Map) return null;
      final type = frame['type'];
      final seq = frame['seq'];
      if (type is! String || type.isEmpty || seq is! int) return null;
      final payload = frame['payload'];
      final generation = frame['execution_generation'];
      events.add(
        HermesDesktopEvent(
          type: type,
          payload: payload is Map
              ? Map<String, dynamic>.from(payload)
              : <String, dynamic>{},
          sessionId: frame['session_id']?.toString() ?? runtimeId,
          seq: seq,
          replayEpoch: _canonical ? epoch : null,
          executionGeneration: generation is int ? generation : null,
          admissionId: validateHermesOpaqueIdentifier(frame['admission_id']),
        ),
      );
    }
    events.sort((a, b) => a.seq!.compareTo(b.seq!));
    return events;
  }
}
