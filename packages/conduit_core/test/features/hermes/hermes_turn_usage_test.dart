import 'package:checks/checks.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_transport.dart';
import 'package:conduit_core/features/hermes/services/hermes_turn_usage.dart';
import 'package:test/test.dart';

/// One event of a session: its type, its number, and the agent's totals.
typedef _Event = (String type, int? seq, (int prompt, int completion)? totals);

void main() {
  const idle = 'session.info';
  const tick = 'session.usage';
  const start = 'message.start';
  const end = 'message.complete';

  for (final (what, events, expected) in <(String, List<_Event>, (int, int)?)>[
    (
      'the difference to the totals before it',
      [
        (idle, 1, (900, 80)),
        (start, 2, null),
        (tick, 3, (1200, 90)),
        (end, 4, (1500, 130)),
      ],
      (600, 50),
    ),
    (
      'all of the totals of an agent that starts with it',
      [(idle, 1, (0, 0)), (start, 2, null), (end, 3, (700, 40))],
      (700, 40),
    ),
    (
      'the difference to the turn before, whoever sent that',
      [
        (start, 1, null),
        (end, 2, (500, 20)),
        (start, 3, null),
        (end, 4, (800, 60)),
      ],
      (300, 40),
    ),
    (
      'nothing with no totals before it',
      [(start, 1, null), (end, 2, (500, 20))],
      null,
    ),
    (
      'nothing after events that went to another client',
      [(idle, 1, (900, 80)), (start, 7, null), (end, 8, (1500, 130))],
      null,
    ),
    (
      'nothing when events are missing in the middle of it',
      [(idle, 1, (900, 80)), (start, 2, null), (end, 9, (1500, 130))],
      null,
    ),
    (
      'nothing when the agent was replaced meanwhile',
      [(idle, 1, (900, 80)), (start, 2, null), (end, 3, (400, 95))],
      null,
    ),
    (
      'nothing when the provider counts nothing',
      [(idle, 1, (0, 0)), (start, 2, null), (end, 3, (0, 0))],
      null,
    ),
    (
      'nothing from a Hermes that does not number its events',
      [(idle, null, (900, 80)), (start, null, null), (end, null, (1500, 130))],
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
            if (totals case (final prompt, final completion))
              'usage': {'prompt': prompt, 'completion': completion},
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
