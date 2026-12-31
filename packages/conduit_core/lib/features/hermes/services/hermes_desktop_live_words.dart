part of 'hermes_desktop_api_service.dart';

/// How many of a session's newest events are asked for. A gateway keeps 512, and gives
/// none where it would have to leave out the first.
const int _kHermesReplayedEvents = 500;

/// What a turn writes that no run here tells.
extension HermesLiveWords on HermesDesktopApiService {
  /// The words of the turn that session [storedId] runs, in parts: what it said before
  /// each tool, and what it says now. From its beginning where the gateway still has
  /// that, else from its next part on. Hermes stores a part only once it is whole.
  Stream<List<String>> liveWords(String storedId) {
    final runtimeId = _bindings[storedId]?.runtimeId;
    if (runtimeId == null) return const Stream.empty();
    StreamSubscription<HermesDesktopEvent>? heard;
    final words = StreamController<List<String>>();
    var answer = _HermesTurnAnswer();
    // Whether a part's beginning was heard: half of one is not shown.
    var begun = false;
    String? epoch;
    var last = 0;
    List<HermesDesktopEvent>? held = [];

    void startsAgain({required bool withIt}) {
      answer = _HermesTurnAnswer();
      begun = withIt;
      words.add(const []);
    }

    void take(HermesDesktopEvent event) {
      if (event.sessionId != runtimeId || words.isClosed) return;
      if (held case final held?) return held.add(event);
      if (event.replayEpoch case final now? when now != epoch) {
        epoch = now;
        last = 0;
        startsAgain(withIt: false);
      }
      if (event.seq case final seq?) {
        if (seq <= last) return;
        last = seq;
      }
      String value(String key) => _desktopEventText(event.payload[key]);
      switch (event.type) {
        case 'message.start':
          return startsAgain(withIt: true);
        case 'message.complete':
          return startsAgain(withIt: false);
        case 'tool.start' || 'tool.generating' || 'message.interim':
          begun = true;
        case 'message.delta' when value('delta').isEmpty && value('text').isEmpty:
          begun = true;
      }
      if (begun && answer.take(event, value: value, add: (_) {})) {
        words.add(answer.parts);
      }
    }

    words
      ..onListen = () async {
        heard = _rpc.events.listen(take);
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
      }
      ..onCancel = () async {
        await heard?.cancel();
        await words.close();
      };
    return words.stream;
  }
}
