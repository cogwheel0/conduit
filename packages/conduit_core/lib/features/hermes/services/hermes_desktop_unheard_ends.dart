part of 'hermes_desktop_api_service.dart';

/// The chats with a turn whose end this device didn't hear.
extension HermesUnheardEnds on HermesDesktopApiService {
  /// The network is back: takes Hermes up again, by which those chats are read.
  Future<void> hearEndsAgain() async {
    final reach = _reachWait((_) {});
    while (_unheardEnds.isNotEmpty && !_closed) {
      try {
        await _ensureConnected();
        return;
      } catch (error) {
        if (!hermesOutOfReach(error) || !await reach.again()) break;
      }
    }
    reach.close();
  }

  void _readUnheardEnds() {
    final chats = [..._unheardEnds];
    _unheardEnds.clear();
    chats.forEach(_emitTranscriptChange);
  }
}
