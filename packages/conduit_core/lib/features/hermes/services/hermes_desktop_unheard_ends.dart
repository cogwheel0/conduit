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

  void _readUnheardEnds() {
    final chats = [..._unheardEnds];
    _unheardEnds.clear();
    chats.forEach(_emitTranscriptChange);
  }
}

/// The turns of a gateway's sessions, whoever began them.
extension HermesSessionsRunning on HermesDesktopApiService {
  /// Tells of a session, by its stored id, in which one begins or ends, and of one
  /// that has something new to read.
  Stream<String> get sessionNews => Stream.multi((news) {
    final heard = [
      _transcriptChanges.stream.listen(news.add),
      _sessionTurnStateChanges.stream
          .map((id) => _storedIdForRuntime(id) ?? id)
          .listen(news.add, onDone: news.close),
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
