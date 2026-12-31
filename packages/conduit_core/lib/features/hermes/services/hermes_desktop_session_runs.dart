part of 'hermes_desktop_api_service.dart';

/// Whether Hermes' sessions run, by what it tells of them and by our own messages.
///
/// * What an event says is newer than a snapshot that was asked for before it came:
///   Hermes takes the snapshot, and answers with it after other work.
/// * A message of ours that Hermes has accepted, and not begun, counts as running.
///   Hermes says of its session what runs there at that moment, which is nothing yet,
///   and it can tell late that the message does. Each such message stays until it
///   begins or its turn is over, whichever way.
final class _SessionRuns {
  final Map<Object, ({String session, bool runs})> _accepted = {};
  final Map<String, ({int at, bool runs})> _last = {};

  /// Counts what events tell: a snapshot is as old as this was when it was asked for.
  int told = 0;

  /// [event]'s session runs or not, with what waits there. Null: it says nothing of it.
  bool? tells(HermesDesktopEvent event) {
    final session = event.sessionId;
    final runs = switch (event.type) {
      // Partial infos carry no `running`.
      'session.info' => event.payload['running'],
      // Where Hermes tells of the sessions at all.
      'message.start' when _last.containsKey(session) => true,
      _ => null,
    };
    return runs is bool ? hears(session, runs) : null;
  }

  /// [session] runs or not, as we know it now. The answer includes what waits there.
  bool hears(String? session, bool runs) {
    if (session != null) _last[session] = (at: ++told, runs: runs);
    return _withWaiting(session, runs);
  }

  /// The same of a snapshot that says [running], asked for as [told] was [since].
  /// What isn't a bool is no answer, and stays that.
  Object? reads(String session, Object? running, {required int since}) {
    if (running is! bool) return running;
    final last = _last[session];
    final newer = last != null && last.at > since;
    if (!newer) _last[session] = (at: since, runs: running);
    return _withWaiting(session, newer ? last.runs : running);
  }

  bool _withWaiting(String? session, bool runs) {
    var waits = false;
    _accepted.updateAll((_, it) {
      if (it.session != session) return it;
      waits = true;
      return (session: it.session, runs: runs);
    });
    return runs || waits;
  }

  /// Hermes accepted the message of [turn]. [runs]: what it said of [session] last.
  void accepted(Object turn, String session, {required bool runs}) =>
      _accepted[turn] = (session: session, runs: runs);

  void began(Object turn) => _accepted.remove(turn);

  /// Whether [turn] was over before it began, in a session that Hermes called idle.
  bool endsIdle(Object turn) => _accepted.remove(turn)?.runs == false;
}
