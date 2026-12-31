part of 'hermes_desktop_api_service.dart';

/// Messages of ours that Hermes has accepted and not begun, each by its turn. Their
/// session counts as running: what Hermes says of it means what runs there at that
/// moment, and it can tell late that one of these does.
///
/// Each stays until it begins or its turn is over, whichever way.
final class _AcceptedMessages {
  final Map<Object, ({String session, bool runs})> _waiting = {};

  /// [runs]: what Hermes said of the [session] last.
  void add(Object turn, String session, {required bool runs}) =>
      _waiting[turn] = (session: session, runs: runs);

  /// Hermes says whether [session] runs. Whether it does, with what waits there;
  /// what else it can say is no answer, and stays that.
  Object? hears(String? session, Object? running) {
    if (running is! bool) return running;
    var waits = false;
    _waiting.updateAll((_, it) {
      if (it.session != session) return it;
      waits = true;
      return (session: it.session, runs: running);
    });
    return running || waits;
  }

  void began(Object turn) => _waiting.remove(turn);

  /// Whether [turn] was over before it began, in a session that Hermes called idle.
  bool endsIdle(Object turn) => _waiting.remove(turn)?.runs == false;
}
