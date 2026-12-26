import 'package:checks/checks.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_transport.dart';
import 'package:conduit_core/features/hermes/services/hermes_turn_usage.dart';
import 'package:test/test.dart';

/// One event of a session: its type, its number, and the agent's totals.
typedef _Event = (
  String type,
  int? seq,
  (int prompt, int completion, int calls)? totals,
);

void main() {
  const idle = 'session.info';
  const tick = 'session.usage';
  const start = 'message.start';
  const end = 'message.complete';

  for (final (what, events, expected) in <(String, List<_Event>, (int, int)?)>[
    (
      'the difference to the totals before it',
      [
        (idle, 1, (900, 80, 3)),
        (start, 2, null),
        (tick, 3, (1200, 90, 4)),
        (end, 4, (1500, 130, 5)),
      ],
      (600, 50),
    ),
    (
      'all of the totals of an agent that starts with it',
      [(idle, 1, (0, 0, 0)), (start, 2, null), (end, 3, (700, 40, 1))],
      (700, 40),
    ),
    (
      'the difference to the turn before, whoever sent that',
      [
        (start, 1, null),
        (end, 2, (500, 20, 1)),
        (start, 3, null),
        (end, 4, (800, 60, 2)),
      ],
      (300, 40),
    ),
    (
      'nothing with no totals before it',
      [(start, 1, null), (end, 2, (500, 20, 1))],
      null,
    ),
    (
      'nothing after events that went to another client',
      [(idle, 1, (900, 80, 3)), (start, 7, null), (end, 8, (1500, 130, 5))],
      null,
    ),
    (
      'nothing when events are missing in the middle of it',
      [(idle, 1, (900, 80, 3)), (start, 2, null), (end, 9, (1500, 130, 5))],
      null,
    ),
    (
      'nothing when the agent was replaced meanwhile',
      [(idle, 1, (900, 80, 3)), (start, 2, null), (end, 3, (400, 95, 4))],
      null,
    ),
    (
      'nothing when a new agent took more than the one before had in all',
      [(idle, 1, (900, 80, 1)), (start, 2, null), (end, 3, (1500, 130, 1))],
      null,
    ),
    (
      'nothing when a new agent has overtaken the one before by the end',
      [
        (idle, 1, (900, 80, 1)),
        (start, 2, null),
        (tick, 3, (1000, 90, 1)),
        (end, 4, (2500, 130, 2)),
      ],
      null,
    ),
    (
      'all that a new agent told of before it started has grown by',
      [
        (idle, 1, (900, 80, 2)),
        (idle, 2, (0, 0, 0)),
        (start, 3, null),
        (end, 4, (1500, 130, 1)),
      ],
      (1500, 130),
    ),
    (
      'nothing when the provider counts nothing',
      [(idle, 1, (0, 0, 0)), (start, 2, null), (end, 3, (0, 0, 1))],
      null,
    ),
    (
      'nothing from a Hermes that does not number its events',
      [
        (idle, null, (900, 80, 3)),
        (start, null, null),
        (end, null, (1500, 130, 5)),
      ],
      null,
    ),
  ]) {
    test('a turn took $what', () {
      final meter = HermesTurnUsageMeter();
      late HermesDesktopEvent last;
      for (final (type, seq, totals) in events) {
        last = HermesDesktopEvent(
          type: type,
          sessionId: 'run-1',
          seq: seq,
          payload: {
            if (totals case (final prompt, final completion, final calls))
              'usage': {
                'prompt': prompt,
                'completion': completion,
                'calls': calls,
              },
          },
        );
        meter.observe(last);
      }
      final turn = meter[last];
      check(turn == null ? null : (turn.inputTokens, turn.outputTokens))
          .equals(expected);
    });
  }
}
