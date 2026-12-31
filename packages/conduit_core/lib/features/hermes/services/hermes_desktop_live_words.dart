part of 'hermes_desktop_api_service.dart';

/// How many of a session's newest events are asked for. A gateway keeps 512, and gives
/// none where it would have to leave out the first.
const int _kHermesReplayedEvents = 500;

/// What a turn writes that no run here tells.
extension HermesLiveWords on HermesDesktopApiService {
  /// The words of the turn that session [storedId] runs, in parts: what it said before
  /// each tool, and what it says now. From its beginning where the gateway still has
  /// that, else from its next part on. Hermes stores a part only once it is whole.
  /// Events of another turn than [turn], where they say so, are none of it.
  ///
  /// It ends with the connection: what was said while there was none is missing, and
  /// asked for anew on the next one it is there.
  Stream<List<String>> liveWords(String storedId, {String? turn}) {
    final runtimeId = _bindings[storedId]?.runtimeId;
    if (runtimeId == null) return const Stream.empty();
    final socket = _rpc.socketGeneration;
    final heard = <StreamSubscription<Object?>>[];
    final words = StreamController<List<String>>();
    var answer = _HermesTurnAnswer();
    // Whether a part's beginning was heard: half of one is not shown.
    var begun = false;
    var last = 0;
    List<HermesDesktopEvent>? held = [];

    /// Whether [event] changes the words.
    bool take(HermesDesktopEvent event) {
      if (event.sessionId != runtimeId ||
          turn != null &&
              event.admissionId != null &&
              event.admissionId != turn) {
        return false;
      }
      if (event.seq case final seq?) {
        if (seq <= last) return false;
        last = seq;
      }
      String value(String key) => _desktopEventText(event.payload[key]);
      switch (event.type) {
        case 'message.start':
          answer = _HermesTurnAnswer();
          return begun = true;
        case 'message.complete':
          begun = false;
          // It stays until the read of its end, where it is this turn's.
          if (turn != null && event.admissionId != null) return false;
          answer = _HermesTurnAnswer();
          return true;
        case 'tool.start' || 'tool.generating' || 'message.interim':
          begun = true;
        case 'message.delta' when value('delta').isEmpty && value('text').isEmpty:
          begun = true;
      }
      return begun && answer.take(event, value: value, add: (_) {});
    }

    void hear(HermesDesktopEvent event) {
      if (held case final held?) {
        held.add(event);
      } else if (take(event) && !words.isClosed) {
        words.add(answer.parts);
      }
    }

    words
      ..onListen = () async {
        heard
          ..add(_rpc.events.listen(hear))
          ..add(
            _sessionTurnStateChanges.stream
                .where((_) => _rpc.socketGeneration != socket)
                .listen((_) => words.close()),
          );
        final (domain, sequence) = _knownPlace(runtimeId);
        final missed = domain?.$2 == null || sequence == null
            ? null
            : await _replayMissedEvents(
                runtimeId: runtimeId,
                storedId: storedId,
                after: max(0, sequence - _kHermesReplayedEvents),
                epoch: domain!.$2!,
              );
        final waited = held!;
        held = null;
        [...?missed, ...waited].forEach(take);
        if (!words.isClosed) words.add(answer.parts);
      }
      ..onCancel = () async {
        for (final it in heard) {
          await it.cancel();
        }
        // Not waited for: the end is told only once this is done.
        unawaited(words.close());
      };
    return words.stream;
  }
}
