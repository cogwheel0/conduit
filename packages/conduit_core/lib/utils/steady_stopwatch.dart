import 'package:clock/clock.dart';

/// A stopwatch for how long something takes. `clock.stopwatch()` goes by the
/// time of day, so a clock that is set meanwhile, as after a wake, would end a
/// wait early or make it longer. Where a test holds [clock] (or gives [held]),
/// that one counts.
Stopwatch steadyStopwatch([Clock? held]) {
  final by = held ?? clock;
  return identical(by, const Clock()) ? Stopwatch() : by.stopwatch();
}
