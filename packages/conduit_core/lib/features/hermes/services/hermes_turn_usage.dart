import 'package:conduit_core/features/hermes/models/hermes_run_event.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_transport.dart';
import 'package:conduit_core/utils/usage_summary.dart'
    show kHermesRecentCallsSpeedKey, kHermesTurnUsageKey;

/// What each turn of a dashboard session took, worked out from the running
/// totals its events carry (`usage` in `session.info`, `session.usage` and
/// `message.complete`): Hermes names no turn's own counts there.
///
/// The totals belong to the agent that runs now and start at zero with it.
/// Events of one session are numbered, and another client can take them over
/// for a while: after a gap nothing is known until an event brings totals.
///
/// A session authority brings none before a chat's first turn. It ends each
/// turn with a `session.usage` that says in `last_turn_tokens` how much was
/// written since the turn began. Where that is all the agent has written, the
/// turn was its first, and its totals are the turn's.
final class HermesTurnUsageMeter {
  /// The most sessions followed at a time.
  static const int _mostSessions = 64;

  final Map<String, _Session> _sessions = {};
  final Expando<HermesTurnUsage> _turns = Expando();

  /// What the turn that [event] ends took, for a `message.complete` that was
  /// [observe]d.
  HermesTurnUsage? operator [](HermesDesktopEvent event) => _turns[event];

  void clear() => _sessions.clear();

  /// Takes in [event], each live one once and in order, from the connection
  /// [socket]: what another one missed is not known.
  void observe(HermesDesktopEvent event, {int socket = 0}) {
    final id = event.sessionId;
    if (id == null) return;
    final usage = event.payload['usage'];
    final seq = event.seq;
    if (seq == null) return;
    final session = _sessions.remove(id) ?? _Session();
    if (_sessions.length >= _mostSessions) {
      _sessions.remove(_sessions.keys.first);
    }
    _sessions[id] = session;
    final last = session.seq;
    final epoch = (socket, event.replayEpoch);
    if (last != null && epoch == session.epoch) {
      if (seq <= last) return;
      if (seq != last + 1) session.forget();
    } else {
      session.forget();
    }
    session
      ..seq = seq
      ..epoch = epoch;
    final now = _Totals.of(usage);
    // A new agent counts from zero: its totals say nothing of the turn so far.
    if (now != null && (session.now?.replacedBy(now) ?? false)) {
      session.atStart = null;
    }
    switch (event.type) {
      case 'message.start':
        session
          ..atStart = session.now
          ..firstTurn = null;
      case 'session.usage':
        session.firstTurn = switch (event.payload) {
          {'last_turn_tokens': final int turn, 'output_tokens': final int all}
              when turn == all && all > 0 =>
            now,
          _ => null,
        };
      case 'message.complete':
        // Compared, as a frame between turns speaks of the one before.
        final before = now != null && (session.firstTurn?.isSame(now) ?? false)
            ? const _Totals(0, 0, 0)
            : session.atStart;
        if (usage is Map) _turns[event] = _turn(before, now, usage);
        session
          ..atStart = null
          ..firstTurn = null;
    }
    if (now != null) session.now = now;
  }

  static HermesTurnUsage? _turn(_Totals? before, _Totals? after, Map usage) {
    if (before == null || after == null) return null;
    final input = after.prompt - before.prompt;
    final output = after.completion - before.completion;
    if (input + output == 0) return null;
    return HermesTurnUsage(
      inputTokens: input,
      outputTokens: output,
      recentCallsTokensPerSecond: switch (usage['avg_tps']) {
        final num speed when speed.isFinite && speed > 0 => speed.toDouble(),
        _ => null,
      },
    );
  }
}

final class _Session {
  int? seq;
  (int, String?)? epoch;
  _Totals? now;
  _Totals? atStart;

  /// The totals of an agent in its first turn, as last told.
  _Totals? firstTurn;

  void forget() {
    now = null;
    atStart = null;
    firstTurn = null;
  }
}

/// [turn] as an answer keeps it ([ChatMessage.usage]), for `UsageSummary`.
Map<String, dynamic> hermesTurnUsageJson(HermesTurnUsage turn) => {
  kHermesTurnUsageKey: true,
  'input_tokens': turn.inputTokens,
  'output_tokens': turn.outputTokens,
  kHermesRecentCallsSpeedKey: ?turn.recentCallsTokensPerSecond,
};

/// What a turn took by the [usage] Hermes's API server ends it with: it runs an
/// agent for each request, so these are the turn's own.
HermesTurnUsage? hermesRequestUsage(Object? usage) => switch (usage) {
  {'input_tokens': final int input, 'output_tokens': final int output}
      when input >= 0 && output >= 0 && input + output > 0 =>
    HermesTurnUsage(inputTokens: input, outputTokens: output),
  _ => null,
};

/// All an agent has read (`prompt`, what its cache held included) and written
/// (`completion`) since it started, in so many model [calls].
final class _Totals {
  const _Totals(this.prompt, this.completion, this.calls);

  final int prompt;
  final int completion;
  final int calls;

  bool isSame(_Totals other) =>
      prompt == other.prompt &&
      completion == other.completion &&
      calls == other.calls;

  /// Whether [next], told after these, are another agent's: something fell, or
  /// tokens came with no further call. Totals are told after each call or
  /// every second, so a new agent's first ones hold its first call.
  bool replacedBy(_Totals next) =>
      next.prompt < prompt ||
      next.completion < completion ||
      next.calls < calls ||
      next.calls == calls &&
          (next.prompt > prompt || next.completion > completion);

  static _Totals? of(Object? usage) => switch (usage) {
    {
      'prompt': final int prompt,
      'completion': final int completion,
      'calls': final int calls,
    }
        when prompt >= 0 && completion >= 0 && calls >= 0 =>
      _Totals(prompt, completion, calls),
    _ => null,
  };
}
